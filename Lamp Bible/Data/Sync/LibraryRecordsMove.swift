import Foundation
import GRDB
import LampCore
import LampModuleKit
import os

enum LibraryRecordsMove {
    // Hosted and UI tests share the app container, so only their fixtures may move.
    static let enabled = ["XCTestConfigurationFilePath", "LAMP_UI_TEST"].allSatisfy { ProcessInfo.processInfo.environment[$0] == nil }

    // MARK: - Read-only launch diagnostic

    private struct Source {
        var records = 0
        var unreadable = 0
        var writes = 0
        var deletes = 0
        var noRevision = 0
        var unknown = 0
    }

    private struct Inventory {
        var sources: [LampExactID: Source] = [:]
        var mediaPaths: [String] = []
        var held: [String] = []
        var rescued: [String] = []
        var deleted: Set<String> = []
        var missingModuleID = 0
    }

    static func schedule(
        database: ModuleDatabase? = nil,
        emit: @escaping @Sendable (String) -> Void = { print($0) }
    ) {
        Task.detached(priority: .utility) {
            await preflight(database: database, emit: emit)
        }
    }

    @concurrent static func preflight(
        database: ModuleDatabase? = nil,
        activeSource: String? = nil, rejected: [String: [String: String]] = [:],
        capacity: (URL) -> Int64? = LibraryConversionPreflight.capacity(at:),
        probe: (Database) -> Void = { _ in },
        emit: (String) -> Void = { print($0) },
        log: (LibraryConversionPreflight.LogLine) -> Void = { $0.write() }
    ) async {
        var line = "LIBRARY PREFLIGHT sync"
        defer {
            emit(line)
            log(.init(publicText: line))
        }
        do {
            let live = database ?? .shared
            guard let file = live.storeURL else {
                line += " retired"
                return
            }
            let store = try ModuleDatabase(readOnlyAt: file)
            let root = live.phone.library.rootURL
            let claims = store.claimedKinds.map(\.rawValue).sorted()
            line += " claimed=" + (claims.isEmpty ? "none" : claims.joined(separator: ","))
            let active = database == nil
                ? LibraryConversionPreflight.librarySource(for: UserDatabase.shared.getSyncSettings() ?? .default)
                : activeSource
            let rejected = database == nil
                ? UserDefaults.standard.dictionary(forKey: LibrarySyncPass.rejectedHighlightsKey) as? [String: [String: String]] ?? [:]
                : rejected
            let scan = try inventory(store, root: root, probe: probe)
            // Source strings contain server addresses and user names. Number
            // inactive sources in SQLite's byte order instead of logging either.
            var sources = scan.sources
            if let active, sources[LampExactID(active)] == nil { sources[LampExactID(active)] = Source() }
            if sources.isEmpty { line += " sources=0" }
            for (index, id) in sources.keys.sorted().enumerated() {
                guard let counts = sources[id] else { continue }
                let name = LampExactID.same(id.string, active) ? "active" : "source\(index + 1)"
                line += " \(name)[records=\(counts.records) badOffers=\(counts.unreadable)"
                line += " writes=\(counts.writes) deletes=\(counts.deletes)"
                if counts.noRevision > 0 { line += " noRevision=\(counts.noRevision)" }
                if counts.unknown > 0 { line += " unknown=\(counts.unknown)" }
                line += "]"
            }
            line += try workspaces(scan, documents: store.documentsURL)
            line += try live.phone.installedModuleFiles.map {
                try pictures(store, root: root, installed: $0, paths: scan.mediaPaths).line
            } ?? " pictures=unknown"
            line += " removals=\(LampSyncRemovedModules.load(fromLibraryAt: root).removedAt.count)"
            line += " setsWithoutModuleID=\(scan.missingModuleID)"
            line += " rejectedHighlights=\(rejected.values.reduce(0) { $0 + $1.count })"
            line += " availableBytes=" + (capacity(file).map(String.init) ?? "unknown")
        } catch {
            line += " readFailed=\(PhoneLibrary.errorCase(error))"
        }
    }

    private static func inventory(_ store: ModuleDatabase, root: URL, probe: (Database) -> Void) throws -> Inventory {
        var scan = Inventory()
        let writing = store.isClaimed(.devotional)
        let highlights = store.isClaimed(.highlights)
        let missingID = "SELECT COUNT(*) FROM highlight_sets WHERE module_id IS NULL OR module_id = ''"
        try store.read { db in
            probe(db)
            let decoder = JSONDecoder()
            let rows = try Row.fetchCursor(db, sql: "SELECT source, path, offered FROM sync_file_records")
            while let row = try rows.next() {
                let id = LampExactID(row["source"])
                scan.sources[id, default: Source()].records += 1
                if let data: Data = row["offered"], (try? decoder.decode([String: String].self, from: data)) == nil {
                    scan.sources[id, default: Source()].unreadable += 1
                }
                let path: String = row["path"]
                switch LampSyncFolderLayout.kind(of: path) {
                case .bookMedia, .commentaryMedia, .dictionaryMedia: scan.mediaPaths.append(path)
                default: break
                }
            }
            for row in try Row.fetchAll(db, sql: """
                SELECT source, change, COUNT(*) AS n, COUNT(*) - COUNT(revision) AS unversioned
                FROM sync_pending_manifest_changes GROUP BY source, change
                """) {
                let id = LampExactID(row["source"])
                switch SyncPendingManifestChange.Change(rawValue: row["change"]) {
                case .write: scan.sources[id, default: Source()].writes = row["n"]
                case .delete:
                    scan.sources[id, default: Source()].deletes = row["n"]
                    scan.sources[id, default: Source()].noRevision = row["unversioned"]
                case nil: scan.sources[id, default: Source()].unknown += row["n"] as Int
                }
            }
            if !writing {
                scan.held = try String.fetchAll(db, sql: "SELECT id FROM devotional_entries")
                scan.deleted = try LampWritingReviewStore.deletedWritings(in: ModuleDatabase.personalDeletionLedger(in: db))
            }
            if !highlights { scan.missingModuleID = try Int.fetchOne(db, sql: missingID) ?? 0 }
        }
        let file = root.appendingPathComponent("UserData.sqlite")
        if FileManager.default.fileExists(atPath: file.path) || writing || highlights {
            var config = Configuration()
            config.readonly = true
            config.busyMode = .timeout(5)
            let queue = try DatabaseQueue(path: file.path, configuration: config)
            try queue.read { db in
                probe(db)
                if try db.tableExists("rescued_items") {
                    scan.rescued = try String.fetchAll(db, sql: "SELECT item_key FROM rescued_items WHERE kind = ?",
                                                       arguments: [LampModuleKind.devotional.rawValue])
                }
                if writing {
                    scan.held = try String.fetchAll(db, sql: "SELECT id FROM personal_devotionals")
                    scan.deleted = try LampWritingReviewStore.deletedWritings(in: ModuleDatabase.personalDeletionLedger(in: db))
                }
                if highlights { scan.missingModuleID = try Int.fetchOne(db, sql: missingID) ?? 0 }
            }
        }
        return scan
    }

    private static func workspaces(_ scan: Inventory, documents: URL) throws -> String {
        let reviews = try LampWritingReviewStore(rootURL: documents).reviewed()
        let root = LibrarySyncPass.documentStore(in: documents).rootURL
        let folder = LampWritingWorkspaceLayout.directoryName(for:)
        var folders = Set<String>()
        var files = 0
        let fm = FileManager.default
        if fm.fileExists(atPath: root.path) {
            let keys: Set<URLResourceKey> = [.isDirectoryKey, .isSymbolicLinkKey, .isRegularFileKey]
            for url in try fm.contentsOfDirectory(at: root, includingPropertiesForKeys: Array(keys)) {
                let values = try url.resourceValues(forKeys: keys)
                guard values.isDirectory == true, values.isSymbolicLink != true else { continue }
                folders.insert(url.lastPathComponent)
                for item in try fm.contentsOfDirectory(at: url, includingPropertiesForKeys: Array(keys)) {
                    if try item.resourceValues(forKeys: keys).isRegularFile == true { files += 1 }
                }
            }
        }
        let held = Set(scan.held.map { $0.lowercased() })
        for review in reviews where !held.contains(review.writingID.lowercased()) {
            folders.insert(folder(review.writingID))
        }
        let unheld = folders.subtracting(scan.held.map(folder))
        let rescued = unheld.intersection(scan.rescued.map(folder))
        let sweepable = unheld.intersection(scan.deleted.filter { !held.contains($0.lowercased()) }.map(folder))
        return " marks=\(reviews.count) documents=\(files) rescuedOldWorkspaces=\(rescued.count)"
            + " orphanWorkspaces=\(unheld.subtracting(rescued).count) sweepable=\(sweepable.count)"
    }

    /// The pictures core can tell the owner of, among the modules `installed`
    /// and the old store's. Of any other it says nothing.
    private static func pictures(
        _ store: ModuleDatabase, root: URL, installed: [LampInstalledModuleFile], paths: [String],
        stage: (URL, URL, _ path: String) -> Void = { _, _, _ in }
    ) throws -> (line: String, refused: Int) {
        typealias Media = LampBookMediaFiles
        let cache = ModuleMediaStorage(documentsURL: store.documentsURL)
        let claims = store.claimedKinds
        var owners = try store.registry.oldModules(excluding: claims).map { ($0.id, $0.type) }
        for file in installed where claims.contains(file.module.kind) {
            owners.append((file.module.id, file.module.kind))
        }
        func ids(_ kind: ModuleType) -> [String] { owners.filter { $0.1 == kind }.map(\.0) }
        let books = ids(.book)
        let pictures = Media.outgoing(
            books: Set(books), otherModules: Set(owners.filter { $0.1 != .book }.map(\.0)),
            remotePaths: paths, folders: cache.bookFolders(for:)
        )
        var refused = pictures.unplaceable.count
        let bookCount = pictures.files.filter { file in
            guard let target = Media.installURL(forRemotePath: file.remotePath, folders: {
                Media.libraryFolders(libraryRootURL: root, moduleID: $0, kind: .book, otherModulesOfKind: books)
            }) else { return false }
            stage(file.url, target, file.remotePath)
            return true
        }.count
        refused += pictures.files.count - bookCount
        func count(_ kind: Media.Kind, _ ids: Media.PlainIDs, _ folders: Media.PlainFolders) -> Int {
            let pictures = Media.outgoing(ids: ids, folders: folders)
            let destination: Media.PlainFolders = {
                Media.libraryFolders(libraryRootURL: root, moduleID: $0, kind: kind, otherModulesOfKind: $1)
            }
            let placed = pictures.files.filter { file in
                let target = kind == .commentary
                    ? Media.installURL(forCommentaryRemotePath: file.remotePath, ids: ids, folders: destination)
                    : Media.installURL(forDictionaryRemotePath: file.remotePath, ids: ids, folders: destination)
                guard let target else { return false }
                stage(file.url, target, file.remotePath)
                return true
            }.count
            refused += pictures.unplaceable.count + pictures.files.count - placed
            return placed
        }
        let commentary = count(.commentary, .init(commentaries: ids(.commentary), remotePaths: paths),
                               cache.commentaryFolders(for:among:))
        let dictionary = count(.dictionary, .init(dictionaries: ids(.dictionary), remotePaths: paths),
                               cache.dictionaryFolders(for:among:))
        return (" bookPictures=\(bookCount) commentaryPictures=\(commentary) dictionaryPictures=\(dictionary)"
            + " unplaceable=\(refused)", refused)
    }

    /// Whether a path is of a picture that the move itself places.
    private static func isModulePicture(_ path: String) -> Bool {
        [LampSyncFolderLayout.bookMediaDirectory, LampSyncFolderLayout.commentaryMediaDirectory,
         LampSyncFolderLayout.dictionaryMediaDirectory].contains { path.utf8.starts(with: ($0 + "/").utf8) }
    }

    // MARK: - Launch under the pass gate

    @MainActor static func atLaunch() async {
        guard enabled, !ModuleDatabase.shared.isSyncClaimed else { return }
        await atLaunch(manager: .shared, checks: .shared, conversion: .live) {
            if let storage = libraryEndpoint(for: ModuleSyncManager.shared.getStorage()) {
                LibrarySyncPass.schedule(on: storage, after: 0)
            }
        }
    }

    /// Give the move first use of the roots. If the splash stops waiting,
    /// claimSync still excludes an editor that got there first.
    @MainActor @discardableResult
    static func atLaunch(
        manager: ModuleSyncManager, checks: SyncCoordinator, conversion: LibraryConversion,
        listing: @escaping @MainActor () async -> Void = { await PhoneLibrary.launchTask.value },
        sleep: @escaping @Sendable (Duration) async throws -> Void = { try await Task.sleep(for: $0) },
        schedule: @escaping @MainActor () -> Void
    ) async -> Task<Void, Never>? {
        let store = manager.database
        precondition(conversion.database === store)
        guard !store.isSyncClaimed else { return nil }
        // A partial conversion is normal and needs no sync warning.
        let claims = await Task.detached { store.claimedKinds }.value
        guard claims.isSuperset(of: ModuleType.allCases) else { return nil }
        let start = DispatchTime.now().uptimeNanoseconds
        func elapsedMS() -> UInt64 { (DispatchTime.now().uptimeNanoseconds - start) / 1_000_000 }
        let task = Task {
            await listing()
            do {
                try await LibrarySyncPass.withPassGate(manager, waiting: true, schedule: schedule) {
                    guard !manager.database.isSyncClaimed else { return }
                    await checks.attemptMove(conversion, source: checks.moveSource.withLock { $0 }) {
                        .moving(await conversion.finishMove(manager: manager, checks: checks, source: nil))
                    }
                    if manager.database.isSyncClaimed {
                        LibraryConversionPreflight.LogLine(publicText: "LIBRARY MOVE sync claimed ms=\(elapsedMS())").write()
                    }
                }
            } catch {
                // Waiting for the gate throws only on cancellation.
                LibraryConversionPreflight.LogLine(publicText: "LIBRARY MOVE sync deferred=\(PhoneLibrary.errorCase(error))").write()
            }
        }
        let timeout: Duration = checks.settings.backend != .none ? .seconds(10) : .seconds(2)
        let finished = await PhoneLibrary.waitForTask(task, timeout: timeout, sleep: sleep)
        LibraryConversionPreflight.LogLine(
            publicText: "LIBRARY MOVE sync launch wait ms=\(elapsedMS()) finished=\(finished)"
        ).write()
        return task
    }

    enum Step: CaseIterable {
        case checked, staged, verified, recordsWritten, claimed, marked, resolved
    }

    enum Stop: String, Error, CaseIterable {
        case disabled, rootsInUse, missingClaims, switchPending, changed, unplaceable
    }

    static func marker(in root: URL) -> URL { root.appendingPathComponent(".lamp-phone-library") }

    /// Whether the library's sync was claimed, as its files say. The app's own
    /// never is under tests, which share its container.
    static func isMarked(libraryAt root: URL, isApp: Bool) -> Bool {
        (enabled || !isApp) && FileManager.default.fileExists(atPath: marker(in: root).path)
    }

    /// The caller owns the launch gate until the cached claim agrees with
    /// SQLite. Only fixtures can exercise the move while it is disabled.
    @discardableResult
    @MainActor static func run(
        manager: ModuleSyncManager, source: String?, checks: SyncCoordinator,
        trackingRoot: URL? = nil,
        afterHeldRead: @escaping @Sendable () async throws -> Void = {},
        after: @escaping @Sendable (Step) throws -> Void = { _ in },
        log: (String) -> Void = { LibraryConversionPreflight.LogLine(publicText: $0).write() }
    ) async -> LibraryConversion.Pause? {
        let store = manager.database
        guard manager.isSyncing, enabled || !store.isAppDatabase else {
            return .init(reason: Stop.disabled.rawValue, moduleID: nil)
        }
        do {
            let exceptions = try LibraryExceptions.load(checks.checkDefaults)
            let aside = OldStoreRemoval(database: store, defaults: checks.checkDefaults)
            try await move(store, exceptions: exceptions, aside: aside, source: source, selection: checks.moveSource,
                           trackingRoot: trackingRoot ?? store.phone.library.rootURL,
                           afterHeldRead: afterHeldRead, after: after) { milliseconds, handedOver, inventory, skips in
                await checks.recordsMoveCommitted(handedOver: handedOver)
                log("LIBRARY MOVE sync commit ms=\(milliseconds) \(skips)")
                for line in inventory { log("LIBRARY MOVE sync " + line) }
            }
        } catch {
            let reason = (error as? Stop)?.rawValue ?? PhoneLibrary.errorCase(error)
            log("LIBRARY MOVE sync deferred=\(reason)")
            if let source {
                if store.isSyncClaimed {
                    checks.libraryCheckStarted(source: source)
                    checks.libraryCheckFailed(source: source, reason: "Sync records moved but the library marker couldn’t be saved.")
                }
            }
            if !store.isSyncClaimed {
                if let stop = error as? Stop { return .init(reason: stop.rawValue, moduleID: nil) }
                return .failure(error)
            }
        }
        return nil
    }

    @concurrent private static func move(
        _ store: ModuleDatabase, exceptions: LibraryExceptions, aside: OldStoreRemoval, source: String?, selection: OSAllocatedUnfairLock<String?>,
        trackingRoot: URL, afterHeldRead: @Sendable () async throws -> Void, after: @Sendable (Step) throws -> Void,
        committed: @MainActor (UInt64, _ handedOver: [String], _ inventory: [String], _ skips: String) async -> Void
    ) async throws {
        let root = store.phone.library.rootURL
        let staging = root.appendingPathComponent(".lamp-sync-staged", isDirectory: true)
        if !store.isSyncClaimed {
            guard !store.rootsResolved else { throw Stop.rootsInUse }
            let generation = store.generation
            let wiped = try store.userDatabase.lastWipe()
            let snapshot = try store.read { db in
                try check(db, source: source, documents: store.documentsURL)
                return try Snapshot(db, active: source, wiped: wiped)
            }
            try after(.checked)

            let old = PhoneRoots(documents: store.documentsURL, library: nil)
            let new = PhoneRoots(documents: store.documentsURL, library: root)
            var copies = [Copy]()
            var links = Set<LampExactID>()
            try collect(old.reviewStore.directoryURL, into: new.reviewStore.directoryURL, copies: &copies,
                        path: LampSyncFolderLayout.writingReviewDirectory) { links.insert(LampExactID($0)) }
            let reviewFiles = copies.count
            try collect(old.documentStore.rootURL, into: new.documentStore.rootURL, copies: &copies,
                        path: LampSyncFolderLayout.writingWorkspacesDirectory) { links.insert(LampExactID($0)) }
            let documents = copies.count - reviewFiles
            // Not the phone's last listing, which can have missed one.
            let installed = try await store.phone.library.checkedModuleFiles()
            let skipped = try pictures(store, root: root, installed: installed, paths: snapshot.paths) {
                copies.append(Copy(from: $0, to: $1, path: $2))
            }.refused
            try discardAbandonedCopies(in: staging, root: trackingRoot, keeping: copies)
            for copy in copies { _ = try copy.stage(in: trackingRoot, trackingIn: staging) }
            try after(.staged)
            // Something else is in its place, and stays there. Neither is a
            // later version of the other as far as anyone can tell, so the
            // old one is saved and no server is said to have either.
            var placed = Set<LampExactID>(), unplaced = Set<LampExactID>(), kinds = Set<ModuleType>()
            var answered = [LampFileIdentity]()
            for copy in copies {
                let before = try LampFileIdentity(regularFileAt: copy.from)
                if try copy.stage(in: trackingRoot, trackingIn: staging) {
                    placed.insert(LampExactID(copy.path))
                } else {
                    kinds.insert(try aside.setAside(copy.from))
                    unplaced.insert(LampExactID(copy.path))
                }
                answered.append(before)
            }
            let unowned = try aside.setAsidePictures(besides: answered)
            kinds.formUnion(unowned.kinds)
            if !kinds.isEmpty { try aside.listOlderFiles(kinds) }
            try after(.verified)

            var records = snapshot.records
            for set in try await store.phone.library.highlightSets() {
                guard let id = set.moduleID, !id.isEmpty else { continue }
                let path = try LampSyncFolderLayout.modulePath(kind: .highlights, moduleID: id)
                for (source, history) in snapshot.records.sources {
                    guard let index = history.files.index(forKey: path),
                          LampExactID.same(history.files[index].key, path) else { continue }
                    records.sources[source]?.highlightModuleIDsBySet[set.id] = id
                }
            }
            // The active server first, to keep its removals where another is
            // spelled as an equivalent of it. Only one of the two can.
            let isActive = { (server: ServerDeletions) in LampExactID.same(server.source, source) }
            let waiting = snapshot.deletions.map {
                ServerDeletions(source: $0.source, rows: $0.rows, protected: exceptions.excludedRemovals($0.source))
            }
            let deletions = waiting.filter(isActive) + waiting.filter { !isActive($0) }
            try await handOver(deletions, active: source, library: store.phone.library,
                               records: &records, afterHeldRead: afterHeldRead)
            // A missing copy must be eligible for download at every source. So
            // of a module's pictures, only the ones placed keep their records.
            let absent = links.union(unplaced)
            for (source, history) in records.sources {
                records.sources[source]?.files = history.files.filter { path, _ in
                    if isModulePicture(path) { return placed.contains(LampExactID(path)) }
                    if absent.isEmpty { return true }
                    if let doc = LampWritingWorkspaceLayout.document(ofPath: path) {
                        let root = LampSyncFolderLayout.writingWorkspacesDirectory
                        let folder = root + "/" + doc.folder
                        return !absent.contains(LampExactID(root)) && !absent.contains(LampExactID(folder))
                            && !absent.contains(LampExactID(folder + "/" + doc.name))
                    }
                    let root = LampSyncFolderLayout.writingReviewDirectory
                    return !absent.contains(LampExactID(path))
                        && !(absent.contains(LampExactID(root)) && path.utf8.starts(with: (root + "/").utf8))
                }
            }
            try records.save(toLibraryAt: root)
            try after(.recordsWritten)
            let pictures = copies.count - reviewFiles - documents
            let marks = (try? markCount(in: new.reviewStore)).map(String.init) ?? "unknown"
            var inventory = ["sources=\(records.sources.count) pictures=\(pictures)"
                + " reviewFiles=\(reviewFiles) reviewMarks=\(marks) documents=\(documents)"]
            // Match preflight's anonymous labels because source keys contain account details.
            let sources = records.sources.sorted { LampExactID($0.key) < LampExactID($1.key) }
            for (index, entry) in sources.enumerated() {
                let name = LampExactID.same(entry.key, source) ? "active" : "source\(index + 1)"
                inventory.append("\(name)[records=\(entry.value.files.count)]")
            }

            let milliseconds = try store.claimSync(generation: generation) { db in
                try Task.checkCancellation()
                try check(db, source: source, documents: store.documentsURL)
                guard try Snapshot.rows(in: db) == snapshot.rows else { throw Stop.changed }
                guard try Snapshot.queue(in: db) == snapshot.queue else { throw Stop.changed }
                // Sample the selection last, after waiting for the writer.
                // Never make a settings edit wait on a SQLite transaction.
                if let source {
                    let active = selection.withLock { $0 }
                    guard LampExactID.same(active, source) else { throw Stop.changed }
                }
            }
            let handedOver = deletions.map(\.source).filter { !LampExactID.same($0, source) } + (source.map { [$0] } ?? [])
            let skips = "skippedLinks=\(links.count) skippedPictures=\(skipped)" + (kinds.isEmpty ? "" : " setAside=\(unplaced.count + unowned.files)")
            await committed(milliseconds, handedOver, inventory, skips)
            try after(.claimed)
        }
        // The claim stands without the marker. The next open writes it, and
        // the one after goes by it.
        try Data().write(to: marker(in: root), options: .atomic)
        try after(.marked)
        removeStaging(in: root)
        _ = store.roots
        try after(.resolved)
    }

    private static func markCount(in store: LampWritingReviewStore) throws -> Int {
        try store.reviewed().reduce(0) { count, target in
            guard let review = try store.review(writingID: target.writingID, documentKey: target.documentKey) else {
                throw Stop.changed
            }
            return count + review.marks.count
        }
    }

    private static func scratchFile(in root: URL) -> URL {
        root.appendingPathComponent(".lamp-sync-move-scratch")
    }

    // A kill after commit skips the next launch's move. Opening a claimed
    // database can also retire the extra names of our clones.
    static func removeStaging(in root: URL) {
        try? FileManager.default.removeItem(at: root.appendingPathComponent(".lamp-sync-staged"))
        try? FileManager.default.removeItem(at: scratchFile(in: root))
    }

    private static func check(_ db: Database, source: String?, documents: URL) throws {
        let kinds = try String.fetchAll(db, sql: "SELECT kind FROM library_claims")
        guard Set(ModuleType.allCases.map(\.rawValue)).isSubset(of: kinds),
              !kinds.contains("sync") else { throw Stop.missingClaims }
        let blockers = try LibraryConversionPreflight.blockers(in: db, source: source, documents: documents)
        if blockers.contains(.backendTransition) { throw Stop.switchPending }
    }

    // Ask the library directly. Its cached listing can predate an import.
    static func heldModules(_ library: LampLibrary, merging: Bool) async throws -> Set<LampExactID> {
        var held = Set<LampExactID>()
        func include(_ path: @autoclosure () throws -> String) throws {
            do {
                held.insert(LampExactID(try path()))
            } catch LampSyncFolderLayout.PathError.unsafe where merging {
                LibraryConversionPreflight.LogLine(publicText: "LIBRARY MOVE skipped holding: unmappable module ID").write()
            }
        }
        for file in try await library.checkedModuleFiles() {
            try include(try file.syncPath())
        }
        for module in try await library.editableModules() {
            try include(try LampSyncFolderLayout.modulePath(kind: .init(module.kind), moduleID: module.id))
        }
        for set in try await library.highlightSets() {
            if let id = set.moduleID, !id.isEmpty {
                try include(try LampSyncFolderLayout.modulePath(kind: .highlights, moduleID: id))
            }
        }
        return held
    }

    static func handOverKey(_ source: String) -> String {
        "LibrarySync.handedOver.v1." + Data(source.utf8).base64EncodedString()
    }

    /// What the old store still had to tell one server.
    private struct ServerDeletions {
        let source: String
        let rows: [SyncPendingManifestChange]
        /// Never to be deleted there, whatever the rows say.
        let protected: Set<LampExactID>
    }

    /// For a server the move left out, as one by an earlier build left all but
    /// the active one, or whose key was lost to a kill just after the claim.
    @concurrent static func mergeDeletions(
        _ deletions: [SyncPendingManifestChange], at store: ModuleDatabase, source: String, protected: Set<LampExactID> = []
    ) async throws {
        var records = try store.fileRecords()
        let before = records
        try await handOver([.init(source: source, rows: deletions, protected: protected)], active: source,
                           library: store.phone.library, records: &records, merge: true, afterHeldRead: {})
        if records != before { try records.save(toLibraryAt: store.phone.library.rootURL) }
    }

    /// Each deletion goes in the queue for the server it was waiting for, at
    /// the time it had there. A server keeps a copy written after the time it
    /// is told, so another's would delete too much or too little.
    private static func handOver(
        _ servers: [ServerDeletions], active: String?, library: LampLibrary,
        records: inout LampSyncFileRecords, merge: Bool = false, afterHeldRead: @Sendable () async throws -> Void
    ) async throws {
        // Only the server in use is worth stopping the move for.
        let lenient = servers.allSatisfy { merge || !LampExactID.same($0.source, active) || $0.rows.isEmpty }
        var handed: [(path: String, at: Int64, source: String)] = []
        var seeds: [(source: String, files: [String: LampSyncFileRecords.Record])] = []
        if servers.contains(where: { !$0.rows.isEmpty }) {
            let held = try await heldModules(library, merging: lenient)
            try await afterHeldRead()
            // Two spellings that are one text can be two files on a server, and
            // are one key in core's records. A removal of either might take the
            // other's file. Not handed over, its module comes back once.
            let heldPaths = Set(held.map(\.string))
            var seen: [String: LampExactID] = [:]
            for server in servers where !server.rows.isEmpty {
                let key = LampExactID(server.source)
                let earlier = seen[server.source] ?? records.sources.index(forKey: server.source).map { LampExactID(records.sources[$0].key) }
                guard earlier == nil || earlier == key else {
                    LibraryConversionPreflight.LogLine(publicText: "LIBRARY MOVE skipped removals: ambiguous source").write()
                    continue
                }
                seen[server.source] = key
                // A revision belongs to the exact path. Core carries only
                // the upload digest from Devotionals/ to Writing/.
                let found = records.sources.index(forKey: server.source).map { records.sources[$0] }
                let existing = Set(found?.value.files.keys.map { LampExactID($0) } ?? [])
                let hasRecords = found != nil
                var spellings: [String: Set<LampExactID>] = [:]
                for path in existing.map(\.string) + server.rows.map({ NotesSyncSnapshot.currentPath($0.path).string }) {
                    spellings[path, default: []].insert(LampExactID(path))
                }
                var files = [String: LampSyncFileRecords.Record]()
                for deletion in server.rows {
                    let key = NotesSyncSnapshot.currentPath(deletion.path)
                    let path = key.string
                    // One held here is here for every server, as in core's queue.
                    guard !server.protected.contains(key), !held.contains(key),
                          LampSyncLocalDeletion.target(of: path) != .collection else { continue }
                    guard spellings[path]?.count == 1, !heldPaths.contains(path) else {
                        LibraryConversionPreflight.LogLine(publicText: "LIBRARY MOVE skipped removal: ambiguous path").write()
                        continue
                    }
                    let kind = LampSyncFolderLayout.kind(of: path)
                    // These were queued for the server in use whether or not
                    // it had the file from here. Named without a sign that it
                    // did, another device's document would go.
                    if deletion.revision == nil, kind == .writingDocument || kind == .writingReview,
                       !hasRecords || !existing.contains(key) { continue }
                    handed.append((path, deletion.at, server.source))
                    guard !existing.contains(key) else { continue }
                    if LampExactID.same(deletion.path, path), let revision = deletion.revision {
                        files[path] = .init(installedRevision: revision)
                    } else if kind == .module(.notes) || kind == .module(.devotionals), files[path] == nil {
                        // Core forgets unagreed module removals. The old phone
                        // queued these only when it had an agreement.
                        let digest = records.record(deletion.path, in: server.source)?.uploadedDigest
                        files[path] = .init(uploadedDigest: digest)
                    }
                }
                if !files.isEmpty { seeds.append((server.source, files)) }
            }
        }
        let root = library.rootURL
        handed = try LampSyncRemovedModules.update(inLibraryAt: root) { live in
            // Before the claim the queue holds only what an earlier attempt
            // wrote. After it, it holds what has been removed here since.
            if !merge { live = LampSyncRemovedModules() }
            return handed.filter { path, time, source in
                if let index = live.removedAt.index(forKey: path), !LampExactID.same(live.removedAt[index].key, path) {
                    LibraryConversionPreflight.LogLine(publicText: "LIBRARY MOVE skipped removal: ambiguous path").write()
                    return false
                }
                live.record(path, at: time, for: source)
                return true
            }
        }
        guard !handed.isEmpty else { return }
        // A create may already have cancelled its removal before we wrote.
        // After this read the creator itself will cancel under the same lock.
        let nowHeld = try await heldModules(library, merging: lenient)
        let carried = Dictionary(handed.map { ($0.path, $0.at) }, uniquingKeysWith: max)
        try LampSyncRemovedModules.forget(nowHeld.map(\.string), carried: carried, inLibraryAt: root)
        // Under any spelling, as the queue goes by: a record with neither a
        // file nor a removal waiting could be taken for one.
        let heldNow = Set(nowHeld.map(\.string))
        for (source, files) in seeds {
            for (path, seed) in files where !heldNow.contains(path) && carried[path] != nil {
                records.sources[source, default: .init()].files[path] = seed
            }
        }
    }

    /// The deletions the old store holds for this server. What is on it stays
    /// when this device is wiped. A wipe before the claim took the person's own
    /// rows with it, and one since finds them all older, whatever their dates.
    /// A module's removal still goes. A `retired` store with no date lost it to
    /// a power cut, which kept only the marker, so any wipe counts as since.
    ///
    /// None goes that could be another server's, or of another file: what it
    /// was for comes back once.
    static func deletions(
        in db: Database, source: String, active: String?, wiped: Int64?, retired: Bool
    ) throws -> [SyncPendingManifestChange] {
        let claimed = try ModuleDatabase.syncClaimed(in: db)
        let over = if let wiped { claimed.map { wiped >= $0 } ?? retired } else { false }
        let rows = try SyncPendingManifestChange.filter(Column("source") == source)
            .order(Column("at"), Column("path")).fetchAll(db)
            .filter { $0.change == .delete && !(over && isPersonal($0)) }
        guard !rows.isEmpty else { return [] }
        guard try Servers(db, active: active).mayRemove(at: source) else {
            LibraryConversionPreflight.LogLine(publicText: "LIBRARY MOVE skipped removals: ambiguous source").write()
            return []
        }
        // The records keep one spelling of a path. The other may be of a file
        // the server has too. Core's queue has one key for both, whichever
        // servers they are waiting for.
        let spellings = try spellings(in: db, source: source, withRemovals: true)
        return rows.filter { row in
            guard spellings[NotesSyncSnapshot.currentPath(row.path).string]?.count == 1 else {
                LibraryConversionPreflight.LogLine(publicText: "LIBRARY MOVE skipped removal: ambiguous path").write()
                return false
            }
            return true
        }
    }

    /// Every spelling the old store has of each path at one server, by the text
    /// they are all read as. One that holds a NUL is read only as far as that,
    /// so what it is read as counts as another.
    private static func spellings(in db: Database, source: String, withRemovals: Bool = false) throws -> [String: Set<LampExactID>] {
        var spellings: [String: Set<LampExactID>] = [:]
        for bytes in try Data.fetchAll(db, sql: """
            SELECT CAST(path AS BLOB) FROM sync_file_records WHERE source = :source
            UNION SELECT CAST(path AS BLOB) FROM sync_pending_manifest_changes
            WHERE source = :source OR (:removals AND change = 'delete')
            """, arguments: ["source": source, "removals": withRemovals]) {
            let read = NotesSyncSnapshot.currentPath(String(decoding: bytes.prefix { $0 != 0 }, as: UTF8.self))
            spellings[read.string, default: []].insert(read)
            if bytes.contains(0) { spellings[read.string]?.insert(LampExactID(String(decoding: bytes, as: UTF8.self))) }
        }
        return spellings
    }

    /// The servers the old store names. Core has one key for two addresses
    /// that are one text, so what is known of one would be taken for the
    /// other. Of those only the one in use, spelled exactly so, is kept.
    private struct Servers {
        let recorded: Set<LampExactID>
        private let active: String?
        private var spellings: [String: Set<LampExactID>] = [:]

        init(_ db: Database, active: String?) throws {
            // Read as text, an address would end at a NUL and be another's.
            func named(_ table: String) throws -> Set<LampExactID> {
                Set(try Data.fetchAll(db, sql: "SELECT DISTINCT CAST(source AS BLOB) FROM \(table)")
                    .filter { !$0.contains(0) }.map { LampExactID(String(decoding: $0, as: UTF8.self)) })
            }
            self.active = active
            recorded = try named("sync_file_records")
            for server in try recorded.union(named("sync_pending_manifest_changes")).union(active.map { [LampExactID($0)] } ?? []) {
                spellings[server.string, default: []].insert(server)
            }
        }

        func isCertain(_ source: String) -> Bool {
            LampExactID.same(source, active) || spellings[source]?.count == 1
        }

        /// With records of only another spelling, nothing says what this one has.
        func mayRemove(at source: String) -> Bool {
            isCertain(source) && (recorded.contains(LampExactID(source)) || spellings[source]?.isDisjoint(with: recorded) != false)
        }
    }

    static func isPersonal(_ row: SyncPendingManifestChange) -> Bool {
        LibrarySyncPass.isPersonal(NotesSyncSnapshot.currentPath(row.path).string)
    }

    private struct Snapshot {
        let rows: [Row]
        var records = LampSyncFileRecords()

        let queue: [Row]
        /// Every server's, not only the active one's: the old store goes, and
        /// what it still had to tell another would go with it.
        let deletions: [(source: String, rows: [SyncPendingManifestChange])]
        /// Every file recorded at any server, those whose records aren't kept
        /// included: its pictures are still here.
        var paths: [String] = []

        init(_ db: Database, active: String?, wiped: Int64?) throws {
            queue = try Self.queue(in: db)
            deletions = try String.fetchAll(db, sql: """
                SELECT DISTINCT source FROM sync_pending_manifest_changes
                WHERE change = 'delete' AND instr(CAST(source AS BLOB), x'00') = 0 ORDER BY source
                """).map {
                ($0, try LibraryRecordsMove.deletions(in: db, source: $0, active: active, wiped: wiped, retired: false))
            }
            rows = try Self.rows(in: db)
            let servers = try Servers(db, active: active)
            var dropped = 0
            for source in servers.recorded.sorted().map(\.string) {
                guard var history = try ModuleDatabase.libraryRecords(source: source, in: db).sources[source] else { continue }
                paths += history.files.keys
                // Without them this is a new device to that server: what is
                // there comes back once, and nothing goes.
                guard servers.isCertain(source) else {
                    dropped += 1
                    continue
                }
                let cut = Set(try LibraryRecordsMove.spellings(in: db, source: source).filter { $0.value.contains { $0.string.utf8.contains(0) } }.keys)
                history.files = history.files.filter { !cut.contains(NotesSyncSnapshot.currentPath($0.key).string) }
                // An upload no bundle has named yet left its revision here and
                // a write to announce. The write stays behind, so core has to
                // see that it is still to be named.
                for write in try SyncPendingManifestChange.filter(Column("source") == source && Column("change") == "write").fetchAll(db) {
                    guard let index = history.files.index(forKey: write.path), LampExactID.same(history.files[index].key, write.path),
                          let revision = write.revision, LampExactID.same(history.files[index].value.installedRevision, revision)
                    else { continue }
                    history.files.values[index].installedRevision = nil
                    history.files.values[index].pendingRevision = revision
                }
                records.sources[source] = history
            }
            if dropped > 0 {
                LibraryConversionPreflight.LogLine(publicText: "LIBRARY MOVE skipped records: ambiguous source count=\(dropped)").write()
            }
        }

        static func queue(in db: Database) throws -> [Row] {
            try Row.fetchAll(db, sql: """
                SELECT CAST(source AS BLOB), CAST(path AS BLOB), CAST(change AS BLOB),
                       CAST(revision AS BLOB), CAST(replacing AS BLOB), at
                FROM sync_pending_manifest_changes ORDER BY source, path
                """)
        }

        // Compare even the rows hidden by canonical path folding. Cast
        // text to bytes so a spelling-only edit invalidates the snapshot.
        static func rows(in db: Database) throws -> [Row] {
            try Row.fetchAll(db, sql: """
                SELECT CAST(source AS BLOB), CAST(path AS BLOB), CAST(last_revision AS BLOB),
                       CAST(uploaded_digest AS BLOB), updated_at, CAST(pending_revision AS BLOB), offered
                FROM sync_file_records ORDER BY source, path
                """)
        }
    }

    /// Keep the paths as found, including files of writings with no row.
    private static func collect(
        _ from: URL, into to: URL, copies: inout [Copy], path: String = "",
        skip: (String) throws -> Void = { _ in throw Stop.unplaceable }
    ) throws {
        let fm = FileManager.default
        let keys: Set<URLResourceKey> = [.isDirectoryKey, .isRegularFileKey, .isSymbolicLinkKey]
        do {
            if try from.resourceValues(forKeys: keys).isSymbolicLink == true { return try skip(path) }
        } catch CocoaError.fileReadNoSuchFile { return }
        for file in try fm.contentsOfDirectory(at: from, includingPropertiesForKeys: Array(keys)) {
            let info = try file.resourceValues(forKeys: keys)
            let target = to.appendingPathComponent(file.lastPathComponent)
            let child = path + "/" + file.lastPathComponent.precomposedStringWithCanonicalMapping
            if info.isSymbolicLink == true {
                try skip(child)
            } else if info.isDirectory == true {
                try collect(file, into: target, copies: &copies, path: child, skip: skip)
            } else if info.isRegularFile == true {
                copies.append(Copy(from: file, to: target, path: child))
            }
        }
    }

    /// A retry can follow a deletion or rename in the still-active old
    /// store. A private hard link identifies each clone we installed,
    /// even across a kill. Never infer ownership from a missing source.
    private static func discardAbandonedCopies(in staging: URL, root: URL, keeping copies: [Copy]) throws {
        var previous = [Copy]()
        try collect(staging, into: root, copies: &previous)
        let current = try Set(copies.map { try $0.relativePath(in: root) })
        for old in previous where try !current.contains(old.relativePath(in: root)) {
            try old.discardTrackedCopy()
        }
    }

    private struct Copy {
        let from: URL
        let to: URL
        /// What sync knows the file by.
        let path: String

        // Only invoked on a pair of paths in the staging tree and the
        // library, never on the person's original in Documents.
        func discardTrackedCopy() throws {
            let fm = FileManager.default
            let tracked = try LampFileIdentity(regularFileAt: from)
            // What isn't a file is never our clone.
            if try PathKind(at: to) == .file, try LampFileIdentity(regularFileAt: to).place == tracked.place {
                try fm.removeItem(at: to)
            }
            try fm.removeItem(at: from)
        }

        func relativePath(in root: URL) throws -> String {
            guard let path = LampPath.relativePath(of: to, under: root) else { throw Stop.unplaceable }
            return path
        }

        /// False if something this move didn't put there is in the way, or
        /// the path is too long for the library. One that can't be read
        /// throws, as it may be the same file.
        func stage(in root: URL, trackingIn staging: URL) throws -> Bool {
            try Task.checkCancellation()
            let fm = FileManager.default
            try fm.makeReadable(from)
            let source = try LampFileIdentity(regularFileAt: from)
            if try PathKind(at: to) == .file, try LampFileIdentity(regularFileAt: to).size == source.size,
               try LampSyncContentRevision.digest(forFileAt: from) == LampSyncContentRevision.digest(forFileAt: to) { return true }
            let link = staging.appendingPathComponent(try relativePath(in: root))
            if try PathKind(at: link) != .nothing {
                try Copy(from: link, to: to, path: path).discardTrackedCopy()
            }
            // Even a link that leads nowhere has the name.
            if try PathKind(at: to) != .nothing { return false }
            // A kill during a copy must leave no partial file for gather.
            // One scratch file outside the trees, reused under the pass gate.
            let scratch = scratchFile(in: root)
            // The link's path is the longer of the two, so with room for it
            // there is room in the library.
            do { try fm.createDirectory(at: link.deletingLastPathComponent(), withIntermediateDirectories: true) }
            catch CocoaError.fileWriteInvalidFileName { return false }
            do { try fm.createDirectory(at: to.deletingLastPathComponent(), withIntermediateDirectories: true) }
            catch CocoaError.fileWriteFileExists { return false }
            if fm.fileExists(atPath: scratch.path) { try fm.removeLocked(scratch) }
            defer { try? fm.removeItem(at: scratch) }
            try fm.copyUnlocked(at: from, to: scratch)
            // Link the clone, never the original. Record ownership before
            // publishing so an interrupted rename leaves a retryable pair.
            do { try fm.linkItem(at: scratch, to: link) } catch CocoaError.fileWriteInvalidFileName { return false }
            guard renamex_np(scratch.path, to.path, UInt32(RENAME_EXCL)) == 0 else {
                let failure = errno
                if failure == EEXIST {
                    try fm.removeItem(at: link)
                    return false
                }
                throw POSIXError(POSIXErrorCode(rawValue: failure) ?? .EIO)
            }
            return true
        }
    }
}

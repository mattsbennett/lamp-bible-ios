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
            let store = try ModuleDatabase(readOnlyAt: live.fileURL)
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
            line += try pictures(store, phone: live.phone, paths: scan.mediaPaths)
            line += " removals=\(LampSyncRemovedModules.load(fromLibraryAt: root).removedAt.count)"
            line += " setsWithoutModuleID=\(scan.missingModuleID)"
            line += " rejectedHighlights=\(rejected.values.reduce(0) { $0 + $1.count })"
            line += " availableBytes=" + (capacity(store.fileURL).map(String.init) ?? "unknown")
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

    private static func pictures(_ store: ModuleDatabase, phone: PhoneLibrary, paths: [String],
                                 skip: (String) -> Void = { _ in }, stage: ((URL, URL) -> Void)? = nil) throws -> String {
        typealias Media = LampBookMediaFiles
        guard let installed = phone.installedModuleFiles else {
            if stage != nil { throw Stop.noListing }
            return " pictures=unknown"
        }
        let cache = ModuleMediaStorage(documentsURL: store.documentsURL)
        let root = phone.library.rootURL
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
        for item in pictures.unplaceable { skip(LampSyncFolderLayout.bookMediaDirectory + "/" + item.path) }
        let bookCount = pictures.files.filter { file in
            guard let target = Media.installURL(forRemotePath: file.remotePath, folders: {
                Media.libraryFolders(libraryRootURL: root, moduleID: $0, kind: .book, otherModulesOfKind: books)
            }) else { skip(file.remotePath); return false }
            stage?(file.url, target)
            return true
        }.count
        refused += pictures.files.count - bookCount
        func count(_ kind: Media.Kind, _ ids: Media.PlainIDs, _ folders: Media.PlainFolders) -> Int {
            let pictures = Media.outgoing(ids: ids, folders: folders)
            let folder = kind == .commentary ? LampSyncFolderLayout.commentaryMediaDirectory : LampSyncFolderLayout.dictionaryMediaDirectory
            for item in pictures.unplaceable { skip(folder + "/" + item.path) }
            let destination: Media.PlainFolders = {
                Media.libraryFolders(libraryRootURL: root, moduleID: $0, kind: kind, otherModulesOfKind: $1)
            }
            let placed = pictures.files.filter { file in
                let target = kind == .commentary
                    ? Media.installURL(forCommentaryRemotePath: file.remotePath, ids: ids, folders: destination)
                    : Media.installURL(forDictionaryRemotePath: file.remotePath, ids: ids, folders: destination)
                guard let target else { skip(file.remotePath); return false }
                stage?(file.url, target)
                return true
            }.count
            refused += pictures.unplaceable.count + pictures.files.count - placed
            return placed
        }
        let commentary = count(.commentary, .init(commentaries: ids(.commentary), remotePaths: paths),
                               cache.commentaryFolders(for:among:))
        let dictionary = count(.dictionary, .init(dictionaries: ids(.dictionary), remotePaths: paths),
                               cache.dictionaryFolders(for:among:))
        return " bookPictures=\(bookCount) commentaryPictures=\(commentary) dictionaryPictures=\(dictionary)"
            + " unplaceable=\(refused)"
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
                    if conversion.finalMode {
                        await checks.attemptMove(conversion, source: checks.moveSource.withLock { $0 }) {
                            .moving(await conversion.finishMove(manager: manager, checks: checks, source: nil))
                        }
                    } else {
                        await run(manager: manager, source: LibraryConversionPreflight.librarySource(for: checks.settings),
                                  checks: checks, finalMode: false)
                    }
                    if manager.database.isSyncClaimed {
                        LibraryConversionPreflight.LogLine(publicText: "LIBRARY MOVE sync claimed ms=\(elapsedMS())").write()
                    }
                }
            } catch {
                // Waiting for the gate throws only on cancellation.
                if !conversion.finalMode, !manager.database.isSyncClaimed, let source = LibraryConversionPreflight.librarySource(for: checks.settings) {
                    checks.recordsMoveDeferred(source: source)
                }
                LibraryConversionPreflight.LogLine(publicText: "LIBRARY MOVE sync deferred=\(PhoneLibrary.errorCase(error))").write()
            }
        }
        let timeout: Duration = conversion.finalMode && checks.settings.backend != .none ? .seconds(10) : .seconds(2)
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
        case disabled, rootsInUse, missingClaims, switchPending, queued, changed, noListing, unplaceable, ambiguous
    }

    static func marker(in root: URL) -> URL { root.appendingPathComponent(".lamp-phone-library") }

    /// The caller owns the launch gate until the cached claim agrees with
    /// SQLite. Only fixtures can exercise the move while it is disabled.
    @discardableResult
    @MainActor static func run(
        manager: ModuleSyncManager, source: String?, checks: SyncCoordinator,
        finalMode: Bool = LibraryConversion.finalEnabled,
        trackingRoot: URL? = nil,
        afterHeldRead: @escaping @Sendable () async throws -> Void = {},
        after: @escaping @Sendable (Step) throws -> Void = { _ in },
        log: (String) -> Void = { LibraryConversionPreflight.LogLine(publicText: $0).write() }
    ) async -> LibraryConversion.Pause? {
        let store = manager.database
        guard manager.isSyncing, enabled || !store.isAppDatabase else {
            return finalMode ? .init(reason: Stop.disabled.rawValue, moduleID: nil) : nil
        }
        do {
            let protected = try finalMode ? LibraryExceptions.load(checks.checkDefaults).excludedRemovals(source) : []
            try await move(store, protected: protected, source: source, finalMode: finalMode, selection: checks.moveSource,
                           trackingRoot: trackingRoot ?? store.phone.library.rootURL,
                           afterHeldRead: afterHeldRead, after: after) { milliseconds, inventory, skips in
                await checks.recordsMoveCommitted(handedOver: finalMode ? source : nil)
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
                } else if !finalMode {
                    checks.recordsMoveDeferred(source: source)
                }
            }
            if finalMode, !store.isSyncClaimed {
                if let stop = error as? Stop { return .init(reason: stop.rawValue, moduleID: nil) }
                return .failure(error)
            }
        }
        return nil
    }

    @concurrent private static func move(
        _ store: ModuleDatabase, protected: Set<LampExactID>, source: String?, finalMode: Bool, selection: OSAllocatedUnfairLock<String?>,
        trackingRoot: URL, afterHeldRead: @Sendable () async throws -> Void, after: @Sendable (Step) throws -> Void,
        committed: @MainActor (UInt64, [String], String) async -> Void
    ) async throws {
        let root = store.phone.library.rootURL
        let staging = root.appendingPathComponent(".lamp-sync-staged", isDirectory: true)
        if !store.isSyncClaimed {
            guard !store.rootsResolved else { throw Stop.rootsInUse }
            let generation = store.generation
            let snapshot = try store.read { db in
                try check(db, source: source, documents: store.documentsURL, finalMode: finalMode)
                return try Snapshot(db, active: finalMode ? source : nil, finalMode: finalMode)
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
            let paths = snapshot.records.sources.values.flatMap { $0.files.keys }
            var skippedPictures = Set<LampExactID>()
            var skipped = 0
            _ = try pictures(store, phone: store.phone, paths: paths, skip: {
                skipped += 1
                skippedPictures.insert(LampExactID($0))
            }) {
                copies.append(Copy(from: $0, to: $1))
            }
            try discardAbandonedCopies(in: staging, root: trackingRoot, keeping: copies)
            for copy in copies { try copy.stage(in: trackingRoot, trackingIn: staging) }
            try after(.staged)
            for copy in copies { try copy.stage(in: trackingRoot, trackingIn: staging) }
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
            if finalMode {
                try await handOver(snapshot.deletions, protected: protected, source: source, library: store.phone.library,
                                   records: &records, afterHeldRead: afterHeldRead)
            }
            // A missing copy must be eligible for download at every source.
            if !links.isEmpty || !skippedPictures.isEmpty {
                for (source, history) in records.sources {
                    records.sources[source]?.files = history.files.filter { path, _ in
                        if skippedPictures.contains(LampExactID(path)) { return false }
                        if links.isEmpty { return true }
                        if let doc = LampWritingWorkspaceLayout.document(ofPath: path) {
                            let root = LampSyncFolderLayout.writingWorkspacesDirectory
                            let folder = root + "/" + doc.folder
                            return !links.contains(LampExactID(root)) && !links.contains(LampExactID(folder))
                                && !links.contains(LampExactID(folder + "/" + doc.name))
                        }
                        let root = LampSyncFolderLayout.writingReviewDirectory
                        return !links.contains(LampExactID(path))
                            && !(links.contains(LampExactID(root)) && path.utf8.starts(with: (root + "/").utf8))
                    }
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
                try check(db, source: source, documents: store.documentsURL, finalMode: finalMode)
                guard try Snapshot.rows(in: db) == snapshot.rows else { throw Stop.changed }
                if finalMode {
                    guard try Snapshot.queue(in: db) == snapshot.queue else { throw Stop.changed }
                    // Sample the selection last, after waiting for the writer.
                    // Never make a settings edit wait on a SQLite transaction.
                    if let source {
                        let active = selection.withLock { $0 }
                        guard LampExactID.same(active, source) else { throw Stop.changed }
                    }
                }
            }
            await committed(milliseconds, inventory, "skippedLinks=\(links.count) skippedPictures=\(skipped)")
            try after(.claimed)
        }
        // The marker is repairable. Only SQLite selects the pass.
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

    private static func check(_ db: Database, source: String?, documents: URL, finalMode: Bool) throws {
        let kinds = try String.fetchAll(db, sql: "SELECT kind FROM library_claims")
        guard Set(ModuleType.allCases.map(\.rawValue)).isSubset(of: kinds),
              !kinds.contains("sync") else { throw Stop.missingClaims }
        let blockers = try LibraryConversionPreflight.blockers(in: db, source: source, documents: documents)
        if blockers.contains(.backendTransition) { throw Stop.switchPending }
        if !finalMode, blockers.contains(.pendingManifestChange) { throw Stop.queued }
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
        for file in try await library.installedModuleFiles() {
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

    @concurrent static func mergeDeletions(
        _ deletions: [SyncPendingManifestChange], at store: ModuleDatabase, source: String, protected: Set<LampExactID> = []
    ) async throws {
        var records = try store.fileRecords()
        let before = records
        try await handOver(deletions, protected: protected, source: source, library: store.phone.library,
                           records: &records, merge: true, afterHeldRead: {})
        if records != before { try records.save(toLibraryAt: store.phone.library.rootURL) }
    }

    private static func handOver(
        _ deletions: [SyncPendingManifestChange], protected: Set<LampExactID>, source: String?, library: LampLibrary,
        records: inout LampSyncFileRecords, merge: Bool = false, afterHeldRead: @Sendable () async throws -> Void
    ) async throws {
        var removals = LampSyncRemovedModules()
        var seeds = [String: LampSyncFileRecords.Record]()
        if let source, !deletions.isEmpty {
            let held = try await heldModules(library, merging: merge)
            try await afterHeldRead()
            // A revision belongs to the exact path. Core carries only
            // the upload digest from Devotionals/ to Writing/.
            let existing = Set(records.sources[source]?.files.keys.map { LampExactID($0) } ?? [])
            for deletion in deletions {
                let key = NotesSyncSnapshot.currentPath(deletion.path)
                let path = key.string
                guard !protected.contains(key), !held.contains(key), LampSyncLocalDeletion.target(of: path) != .collection else { continue }
                removals.record(path, at: deletion.at)
                guard !existing.contains(key) else { continue }
                let kind = LampSyncFolderLayout.kind(of: path)
                if LampExactID.same(deletion.path, path), let revision = deletion.revision {
                    seeds[path] = .init(installedRevision: revision)
                } else if kind == .module(.notes) || kind == .module(.devotionals), seeds[path] == nil {
                    // Core forgets unagreed module removals. The old phone
                    // queued these only when it had an agreement.
                    let digest = records.record(deletion.path, in: source)?.uploadedDigest
                    seeds[path] = .init(uploadedDigest: digest)
                }
            }
        }
        let root = library.rootURL
        try LampSyncRemovedModules.update(inLibraryAt: root) { live in
            if merge {
                for (path, time) in removals.removedAt { live.record(path, at: time) }
            } else {
                live = removals
            }
        }
        guard let source, !removals.removedAt.isEmpty else { return }
        // A create may already have cancelled its removal before we wrote.
        // After this read the creator itself will cancel under the same lock.
        let nowHeld = try await heldModules(library, merging: merge)
        try LampSyncRemovedModules.forget(nowHeld.map(\.string), carried: removals.removedAt, inLibraryAt: root)
        if let index = records.sources.index(forKey: source),
           !LampExactID.same(records.sources[index].key, source) {
            guard merge else { throw Stop.ambiguous }
            LibraryConversionPreflight.LogLine(publicText: "LIBRARY MOVE skipped seeds: ambiguous source").write()
            return
        }
        for (path, seed) in seeds where !nowHeld.contains(LampExactID(path)) {
            guard records.record(path, in: source) == nil else {
                guard merge else { throw Stop.ambiguous }
                LibraryConversionPreflight.LogLine(publicText: "LIBRARY MOVE skipped seed: ambiguous path").write()
                continue
            }
            records.sources[source, default: .init()].files[path] = seed
        }
    }

    static func deletions(in db: Database, source: String) throws -> [SyncPendingManifestChange] {
        try SyncPendingManifestChange.filter(Column("source") == source)
            .order(Column("at"), Column("path")).fetchAll(db).filter { $0.change == .delete }
    }

    private struct Snapshot {
        let rows: [Row]
        var records = LampSyncFileRecords()

        let queue: [Row]
        let deletions: [SyncPendingManifestChange]

        init(_ db: Database, active: String?, finalMode: Bool) throws {
            queue = finalMode ? try Self.queue(in: db) : []
            if let active {
                deletions = try LibraryRecordsMove.deletions(in: db, source: active)
            } else {
                deletions = []
            }
            rows = try Self.rows(in: db)
            for source in try String.fetchAll(db, sql: "SELECT DISTINCT source FROM sync_file_records") {
                // SQLite can represent two endpoints core's String keys
                // would collapse. Never silently discard one of them.
                guard records.sources[source] == nil, !source.utf8.contains(0) else { throw Stop.ambiguous }
                records.sources[source] = try ModuleDatabase.libraryRecords(source: source, in: db).sources[source]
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
                copies.append(Copy(from: file, to: target))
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

        // Only invoked on a pair of paths in the staging tree and the
        // library, never on the person's original in Documents.
        func discardTrackedCopy() throws {
            let fm = FileManager.default
            let tracked = try LampFileIdentity(regularFileAt: from)
            if fm.fileExists(atPath: to.path), try LampFileIdentity(regularFileAt: to).place == tracked.place {
                try fm.removeItem(at: to)
            }
            try fm.removeItem(at: from)
        }

        func relativePath(in root: URL) throws -> String {
            guard let path = LampPath.relativePath(of: to, under: root) else { throw Stop.unplaceable }
            return path
        }

        func stage(in root: URL, trackingIn staging: URL) throws {
            try Task.checkCancellation()
            let fm = FileManager.default
            let source = try LampFileIdentity(regularFileAt: from)
            if fm.fileExists(atPath: to.path) {
                let staged = try LampFileIdentity(regularFileAt: to)
                if source.size == staged.size, fm.contentsEqual(atPath: from.path, andPath: to.path) { return }
            }
            let link = staging.appendingPathComponent(try relativePath(in: root))
            if fm.fileExists(atPath: link.path) {
                try Copy(from: link, to: to).discardTrackedCopy()
            }
            // A kill during a copy must leave no partial file for gather.
            // One scratch file outside the trees, reused under the pass gate.
            let scratch = scratchFile(in: root)
            try fm.createDirectory(at: to.deletingLastPathComponent(), withIntermediateDirectories: true)
            if fm.fileExists(atPath: scratch.path) { try fm.removeItem(at: scratch) }
            defer { try? fm.removeItem(at: scratch) }
            try fm.copyItem(at: from, to: scratch)
            // Link the clone, never the original. Record ownership before
            // publishing so an interrupted rename leaves a retryable pair.
            try fm.createDirectory(at: link.deletingLastPathComponent(), withIntermediateDirectories: true)
            try fm.linkItem(at: scratch, to: link)
            guard renamex_np(scratch.path, to.path, UInt32(RENAME_EXCL)) == 0 else {
                if errno == EEXIST { throw Stop.unplaceable }
                throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
            }
        }
    }
}

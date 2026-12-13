import CryptoKit
import Foundation
import GRDB
import LampCore
import LampModuleKit
import os

/// Only a file still matching our staging note can be pruned. Only usermodules.db
/// decides which store owns a kind, including on the first launch after a kill.
struct LibraryConversion {
    static let enabledKinds: [ModuleType] = []
    static let live = LibraryConversion(
        database: .shared, phone: .shared,
        support: FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0],
        isSyncOff: liveSyncOff { UserDatabase.shared.getSyncSettings() }
    )

    static func liveSyncOff(_ settings: @escaping () -> SyncSettings?) -> () -> Bool {
        { (settings() ?? .default).backend == .none }
    }

    @MainActor static let launchTask = Task {
        guard !enabledKinds.isEmpty else { return }
        await PhoneLibrary.launchTask.value
        await SearchIndexMaintenance.waitUntilFinished()
        await live.runAtLaunch(manager: .shared) {
            if let storage = libraryEndpoint(for: ModuleSyncManager.shared.getStorage()) {
                LibrarySyncPass.schedule(on: storage, after: 0)
            }
        }
    }

    @MainActor func runAtLaunch(manager: ModuleSyncManager, schedule: () -> Void) async {
        let off = await Task.detached { isSyncOff() }.value
        guard off, !manager.isSyncing else { return }
        LibrarySyncPass.takeGate(manager)
        defer { LibrarySyncPass.releaseGate(manager, schedule: schedule) }
        await run(source: nil, server: nil)
    }

    /// The pass gate serializes conversions. A hand import or removal can
    /// already be in flight when that gate is taken, including across awaits.
    final class Gate {
        private struct State {
            var converting: ModuleType?
            var edits: [ModuleType: Int] = [:]
        }
        private let state = OSAllocatedUnfairLock(initialState: State())

        func beginEdit(_ kind: ModuleType) throws {
            try state.withLock {
                guard $0.converting != kind else { throw SyncError.alreadyRunning }
                $0.edits[kind, default: 0] += 1
            }
        }

        func endEdit(_ kind: ModuleType) {
            state.withLock { $0.edits[kind, default: 0] -= 1 }
        }

        func begin(_ kind: ModuleType) throws {
            try state.withLock {
                guard $0.converting == nil, $0.edits[kind, default: 0] == 0 else { throw SyncError.alreadyRunning }
                $0.converting = kind
            }
        }

        func end() { state.withLock { $0.converting = nil } }
    }

    enum Step: Equatable {
        case preflight, installed(String), staged(String), pruned, checked, beforeFlip, beforeCommit, committed, notified
        case placingMedia([String]), refetching(String), refetched(String), rebased(String)
    }

    enum Failure: Error {
        case blocked, changed, identity, incomplete, counts, expired, unsupported
    }

    struct Server {
        let storage: any LampSyncRemoteStore
        let manifest: LampSyncLibraryManifest
    }

    private struct Outage: Codable {
        let endpoint: String
        let first: Date
        var count: Int
    }

    private enum Method: String, Codable { case fetched, rebuilt, rebuiltWhileHeld }

    private struct Entry: Codable {
        let id: String
        let path: String
        let endpoint: String?
        let recorded: Bool
        let revision: String?
        let method: Method
        let fingerprint: String
        var digest: String
        // Only while staging, and only for the same usermodules.db file.
        var stagedIn: LampFileIdentity?
    }

    // Recovery must work even when the disposable staging note is lost.
    private struct Refetch: Codable, FetchableRecord, PersistableRecord {
        static let databaseTableName = "library_refetches"
        let kind: String
        let id: String
        let path: String
        let endpoint: String
        let revision: String
        let digest: String
        let replacement: String
    }

    private struct Note: Codable {
        var outage: Outage?
        var entries: [String: [Entry]] = [:]

        mutating func forget(_ entry: Entry, kind: ModuleType) {
            entries[kind.rawValue]?.removeAll { LampExactID.same($0.id, entry.id) }
        }

        mutating func replace(_ entry: Entry, kind: ModuleType) {
            forget(entry, kind: kind)
            entries[kind.rawValue, default: []].append(entry)
        }
    }

    let database: ModuleDatabase
    let phone: PhoneLibrary
    let support: URL
    var kinds = enabledKinds
    var isSyncOff: () -> Bool = { true }
    var fileDigest: (URL) throws -> String = { try LampSyncContentRevision.digest(forFileAt: $0) }
    var logMedia: (LibraryConversionPreflight.LogLine) -> Void = { $0.write() }
    var availableBytes: (URL) -> Int64? = LibraryConversionPreflight.capacity(at:)
    var logBlocker: (LibraryConversionPreflight.LogLine) -> Void = { $0.write() }
    var hook: (Step) throws -> Void = { _ in }
    var clock: () -> ContinuousClock.Instant = { .now }

    private var library: LampLibrary { phone.conversionLibrary }
    var noteURL: URL { support.appendingPathComponent(".lamp-conversion-staging.json") }

    private func load() throws -> Note {
        do {
            let data = try Data(contentsOf: noteURL, options: .mappedIfSafe)
            return try JSONDecoder().decode(Note.self, from: data)
        } catch CocoaError.fileReadNoSuchFile {
            return Note()
        } catch is DecodingError {
            // Claims and interrupted replacements both live in usermodules.db.
            Logger().error("Library conversion ignored an unreadable staging note")
            return Note()
        }
    }

    private func save(_ note: Note) throws {
        try FileManager.default.createDirectory(at: support, withIntermediateDirectories: true)
        try JSONEncoder().encode(note).write(to: noteURL, options: .atomic)
    }

    private func endpoint(_ source: String) -> String {
        LibrarySyncPass.digest(Data(source.utf8))
    }

    @concurrent func synced(source: String, storage: any LampSyncRemoteStore, manifest: LampSyncLibraryManifest) async {
        guard !kinds.isEmpty else { return }
        do {
            var note = try load()
            if note.outage != nil {
                note.outage = nil
                try save(note)
            }
        } catch {
            Logger().error("Library conversion deferred: \(PhoneLibrary.errorCase(error), privacy: .public)")
            return
        }
        await run(source: source, server: Server(storage: storage, manifest: manifest))
    }

    private func unreachable(_ error: Error) -> Bool {
        if case WebDAVError.networkError(let underlying) = error { return unreachable(underlying) }
        guard let error = error as? URLError else { return false }
        switch error.code {
        case .timedOut, .cannotFindHost, .cannotConnectToHost, .networkConnectionLost,
             .dnsLookupFailed, .notConnectedToInternet, .dataNotAllowed: return true
        default: return false
        }
    }

    @concurrent func failed(source: String, error: Error, now: Date = Date()) async {
        guard kinds.contains(where: { !database.isClaimed($0) }), !Task.isCancelled else { return }
        do {
            var note = try load()
            guard unreachable(error), try settled(source: source) else {
                if note.outage != nil {
                    note.outage = nil
                    try save(note)
                }
                return
            }
            let key = endpoint(source)
            var outage = note.outage ?? Outage(endpoint: key, first: now, count: 0)
            if outage.endpoint != key || now < outage.first {
                outage = Outage(endpoint: key, first: now, count: 0)
            }
            if outage.count < 3 { outage.count += 1 }
            note.outage = outage
            try save(note)
            guard outage.count >= 3, now.timeIntervalSince(outage.first) >= 86_400 else { return }
            await run(source: source, server: nil)
        } catch {
            Logger().error("Library conversion deferred: \(PhoneLibrary.errorCase(error), privacy: .public)")
        }
    }

    private func settled(source: String) throws -> Bool {
        guard !LibrarySyncPass.hasStoredWork(librarySource: source, database: database) else { return false }
        return try database.read { db in
            try LibraryConversionPreflight.blockers(in: db, source: source).isEmpty &&
                Bool.fetchOne(db, sql: """
                    SELECT EXISTS(SELECT 1 FROM sync_file_records WHERE source = ? AND pending_revision IS NOT NULL)
                    """, arguments: [source]) == false
        }
    }

    @concurrent func run(source: String?, server: Server?) async {
        guard !kinds.isEmpty else { return }
        let deadline = clock() + .seconds(20)
        guard await recoverRefetches() else { return }
        for kind in kinds {
            guard !Task.isCancelled, clock() < deadline else { return }
            do {
                try await convert(kind, source: source, server: server, deadline: deadline)
            } catch Failure.blocked {
                // Preflight logged the blocker.
            } catch ModuleRebuild.Failure.notRebuildable(let kind, let id, let column) {
                // The source changed after preflight. Leave the whole kind unclaimed.
                logBlocker(.init(publicText: "Library conversion \(kind.rawValue) blocked: notRebuildable \(column)",
                                 moduleID: id))
            } catch {
                Logger().error("Library conversion \(kind.rawValue, privacy: .public) deferred: \(PhoneLibrary.errorCase(error), privacy: .public)")
            }
        }
    }

    private func checkpoint(_ deadline: ContinuousClock.Instant) throws {
        try Task.checkCancellation()
        guard clock() < deadline else { throw Failure.expired }
    }

    // Folder stores list names without revisions. Match the bundle pass's
    // fallback order, then verify the revision of the actual download.
    private func listing(
        _ kind: ModuleType, server: Server?, deadline: ContinuousClock.Instant
    ) async throws -> [LampSyncRemoteEntry] {
        guard let server else { return [] }
        let folder = kind.libraryFolder + "/"
        let items = try await server.storage.list(directory: folder) ?? []
        var files: [LampSyncRemoteEntry] = []
        for item in items where !item.isDirectory {
            try checkpoint(deadline)
            let path = folder + item.name
            let member = server.manifest.entry(at: path)
            var revision = item.revision ?? (member?.isMember == true ? member?.revision : nil)
            if revision == nil { revision = try await server.storage.revision(path: path) }
            files.append(.init(path: path, name: item.name, isDirectory: false, revision: revision,
                               modifiedAt: item.modifiedAt, size: item.size))
        }
        return files
    }

    private func convert(
        _ kind: ModuleType, source: String?, server: Server?, deadline: ContinuousClock.Instant
    ) async throws {
        try database.conversionGate.begin(kind)
        defer { database.conversionGate.end() }
        try ModuleRebuild.clearTemporaryFiles()
        var note = try load()
        if database.isClaimed(kind) {
            if let source {
                try await refetch(kind, source: source, server: server, note: &note, deadline: deadline)
            }
            return
        }

        // Core returns the committed manifest, but its listing is private.
        // Refresh just this folder and require the GET to agree with it.
        let listing = try await self.listing(kind, server: server, deadline: deadline)
        let paths = Set(listing.map { LampExactID($0.path) })
        let evidence = server.map { LibraryConversionPreflight.Server(manifest: $0.manifest, listedPaths: paths) }
        let generation = database.generation
        let reports = try LibraryConversionPreflight.read(
            database, source: source, availableBytes: availableBytes(database.fileURL), server: evidence
        )
        guard let report = reports.first(where: { $0.kind == kind }) else { throw Failure.unsupported }
        if let blocker = report.blockers.first {
            logBlocker(.init(
                publicText: "Library conversion \(kind.rawValue) blocked: \(blocker.rawValue)",
                moduleID: report.modules.first { $0.blockers.contains(blocker) }?.id
            ))
            throw Failure.blocked
        }
        if let id = report.needsPass.first {
            logBlocker(.init(publicText: "Library conversion \(kind.rawValue) blocked: needsPass", moduleID: id))
            throw Failure.blocked
        }
        let installed = try await library.installedModuleFiles()
        let ids = Set(report.modules.map { LampExactID($0.id) })
        guard ids.count == report.count else { throw Failure.changed }
        guard !installed.contains(where: { $0.module.kind != kind && ids.contains(LampExactID($0.module.id)) })
        else { throw Failure.identity }

        // A reset or set-aside can leave the only copy in the library,
        // even if the staging note survived it too.
        let store = try LampFileIdentity(regularFileAt: database.fileURL)
        var extraIdentities: [LampExactID: LampFileIdentity] = [:]
        let extras = installed.filter { $0.module.kind == kind && !ids.contains(LampExactID($0.module.id)) }
        for extra in extras {
            try checkpoint(deadline)
            let id = extra.module.id
            extraIdentities[LampExactID(id)] = try LampFileIdentity(regularFileAt: extra.fileURL)
            guard kind != .plan,
                  let cached = note.entries[kind.rawValue]?.first(where: { LampExactID.same($0.id, id) }),
                  let origin = cached.stagedIn, origin.place == store.place,
                  try fileDigest(extra.fileURL) == cached.digest else {
                logBlocker(.init(publicText: "Library conversion \(kind.rawValue) blocked: libraryOnly", moduleID: id))
                throw Failure.blocked
            }
        }

        let records = try source.map { try database.libraryRecords(source: $0) }
        let planned = try report.modules.map { module -> Entry in
            try checkpoint(deadline)
            let path = try LampSyncFolderLayout.modulePath(kind: .init(kind), moduleID: module.id)
            try requireExactListing(path, listing: listing, server: server)
            let record = source.flatMap { records?.record(path, in: $0) }
            guard source == nil || server != nil || record != nil else { throw Failure.changed }
            let revision = record?.installedRevision
            let method: Method
            if let remote = listing.first(where: { LampExactID.same($0.path, path) }) {
                guard let revision, LampSyncConditionalWrite.namesSameRevision(remote.revision, revision)
                else { throw Failure.changed }
                method = .fetched
            } else {
                let held = server == nil || server?.manifest.entry(at: path)?.isMember == true
                method = held && revision != nil ? .rebuiltWhileHeld : .rebuilt
            }
            let fingerprint = try database.read { try self.fingerprint(kind, id: module.id, in: $0) }
            return Entry(id: module.id, path: path, endpoint: source.map(endpoint), recorded: record != nil,
                         revision: revision, method: method, fingerprint: fingerprint, digest: "")
        }
        try hook(.preflight)
        var staged: [Entry] = []
        var identities: [LampExactID: LampFileIdentity] = [:]
        func checkedDigest(_ file: LampInstalledModuleFile) throws -> String {
            let identity = try LampFileIdentity(regularFileAt: file.fileURL)
            let digest = try fileDigest(file.fileURL)
            identities[LampExactID(file.module.id)] = identity
            return digest
        }
        for var entry in planned {
            try checkpoint(deadline)
            if let cached = note.entries[kind.rawValue]?.first(where: {
                LampExactID.same($0.path, entry.path) && LampExactID.same($0.id, entry.id) &&
                $0.endpoint == entry.endpoint && $0.recorded == entry.recorded &&
                LampExactID.same($0.revision, entry.revision) &&
                $0.method == entry.method && $0.fingerprint == entry.fingerprint
            }), let file = file(entry.id, kind, in: installed),
               try checkedDigest(file) == cached.digest {
                entry.digest = cached.digest
                entry.stagedIn = store
                staged.append(entry)
                if cached.stagedIn != store {
                    note.replace(entry, kind: kind)
                    try save(note)
                }
                continue
            }
            if let server, entry.method == .fetched {
                try await fetch(entry, kind: kind, server: server)
            } else {
                try await ModuleRebuild.withDatabase(kind: kind, moduleID: entry.id, from: database.fileURL) {
                    _ = try await library.installReporting(compiledDatabaseAt: $0)
                }
            }
            try hook(.installed(entry.id))
            guard let file = file(entry.id, kind, in: try await library.installedModuleFiles())
            else { throw Failure.incomplete }
            entry.stagedIn = store
            entry.digest = try checkedDigest(file)
            staged.append(entry)
            note.replace(entry, kind: kind)
            try save(note)
            try hook(.staged(entry.id))
        }

        try checkpoint(deadline)
        // Core's remove(moduleID:) writes a plan deselection that syncs.
        // Plan staging must have a separate way to prune before it is enabled.
        for extra in extras {
            guard database.generation == generation,
                  try LampFileIdentity(regularFileAt: extra.fileURL) == extraIdentities[LampExactID(extra.module.id)]
            else { throw Failure.changed }
            try await library.remove(moduleID: extra.module.id)
        }
        // A failed flip leaves these files staged, even if the person
        // removes the last module from the old store before the next pass.
        note.entries[kind.rawValue] = staged
        try save(note)
        try hook(.pruned)
        try await phone.load()
        let files = try phone.installedModules().filter { $0.module.kind == kind }
        guard files.count == staged.count else { throw Failure.incomplete }
        for entry in staged {
            try checkpoint(deadline)
            guard let installed = file(entry.id, kind, in: files),
                  try LampFileIdentity(regularFileAt: installed.fileURL) == identities[LampExactID(entry.id)]
            else { throw Failure.incomplete }
            try checkCounts(kind, id: entry.id)
        }
        try hook(.checked)
        try checkpoint(deadline)
        try hook(.beforeFlip)
        try flip(kind, staged, source: source, generation: generation)
        try hook(.committed)
        await notify(kind)
        for index in staged.indices { staged[index].stagedIn = nil }
        note.entries[kind.rawValue] = staged
        try save(note)
        try hook(.notified)
    }

    private func file(_ id: String, _ kind: ModuleType, in files: [LampInstalledModuleFile]) -> LampInstalledModuleFile? {
        files.first { $0.module.kind == kind && LampExactID.same($0.module.id, id) }
    }

    private func requireExactListing(_ path: String, listing: [LampSyncRemoteEntry], server: Server?) throws {
        // Core groups by Swift String. A different spelling in that group
        // must not look like an absent file, even beside an exact match.
        guard !listing.contains(where: { $0.path == path && !LampExactID.same($0.path, path) }),
              server?.manifest.entry(at: path).map({ LampExactID.same($0.path, path) }) != false
        else { throw Failure.changed }
    }

    private func notify(_ kind: ModuleType) async {
        guard database.isAppDatabase else { return }
        await MainActor.run {
            NotificationCenter.default.post(name: .libraryModulesDidChange, object: nil,
                userInfo: [LibraryModulesChange.typesKey: Set([kind])])
        }
    }

    private func fetch(
        _ entry: Entry, kind: ModuleType, server: Server, beforeInstall: (URL) throws -> Void = { _ in }
    ) async throws {
        try await LampSyncScratchFile.with { scratch in
            let folder = scratch.deletingLastPathComponent()
            let archive = scratch.appendingPathExtension("lamp")
            guard let body = try await server.storage.read(path: entry.path, into: archive),
                  let revision = entry.revision, LampSyncConditionalWrite.namesSameRevision(body.revision, revision)
            else { throw Failure.changed }
            try Task.checkCancellation()
            // Canonical read-only .lamp files cannot use a filename fallback.
            // Inspect on disk so media preparation can use the same unpack.
            try LampZlib.decompress(fileAt: archive, to: scratch, maximumBytes: LampZlib.largestModule)
            let content = try LampPortableModuleInspector.inspect(databaseAt: scratch)
            guard content.kind == kind, LampExactID.same(content.id, entry.id),
                  LampSyncModuleFiles.matchesContentIdentity(listedID: entry.id, contentID: content.id, isNotes: false)
            else { throw Failure.identity }
            try LampPortableModuleInspector.validateOwnership(
                databaseURL: scratch, expectedID: entry.id, kind: kind, verifyIntegrity: false
            )
            let prepared = try LampModuleMedia.prepare(
                databaseAt: scratch, moduleID: entry.id, kind: kind,
                stagingFolder: folder.appendingPathComponent("media"),
                beforeStaging: { try ModuleSyncManager.requireFreeSpace($0, at: folder) }
            )
            guard let stripped = prepared.strippedDatabaseURL else {
                try FileManager.default.removeItem(at: scratch)
                try beforeInstall(archive)
                _ = try await library.installReporting(from: archive)
                return
            }
            var placed: [LampModuleMedia.Placed] = []
            do {
                let paths = server.manifest.paths.sorted()
                try hook(.placingMedia(paths))
                let report = try ModuleSyncManager.forPass(in: database).placeCarriedMedia(
                    prepared, of: entry.id, type: kind, libraryPaths: paths,
                    stagingFolder: folder.appendingPathComponent("placing"), placed: &placed
                )
                for file in report.files {
                    if case .leftAlone(let reason) = file.outcome {
                        logMedia(.init(publicText: "Library conversion picture refused: \(reason)",
                                       moduleID: entry.id, path: file.path))
                    }
                }
                if report.skippedForKind > 0 {
                    logMedia(.init(publicText: "Library conversion pictures skipped: \(report.skippedForKind)",
                                   moduleID: entry.id))
                }
                if entry.method == .rebuiltWhileHeld {
                    // The marker must describe the stripped bytes core will keep.
                    let packed = folder.appendingPathComponent("stripped.lamp")
                    try LampPublishedSQLite.pack(fileAt: stripped, to: packed)
                    try beforeInstall(packed)
                    _ = try await library.installReporting(from: packed)
                } else {
                    _ = try await library.installReporting(compiledDatabaseAt: stripped)
                }
            } catch {
                placed.forEach { $0.removeIfStillHere() }
                throw error
            }
        }
    }

    // The old store can be reimported between passes without changing either
    // the registry ID or the number of questions. Bind cached work to its rows.
    private func fingerprint(_ kind: ModuleType, id: String, in db: Database) throws -> String {
        guard kind == .quiz, let header = try QuizModule.fetchOne(db, key: id) else { throw Failure.changed }
        let encoder = JSONEncoder()
        encoder.outputFormatting = .sortedKeys
        var hash = SHA256()
        hash.update(data: try encoder.encode(header))
        let rows = try QuizQuestion.filter(Column("quiz_module_id") == id).order(Column("id")).fetchCursor(db)
        while let row = try rows.next() { hash.update(data: try encoder.encode(row)) }
        return Data(hash.finalize()).base64EncodedString()
    }

    private func checkCounts(_ kind: ModuleType, id: String) throws {
        guard kind == .quiz else { throw Failure.unsupported }
        let counts = try database.read { db in
            (headers: try QuizModule.filter(Column("id") == id).fetchCount(db),
             questions: try QuizQuestion.filter(Column("quiz_module_id") == id).fetchCount(db))
        }
        try phone.read(moduleID: id, kind: kind) { db in
            guard try QuizModule.fetchCount(db) == counts.headers, try QuizModule.fetchOne(db, key: id) != nil,
                  try QuizQuestion.fetchCount(db) == counts.questions else { throw Failure.counts }
        }
    }

    // Check all sources and all rows, including rows hidden by the newest
    // canonical spelling in libraryRecords. UPDATE uses SQLite's binary path.
    private func requireExactRecords(_ expectedPaths: [String], in db: Database) throws {
        var paths: [String: LampExactID] = [:]
        for path in expectedPaths {
            guard paths.updateValue(LampExactID(path), forKey: path) == nil else { throw Failure.changed }
        }
        let rows = try String.fetchCursor(db, sql: "SELECT DISTINCT path FROM sync_file_records")
        while let path = try rows.next() {
            if let expected = paths[path], expected != LampExactID(path) { throw Failure.changed }
        }
    }

    private func rebase(_ path: String, digest: String, in db: Database) throws {
        try db.execute(sql: "UPDATE sync_file_records SET uploaded_digest = ? WHERE path = ?",
                       arguments: [digest, path])
    }

    private func flip(_ kind: ModuleType, _ staged: [Entry], source: String?, generation: UUID) throws {
        try database.writeWithoutTransaction { db in
            try db.inTransaction(.immediate) {
                guard kind == .quiz, database.generation == generation,
                      try LibraryConversionPreflight.blockers(in: db, source: source).isEmpty,
                      try String.fetchAll(db, sql: "SELECT id FROM quiz_modules ORDER BY id").map(LampExactID.init)
                        == staged.map({ LampExactID($0.id) }),
                      try Int.fetchOne(db, sql: """
                        SELECT COUNT(*) FROM quiz_modules q WHERE q.id IN
                        (SELECT id FROM modules UNION ALL SELECT id FROM translations UNION ALL SELECT id FROM plans)
                        """) == 0 else { throw Failure.changed }
                try requireExactRecords(staged.map(\.path), in: db)
                if let source {
                    let records = try ModuleDatabase.libraryRecords(source: source, in: db)
                    guard !LibrarySyncPass.hasUnsentDocuments(source: source, database: database, records: records),
                          !LibrarySyncPass.hasUnsentReviews(source: source, database: database, records: records)
                    else { throw Failure.changed }
                    for entry in staged {
                        let record = records.record(entry.path, in: source)
                        guard (record != nil) == entry.recorded, record?.pendingRevision == nil,
                              LampExactID.same(record?.installedRevision, entry.revision)
                        else { throw Failure.changed }
                    }
                }
                for entry in staged {
                    guard try fingerprint(kind, id: entry.id, in: db) == entry.fingerprint else { throw Failure.changed }
                    try rebase(entry.path, digest: entry.digest, in: db)
                }
                try database.recordClaim(kind, in: db)
                try hook(.beforeCommit)
                // Settings live in the personal database. Check as late as
                // possible so a change during the fingerprint reads rolls back
                // the provisional claim and every digest with it.
                guard source != nil || isSyncOff() else { throw Failure.changed }
                try Task.checkCancellation()
                return .commit
            }
        }
    }

    /// An interrupted replacement belongs to the original endpoint, even
    /// after a switch. Only conversion waits if recovery cannot run.
    @concurrent func recoverRefetches() async -> Bool {
        do {
            for kind in kinds where database.isClaimed(kind) {
                let marked = try database.read { db in
                    try Refetch.filter(Column("kind") == kind.rawValue).fetchAll(db)
                }
                guard !marked.isEmpty else { continue }
                try database.conversionGate.begin(kind)
                defer { database.conversionGate.end() }
                try await phone.load()
                let files = try phone.installedModules()
                for marker in marked {
                    try Task.checkCancellation()
                    let path = try LampSyncFolderLayout.modulePath(kind: .init(kind), moduleID: marker.id)
                    guard LampExactID.same(path, marker.path) else { throw Failure.changed }
                    let digest = try file(marker.id, kind, in: files).map { try fileDigest($0.fileURL) }
                    if digest == marker.replacement {
                        guard try finishRefetch(marker, kind: kind) else { continue }
                        await notify(kind)
                    } else if digest == marker.digest {
                        // Killed before replacement. The note still permits a retry.
                        try database.write { db in _ = try marker.delete(db) }
                    } else {
                        // Neither version proves what happened. Keep the marker
                        // so another fetch cannot overwrite an intervening edit.
                        logBlocker(.init(publicText: "Library refetch \(kind.rawValue) blocked: changed",
                                         moduleID: marker.id))
                    }
                }
            }
            return true
        } catch {
            Logger().error("Library refetch recovery deferred: \(PhoneLibrary.errorCase(error), privacy: .public)")
            return false
        }
    }

    private func finishRefetch(_ marker: Refetch, kind: ModuleType) throws -> Bool {
        let rebased = try database.write { db in
            guard database.isClaimed(kind) else { throw Failure.changed }
            try requireExactRecords([marker.path], in: db)
            let records = try SyncFileRecord.filter(Column("path") == marker.path).fetchAll(db)
            guard let current = records.first(where: { endpoint($0.source) == marker.endpoint }),
                  LampExactID.same(current.lastRevision, marker.revision),
                  current.pendingRevision == nil, current.uploadedDigest == marker.digest else { return false }
            try rebase(marker.path, digest: marker.replacement, in: db)
            guard try marker.delete(db) else { throw Failure.changed }
            return true
        }
        if !rebased {
            logBlocker(.init(publicText: "Library refetch \(kind.rawValue) blocked: changedRecord",
                             moduleID: marker.id))
        }
        return rebased
    }

    /// An offline rebuild satisfied the claim, but the server's original
    /// bytes still win at the same revision. A newer revision belongs to sync.
    private func refetch(
        _ kind: ModuleType, source: String, server: Server?,
        note: inout Note, deadline: ContinuousClock.Instant
    ) async throws {
        let active = endpoint(source)
        let entries = note.entries[kind.rawValue] ?? []
        let kept = entries.filter { $0.method != .rebuiltWhileHeld || $0.endpoint == active }
        if kept.count != entries.count {
            note.entries[kind.rawValue] = kept
            try save(note)
        }
        guard let server, kept.contains(where: { $0.method == .rebuiltWhileHeld }) else { return }
        let blocked = try database.read { db in
            try Set(String.fetchAll(db, sql: "SELECT path FROM library_refetches WHERE kind = ?",
                                    arguments: [kind.rawValue]).map(LampExactID.init))
        }
        let pending = kept.filter { $0.method == .rebuiltWhileHeld && !blocked.contains(LampExactID($0.path)) }
        guard !pending.isEmpty else { return }
        let listing = try await self.listing(kind, server: server, deadline: deadline)
        let records = try database.libraryRecords(source: source)
        let installed = try await library.installedModuleFiles()
        try database.read { try requireExactRecords(pending.map(\.path), in: $0) }
        for entry in pending {
            try checkpoint(deadline)
            let path = try LampSyncFolderLayout.modulePath(kind: .init(kind), moduleID: entry.id)
            try requireExactListing(path, listing: listing, server: server)
            let remote = listing.first { LampExactID.same($0.path, path) }
            guard LampExactID.same(path, entry.path), let revision = entry.revision,
                  let record = records.record(path, in: source),
                  LampExactID.same(record.installedRevision, revision),
                  record.uploadedDigest == entry.digest,
                  file(entry.id, kind, in: installed) != nil,
                  remote != nil || server.manifest.entry(at: path)?.isMember == true else {
                note.forget(entry, kind: kind)
                try save(note)
                continue
            }
            guard record.pendingRevision == nil, let remote,
                  LampSyncConditionalWrite.namesSameRevision(remote.revision, revision) else { continue }
            var marked: Refetch?
            try await fetch(entry, kind: kind, server: server) { archive in
                let marker = Refetch(kind: kind.rawValue, id: entry.id, path: path, endpoint: active,
                                     revision: revision, digest: entry.digest, replacement: try fileDigest(archive))
                try database.write { db in
                    guard database.isClaimed(kind) else { throw Failure.changed }
                    try marker.insert(db)
                }
                marked = marker
                try hook(.refetching(entry.id))
            }
            try hook(.refetched(entry.id))
            try await phone.load()
            guard let marked, let replacement = file(entry.id, kind, in: try phone.installedModules()),
                  try fileDigest(replacement.fileURL) == marked.replacement else { throw Failure.incomplete }
            guard try finishRefetch(marked, kind: kind) else { continue }
            try hook(.rebased(entry.id))
            note.forget(entry, kind: kind)
            try save(note)
            await notify(kind)
        }
    }
}

import Foundation
import GRDB
import LampCore
import LampModuleKit
import os

/// Only a file still matching our staging note can be pruned. Only usermodules.db
/// decides which store owns a kind, including on the first launch after a kill.
///
/// A module with a record at the active source waits for that server's file
/// at the recorded revision. A rebuilt copy stays until its file changes on a
/// server. This applies to other sources' rows and to sync off, even if sync
/// resumes with the same server. We rejected marker-based refetch because an
/// interrupted replacement could upload the stripped copy back to the server.
struct LibraryConversion {
    // XCTest launches the app against its shared stores. Only fixtures should convert there.
    static func productionKinds(in environment: [String: String]) -> [ModuleType] {
        environment["XCTestConfigurationFilePath"] == nil ? [.quiz, .plan, .dictionary, .book, .commentary] : []
    }

    static let enabledKinds = productionKinds(in: ProcessInfo.processInfo.environment)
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
        await run(nil)
    }

    /// The pass gate serializes conversions. A hand import or removal can
    /// already be in flight when that gate is taken, including across awaits.
    final class Gate: Sendable {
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
        case placingMedia([String])
    }

    enum Failure: Error {
        case blocked, changed, identity, incomplete, counts, expired, unsupported
    }

    struct Server {
        let source: String
        let storage: any LampSyncRemoteStore
        let manifest: LampSyncLibraryManifest
    }

    private enum Method: String, Codable { case fetched, rebuilt }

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

    private struct Note: Codable {
        var entries: [String: [Entry]] = [:]

        mutating func replace(_ entry: Entry, kind: ModuleType) {
            entries[kind.rawValue]?.removeAll { LampExactID.same($0.id, entry.id) }
            entries[kind.rawValue, default: []].append(entry)
        }
    }

    let database: ModuleDatabase
    let phone: PhoneLibrary
    let support: URL
    var kinds = enabledKinds
    var isSyncOff: () -> Bool = { true }
    var readNote: (URL) throws -> Data = { try Data(contentsOf: $0, options: .mappedIfSafe) }
    var fileDigest: (URL) throws -> String = { try LampSyncContentRevision.digest(forFileAt: $0) }
    var logMedia: (LibraryConversionPreflight.LogLine) -> Void = { $0.write() }
    var availableBytes: (URL) -> Int64? = LibraryConversionPreflight.capacity(at:)
    var logBlocker: (LibraryConversionPreflight.LogLine) -> Void = { $0.write() }
    var hook: (Step) throws -> Void = { _ in }
    var clock: @Sendable () -> ContinuousClock.Instant = { .now }
    var sleepUntil: @Sendable (ContinuousClock.Instant) async throws -> Void = { try await Task.sleep(until: $0) }

    private var library: LampLibrary { phone.conversionLibrary }
    var noteURL: URL { support.appendingPathComponent(".lamp-conversion-staging.json") }

    private func load() throws -> Note {
        do {
            let data = try readNote(noteURL)
            return try JSONDecoder().decode(Note.self, from: data)
        } catch CocoaError.fileReadNoSuchFile {
            return Note()
        } catch is DecodingError {
            // Claims live in usermodules.db.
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
        await run(Server(source: source, storage: storage, manifest: manifest))
    }

    @concurrent func run(_ server: Server?) async {
        guard !kinds.isEmpty else { return }
        let deadline = makeDeadline()
        for kind in kinds where !database.isClaimed(kind) {
            guard !Task.isCancelled, clock() < deadline.instant else { return }
            do {
                try await convert(kind, server: server, deadline: deadline)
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

    func makeDeadline() -> Deadline {
        Deadline(instant: clock() + .seconds(20), clock: clock, sleepUntil: sleepUntil)
    }

    struct Deadline: Sendable {
        let instant: ContinuousClock.Instant
        let clock: @Sendable () -> ContinuousClock.Instant
        let sleepUntil: @Sendable (ContinuousClock.Instant) async throws -> Void

        func check() throws {
            try Task.checkCancellation()
            guard clock() < instant else { throw Failure.expired }
        }

        /// The group joins both children before the scratch folder or the gate
        /// can be released. A store that ignores cancellation therefore holds
        /// the gate until it returns, even after the deadline.
        func remote<Value: Sendable>(_ call: @escaping () async throws -> Value) async throws -> Value {
            let value = try await withThrowingTaskGroup(of: Value.self) { group in
                group.addTask {
                    try check()
                    return try await call()
                }
                group.addTask {
                    try await sleepUntil(instant)
                    throw Failure.expired
                }
                defer { group.cancelAll() }
                return try await group.next()!
            }
            // A late response can beat the timer back to the group.
            try check()
            return value
        }
    }

    private func listing(
        _ report: LibraryConversionPreflight.Report, server: Server, deadline: Deadline
    ) async throws -> [LampExactID: LampSyncRemoteEntry] {
        // Core groups by Swift String. Reject any other spelling in a
        // requested group, even if the exact file is also listed.
        var expected: [String: LampExactID] = [:]
        for module in report.modules {
            guard let path = module.path,
                  expected.updateValue(LampExactID(path), forKey: path) == nil,
                  server.manifest.entry(at: path).map({ LampExactID.same($0.path, path) }) != false
            else { throw Failure.changed }
        }
        guard !expected.isEmpty else { return [:] }
        let folder = report.kind.libraryFolder + "/"
        let items = try await deadline.remote { try await server.storage.list(directory: folder) } ?? []
        var files: [LampExactID: LampSyncRemoteEntry] = [:]
        for item in items where !item.isDirectory {
            try deadline.check()
            let path = folder + item.name
            guard LampSyncFolderLayout.kind(of: path) == .module(.init(report.kind)),
                  let key = expected[path] else { continue }
            guard key == LampExactID(path) else { throw Failure.changed }
            files[key] = item
        }
        return files
    }

    private func requireClear(_ report: LibraryConversionPreflight.Report) throws {
        if let blocker = report.blockers.first {
            let module = report.modules.first { $0.blockers.contains(blocker) }
            let reason = blocker == .notRebuildable ? module?.missingColumn.map { " \($0)" } ?? "" : ""
            logBlocker(.init(
                publicText: "Library conversion \(report.kind.rawValue) blocked: \(blocker.rawValue)\(reason)",
                moduleID: module?.id
            ))
            throw Failure.blocked
        }
    }

    private func convert(
        _ kind: ModuleType, server: Server?, deadline: Deadline
    ) async throws {
        try database.conversionGate.begin(kind)
        defer { database.conversionGate.end() }
        try ModuleRebuild.clearTemporaryFiles()
        let source = server?.source
        let generation = database.generation
        guard var report = try LibraryConversionPreflight.read(
            database, kind: kind, source: source, availableBytes: availableBytes(database.fileURL)
        ).first else { throw Failure.unsupported }
        try requireClear(report)
        var note = try load()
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
            try deadline.check()
            let id = extra.module.id
            extraIdentities[LampExactID(id)] = try LampFileIdentity(regularFileAt: extra.fileURL)
            guard let cached = note.entries[kind.rawValue]?.first(where: { LampExactID.same($0.id, id) }),
                  let origin = cached.stagedIn, origin.place == store.place,
                  try fileDigest(extra.fileURL) == cached.digest else {
                logBlocker(.init(publicText: "Library conversion \(kind.rawValue) blocked: libraryOnly", moduleID: id))
                throw Failure.blocked
            }
        }

        // Only a locally eligible kind needs a fresh listing. Check all
        // paths before asking a folder store for any missing revisions.
        var listing: [LampExactID: LampSyncRemoteEntry] = [:]
        if let server {
            listing = try await self.listing(report, server: server, deadline: deadline)
            report.checkServer(.init(manifest: server.manifest, listedPaths: Set(listing.keys)))
            try requireClear(report)
        }
        // A record may have appeared while the folder was being listed.
        let records = try source.map { try database.libraryRecords(source: $0) }
        var planned: [Entry] = []
        for module in report.modules {
            try deadline.check()
            guard let path = module.path else { throw Failure.changed }
            let record = source.flatMap { records?.record(path, in: $0) }
            let revision = record?.installedRevision
            let method: Method
            if let server, let remote = listing[LampExactID(path)] {
                // Match the bundle pass's fallback order. The download
                // still has to agree with the recorded revision.
                let member = server.manifest.entry(at: path)
                var listed = remote.revision ?? (member?.isMember == true ? member?.revision : nil)
                if listed == nil {
                    listed = try await deadline.remote { try await server.storage.revision(path: path) }
                }
                guard let revision, LampSyncConditionalWrite.namesSameRevision(listed, revision) else {
                    logBlocker(.init(publicText: "Library conversion \(kind.rawValue) blocked: waitingForRevision",
                                     moduleID: module.id))
                    throw Failure.blocked
                }
                method = .fetched
            } else {
                guard record == nil else {
                    logBlocker(.init(publicText: "Library conversion \(kind.rawValue) blocked: recordNotListed",
                                     moduleID: module.id))
                    throw Failure.blocked
                }
                method = .rebuilt
            }
            let fingerprint = try database.read { try ConversionInventory.fingerprint(kind, id: module.id, in: $0) }
            planned.append(Entry(id: module.id, path: path, endpoint: source.map(endpoint), recorded: record != nil,
                                 revision: revision, method: method, fingerprint: fingerprint, digest: ""))
        }
        try hook(.preflight)
        var staged: [Entry] = []
        var identities: [LampExactID: LampFileIdentity] = [:]
        func checkedDigest(_ file: LampInstalledModuleFile) throws -> String {
            // Neither a fetch nor a rebuild is a local save. This includes
            // reused staging after interruption. Date it before pinning its
            // identity and before the claim can expose it to a pass.
            let epoch = Date(timeIntervalSince1970: 0)
            if LampFileModification.date(of: file.fileURL) != epoch {
                try FileManager.default.setAttributes([.modificationDate: epoch], ofItemAtPath: file.fileURL.path)
            }
            let identity = try LampFileIdentity(regularFileAt: file.fileURL)
            let digest = try fileDigest(file.fileURL)
            identities[LampExactID(file.module.id)] = identity
            return digest
        }
        for var entry in planned {
            try deadline.check()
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
                try await fetch(entry, kind: kind, server: server, deadline: deadline)
            } else {
                try await ModuleRebuild.withDatabase(
                    kind: kind, moduleID: entry.id, from: database.fileURL, checkDeadline: { try deadline.check() }
                ) {
                    try deadline.check()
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

        try deadline.check()
        // Core records plan removals in the library's UserData.sqlite.
        // The phone reads and syncs selection and progress from UserData/user.db.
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
            try deadline.check()
            guard let installed = file(entry.id, kind, in: files),
                  try LampFileIdentity(regularFileAt: installed.fileURL) == identities[LampExactID(entry.id)]
            else { throw Failure.incomplete }
            try ConversionInventory.checkCounts(in: database, phone: phone, kind: kind, id: entry.id)
        }
        try hook(.checked)
        try deadline.check()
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

    private func notify(_ kind: ModuleType) async {
        guard database.isAppDatabase else { return }
        await MainActor.run {
            NotificationCenter.default.post(name: .libraryModulesDidChange, object: nil,
                userInfo: [LibraryModulesChange.typesKey: Set([kind])])
        }
    }

    private func fetch(_ entry: Entry, kind: ModuleType, server: Server, deadline: Deadline) async throws {
        try await LampSyncScratchFile.with { scratch in
            let folder = scratch.deletingLastPathComponent()
            let archive = scratch.appendingPathExtension("lamp")
            let body = try await deadline.remote { try await server.storage.read(path: entry.path, into: archive) }
            guard let body, let revision = entry.revision,
                  LampSyncConditionalWrite.namesSameRevision(body.revision, revision)
            else { throw Failure.changed }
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
            if kind == .book, try ConversionInventory.editableBook(at: scratch, id: entry.id) {
                logBlocker(.init(publicText: "Library conversion book blocked: editableBook", moduleID: entry.id))
                throw Failure.blocked
            }
            let prepared = try LampModuleMedia.prepare(
                databaseAt: scratch, moduleID: entry.id, kind: kind,
                stagingFolder: folder.appendingPathComponent("media"),
                beforeStaging: { try ModuleSyncManager.requireFreeSpace($0, at: folder) }
            )
            guard let stripped = prepared.strippedDatabaseURL else {
                try FileManager.default.removeItem(at: scratch)
                try deadline.check()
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
                try deadline.check()
                _ = try await library.installReporting(compiledDatabaseAt: stripped)
            } catch {
                placed.forEach { $0.removeIfStillHere() }
                throw error
            }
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
                guard database.generation == generation,
                      try LibraryConversionPreflight.blockers(in: db, source: source).isEmpty,
                      try ConversionInventory.matches(kind, staged.map { LampExactID($0.id) }, in: db) else { throw Failure.changed }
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
                    guard try ConversionInventory.fingerprint(kind, id: entry.id, in: db) == entry.fingerprint else { throw Failure.changed }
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
}

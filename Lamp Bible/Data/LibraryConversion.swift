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
///
/// Each run starts the first unstaged module it reaches in an eligible kind.
/// A started module is staged or named in a diagnostic. A fully staged kind
/// always gets to finish its claim, subject to cancellation.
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
        private struct Key: Hashable {
            let kind: ModuleType
            let endpoint: String?
        }

        private struct State {
            var converting: ModuleType?
            var retryAfter: [Key: ContinuousClock.Instant] = [:]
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

        func begin(_ kind: ModuleType, endpoint: String? = nil, at now: ContinuousClock.Instant = .now) throws {
            try state.withLock {
                $0.retryAfter = $0.retryAfter.filter { $0.value > now }
                if let retry = $0.retryAfter[Key(kind: kind, endpoint: endpoint)] {
                    let left = now.duration(to: retry).components
                    throw Failure.coolingDown(left.seconds + (left.attoseconds > 0 ? 1 : 0))
                }
                guard $0.converting == nil, $0.edits[kind, default: 0] == 0 else { throw SyncError.alreadyRunning }
                $0.converting = kind
            }
        }

        // Keep the kind locked until the caller has also cleaned up its scratch files.
        func coolDown(_ kind: ModuleType, endpoint: String?, at now: ContinuousClock.Instant) throws {
            try state.withLock {
                try Task.checkCancellation()
                $0.retryAfter[Key(kind: kind, endpoint: endpoint)] = now + .seconds(3600)
            }
        }

        func end() { state.withLock { $0.converting = nil } }
    }

    enum Step: Equatable {
        case preflight, installed(String), staged(String), pruned, checked, beforeFlip, beforeCommit, committed, notified
        case placingMedia([String]), beforeInstall(String)
    }

    enum Failure: Error {
        case blocked, changed, identity, incomplete, counts, expired, unsupported, laterStart, coolingDown(Int64)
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
    var logProgress: (LibraryConversionPreflight.LogLine) -> Void = { $0.write() }
    var logDeferred: (LibraryConversionPreflight.LogLine) -> Void = { $0.write(level: .error) }
    var fingerprint: (ModuleType, String, Database) throws -> String = ConversionInventory.fingerprint
    var onRebuildCheck: @Sendable () -> Void = {}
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

    // The first unstaged module gets a turn even if preparation alone took
    // the whole budget. Every kind shares the same allowance for later starts.
    private struct Budget {
        static let duration = Duration.seconds(20)
        private let until: ContinuousClock.Instant
        private var started = false

        init(now: ContinuousClock.Instant) { until = now + Self.duration }

        mutating func start(at now: ContinuousClock.Instant) throws {
            try Task.checkCancellation()
            if started && now >= until { throw Failure.laterStart }
            started = true
        }
    }

    private struct Progress {
        var moduleID: String?
        var staged = 0
        var total = 0
    }

    @concurrent func run(_ server: Server?) async {
        guard !kinds.isEmpty else { return }
        var budget = Budget(now: clock())
        for kind in kinds where !database.isClaimed(kind) {
            guard !Task.isCancelled else { return }
            var progress = Progress()
            do {
                try await convert(kind, server: server, budget: &budget, progress: &progress)
            } catch Failure.blocked {
                // Already logged.
            } catch Failure.coolingDown(let left) {
                logProgress(.init(publicText: "Library conversion \(kind.rawValue) resting: seconds=\(left)"))
            } catch Failure.laterStart where !Task.isCancelled {
                logProgress(.init(publicText: "Library conversion \(kind.rawValue) continues: staged=\(progress.staged) of \(progress.total)"))
            } catch ModuleRebuild.Failure.notRebuildable(let kind, let id, let column) {
                // The source changed after preflight. Leave the whole kind unclaimed.
                logBlocker(.init(publicText: "Library conversion \(kind.rawValue) blocked: notRebuildable \(column)",
                                 moduleID: id))
            } catch {
                let reason = PhoneLibrary.errorCase(Task.isCancelled ? CancellationError() : error)
                logDeferred(.init(publicText: "Library conversion \(kind.rawValue) deferred: \(reason)",
                                  moduleID: progress.moduleID))
            }
        }
    }

    func makeDeadline(from start: ContinuousClock.Instant, after duration: Duration) -> Deadline {
        Deadline(instant: start + duration, clock: clock, sleepUntil: sleepUntil)
    }

    struct Deadline: Sendable {
        let instant: ContinuousClock.Instant
        let clock: @Sendable () -> ContinuousClock.Instant
        let sleepUntil: @Sendable (ContinuousClock.Instant) async throws -> Void

        private func check() throws {
            try Task.checkCancellation()
            guard clock() < instant else { throw Failure.expired }
        }

        /// The group joins both children before the scratch folder or the gate
        /// can be released. A store that ignores cancellation therefore holds
        /// the gate until it returns, even after the deadline.
        func remote<Value: Sendable>(_ call: @escaping @Sendable () async throws -> Value) async throws -> Value {
            let value = try await withThrowingTaskGroup(of: Value.self) { group in
                group.addTask {
                    try check()
                    return try await call()
                }
                group.addTask {
                    try await sleepUntil(instant)
                    try Task.checkCancellation()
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
        _ report: LibraryConversionPreflight.Report, server: Server, endpoint: String
    ) async throws -> [LampExactID: LampSyncRemoteEntry] {
        // Core groups by Swift String. Reject any other spelling in a
        // requested group, even if the exact file is also listed.
        var expected: [String: LampExactID] = [:]
        for module in report.modules {
            try Task.checkCancellation()
            guard let path = module.path,
                  expected.updateValue(LampExactID(path), forKey: path) == nil,
                  server.manifest.entry(at: path).map({ LampExactID.same($0.path, path) }) != false
            else { throw Failure.changed }
        }
        guard !expected.isEmpty else { return [:] }
        let folder = report.kind.libraryFolder + "/"
        let start = clock()
        let items: [LampSyncRemoteEntry]
        do {
            items = try await makeDeadline(from: start, after: .seconds(60)).remote { [storage = server.storage] in
                try await storage.list(directory: folder)
            } ?? []
        } catch {
            try checkCancellation(error)
            let now = clock()
            guard start.duration(to: now) >= .seconds(60) else { throw error }
            try database.conversionGate.coolDown(report.kind, endpoint: endpoint, at: now)
            let seconds = start.duration(to: now).components.seconds
            logBlocker(.init(publicText: "Library conversion \(report.kind.rawValue) blocked: listTimedOut seconds=\(seconds) retryAfter=3600"))
            throw Failure.blocked
        }
        var files: [LampExactID: LampSyncRemoteEntry] = [:]
        for item in items where !item.isDirectory {
            try Task.checkCancellation()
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
        _ kind: ModuleType, server: Server?, budget: inout Budget, progress: inout Progress
    ) async throws {
        let source = server?.source
        let key = source.map(endpoint)
        let preparing = clock()
        try database.conversionGate.begin(kind, endpoint: key, at: preparing)
        defer { database.conversionGate.end() }
        func prepared() {
            let seconds = preparing.duration(to: clock()).components.seconds
            logProgress(.init(publicText: "Library conversion \(kind.rawValue) prepared: modules=\(progress.total) staged=\(progress.staged) seconds=\(seconds)"))
        }
        var finishedPreparation = false
        defer { if !finishedPreparation { prepared() } }

        try ModuleRebuild.clearTemporaryFiles()
        let generation = database.generation
        guard var report = try LibraryConversionPreflight.read(
            database, kind: kind, source: source, availableBytes: availableBytes(database.fileURL)
        ).first else { throw Failure.unsupported }
        progress.total = report.count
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
            try Task.checkCancellation()
            let id = extra.module.id
            extraIdentities[LampExactID(id)] = try LampFileIdentity(regularFileAt: extra.fileURL)
            guard let cached = note.entries[kind.rawValue]?.first(where: { LampExactID.same($0.id, id) }),
                  let origin = cached.stagedIn, origin.place == store.place,
                  try fileDigest(extra.fileURL) == cached.digest else {
                logBlocker(.init(publicText: "Library conversion \(kind.rawValue) blocked: libraryOnly", moduleID: id))
                throw Failure.blocked
            }
        }

        // Only a locally eligible kind needs a fresh listing.
        var listing: [LampExactID: LampSyncRemoteEntry] = [:]
        if let server, let key {
            listing = try await self.listing(report, server: server, endpoint: key)
            report.checkServer(.init(manifest: server.manifest, listedPaths: Set(listing.keys)))
            try requireClear(report)
        }
        // A record may have appeared while the folder was being listed.
        let records = try source.map { try database.libraryRecords(source: $0) }
        var plans: [(id: String, path: String, revision: String?, method: Method)] = []
        for module in report.modules {
            try Task.checkCancellation()
            progress.moduleID = module.id
            guard let path = module.path else { throw Failure.changed }
            let record = source.flatMap { records?.record(path, in: $0) }
            let revision = record?.installedRevision
            let method: Method
            if let server, let remote = listing[LampExactID(path)] {
                // Folder listings can omit revisions. The read must still
                // name the recorded revision before we accept its bytes.
                let member = server.manifest.entry(at: path)
                let listed = remote.revision ?? (member?.isMember == true ? member?.revision : nil)
                guard let revision, listed == nil || LampSyncConditionalWrite.namesSameRevision(listed, revision) else {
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
            plans.append((module.id, path, revision, method))
        }

        // Rule out blockers for the whole kind before scanning any module.
        var staged: [Entry] = []
        for plan in plans {
            try Task.checkCancellation()
            progress.moduleID = plan.id
            let hash = try database.read { try fingerprint(kind, plan.id, $0) }
            staged.append(Entry(id: plan.id, path: plan.path, endpoint: key, recorded: plan.method == .fetched,
                                revision: plan.revision, method: plan.method, fingerprint: hash, digest: ""))
        }
        progress.moduleID = nil
        try hook(.preflight)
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
        // Count every verified file, including ones after a gap. Keep the
        // registry order for the final inventory check in the transaction.
        var pending: [Int] = []
        for index in staged.indices {
            try Task.checkCancellation()
            var entry = staged[index]
            progress.moduleID = entry.id
            if let cached = note.entries[kind.rawValue]?.first(where: {
                LampExactID.same($0.path, entry.path) && LampExactID.same($0.id, entry.id) &&
                $0.endpoint == entry.endpoint && $0.recorded == entry.recorded &&
                LampExactID.same($0.revision, entry.revision) &&
                $0.method == entry.method && $0.fingerprint == entry.fingerprint
            }), let file = file(entry.id, kind, in: installed),
               try checkedDigest(file) == cached.digest {
                entry.digest = cached.digest
                entry.stagedIn = store
                staged[index] = entry
                progress.staged += 1
                if cached.stagedIn != store {
                    note.replace(entry, kind: kind)
                    try save(note)
                }
            } else {
                pending.append(index)
            }
            progress.moduleID = nil
        }
        finishedPreparation = true
        prepared()

        for index in pending {
            var entry = staged[index]
            let start = clock()
            try budget.start(at: start)
            progress.moduleID = entry.id
            try await attempt(entry, kind: kind, server: server, start: start) {
                try hook(.installed(entry.id))
                try Task.checkCancellation()
                guard let file = file(entry.id, kind, in: try await library.installedModuleFiles())
                else { throw Failure.incomplete }
                entry.stagedIn = store
                entry.digest = try checkedDigest(file)
                note.replace(entry, kind: kind)
                try save(note)
                try hook(.staged(entry.id))
            }
            staged[index] = entry
            progress.staged += 1
            let elapsed = start.duration(to: clock())
            if elapsed >= Budget.duration {
                logProgress(.init(publicText: "Library conversion \(kind.rawValue) ran over: seconds=\(elapsed.components.seconds)",
                                  moduleID: entry.id))
            }
            progress.moduleID = nil
        }

        // Once everything is staged the claim must be able to finish this pass.
        try Task.checkCancellation()
        // Core records plan removals in the library's UserData.sqlite.
        // The phone reads and syncs selection and progress from UserData/user.db.
        for extra in extras {
            try Task.checkCancellation()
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
            progress.moduleID = entry.id
            try Task.checkCancellation()
            guard let installed = file(entry.id, kind, in: files),
                  try LampFileIdentity(regularFileAt: installed.fileURL) == identities[LampExactID(entry.id)]
            else { throw Failure.incomplete }
            try ConversionInventory.checkCounts(in: database, phone: phone, kind: kind, id: entry.id)
        }
        progress.moduleID = nil
        try hook(.checked)
        try hook(.beforeFlip)
        try Task.checkCancellation()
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

    private func checkCancellation(_ error: Error) throws {
        try Task.checkCancellation()
        if error is CancellationError || (error as? URLError)?.code == .cancelled {
            throw CancellationError()
        }
    }

    // Include installation, the digest and the durable staging note in one
    // attempt. A failure after accepting the download would repeat that
    // download on every pass, even when the failure itself is immediate.
    private func attempt(
        _ entry: Entry, kind: ModuleType, server: Server?, start: ContinuousClock.Instant,
        record: () async throws -> Void
    ) async throws {
        var accepted = false
        do {
            if let server, entry.method == .fetched {
                try await fetch(entry, kind: kind, server: server, accepted: &accepted)
            } else {
                try await ModuleRebuild.withDatabase(
                    kind: kind, moduleID: entry.id, from: database.fileURL, onCopyCheck: onRebuildCheck
                ) {
                    try hook(.beforeInstall(entry.id))
                    try Task.checkCancellation()
                    _ = try await library.installReporting(compiledDatabaseAt: $0)
                }
            }
            try await record()
        } catch {
            try checkCancellation(error)
            let now = clock()
            let elapsed = start.duration(to: now)
            guard accepted || elapsed >= .seconds(60) else { throw error }
            try database.conversionGate.coolDown(kind, endpoint: entry.endpoint, at: now)
            // Preserve a revision mismatch even if the read took a minute.
            guard !accepted, entry.method == .fetched else { throw error }
            if case Failure.blocked = error { throw error }
            logBlocker(.init(publicText: "Library conversion \(kind.rawValue) blocked: fetchTimedOut seconds=\(elapsed.components.seconds) retryAfter=3600",
                             moduleID: entry.id))
            throw Failure.blocked
        }
    }

    private func fetch(
        _ entry: Entry, kind: ModuleType, server: Server, accepted: inout Bool
    ) async throws {
        try await LampSyncScratchFile.with { scratch in
            let folder = scratch.deletingLastPathComponent()
            let archive = scratch.appendingPathExtension("lamp")
            let backstop = makeDeadline(from: clock(), after: .seconds(300))
            let body = try await backstop.remote { [storage = server.storage] in
                try await storage.read(path: entry.path, into: archive)
            }
            guard let body, let revision = entry.revision,
                  LampSyncConditionalWrite.namesSameRevision(body.revision, revision) else {
                logBlocker(.init(publicText: "Library conversion \(kind.rawValue) blocked: waitingForRevision",
                                 moduleID: entry.id))
                throw Failure.blocked
            }
            accepted = true
            // Canonical read-only .lamp files cannot use a filename fallback.
            // Inspect on disk so media preparation can use the same unpack.
            try LampZlib.decompress(fileAt: archive, to: scratch, maximumBytes: LampZlib.largestModule)
            try Task.checkCancellation()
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
            try Task.checkCancellation()
            let prepared = try LampModuleMedia.prepare(
                databaseAt: scratch, moduleID: entry.id, kind: kind,
                stagingFolder: folder.appendingPathComponent("media"),
                beforeStaging: { try ModuleSyncManager.requireFreeSpace($0, at: folder) }
            )
            guard let stripped = prepared.strippedDatabaseURL else {
                try FileManager.default.removeItem(at: scratch)
                try hook(.beforeInstall(entry.id))
                try Task.checkCancellation()
                _ = try await library.installReporting(from: archive)
                return
            }
            var placed: [LampModuleMedia.Placed] = []
            do {
                let paths = server.manifest.paths.sorted()
                try hook(.placingMedia(paths))
                try Task.checkCancellation()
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
                try hook(.beforeInstall(entry.id))
                try Task.checkCancellation()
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

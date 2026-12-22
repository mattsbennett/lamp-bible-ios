import Foundation
import GRDB
import LampCore
import LampModuleKit
import os

/// Only a file still matching our staging note can be pruned. Only usermodules.db
/// decides which store owns a kind, including on the first launch after a kill.
///
/// Final conversion can rebuild against a different revision, keeping the
/// agreement so core can decide the change. An undated rebuild is never
/// a new local choice.
///
/// Only staging a module can make a later start wait for the next run.
/// A started module is staged or named in a diagnostic. A fully staged kind
/// always gets to finish its claim, subject to cancellation.
struct LibraryConversion {
    // XCTest launches the app against its shared stores. Only fixtures should convert there.
    static func productionKinds(in environment: [String: String]) -> [ModuleType] {
        environment["XCTestConfigurationFilePath"] == nil
            ? [.quiz, .plan, .dictionary, .book, .commentary, .translation, .highlights, .notes, .devotional] : []
    }

    static let enabledKinds = productionKinds(in: ProcessInfo.processInfo.environment)
    // Live sync waits for all nine collections and the sync claim before
    // running core's pass. Only fixtures still use the old phone pass.
    static let finalEnabled = true
    static let live = LibraryConversion(
        database: .shared, phone: .shared,
        support: FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0],
        exceptionDefaults: .standard, isSyncOff: liveSyncOff { UserDatabase.shared.getSyncSettings() }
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
        LibraryRecordsMove.schedule()
        await ClaimedPassTally.atLaunch(live.database)
    }

    // Older editors copied the bundle into Documents for file access.
    // A folder created at that path after migration belongs to the user.
    private func removeOldEditorCache() {
        let files = FileManager.default
        let marker = support.appendingPathComponent(".removed-tiptap-cache")
        guard !files.fileExists(atPath: marker.path) else { return }
        let cache = database.documentsURL.appendingPathComponent("TipTapEditorCache")
        do {
            if files.fileExists(atPath: cache.path), try cache.resourceValues(forKeys: [.isDirectoryKey]).isDirectory == true {
                try files.removeItem(at: cache)
            }
            try files.createDirectory(at: support, withIntermediateDirectories: true)
            try Data().write(to: marker, options: .atomic)
        } catch {
            logDeferred(.init(publicText: "Editor cache cleanup deferred"))
        }
    }

    @MainActor func runAtLaunch(manager: ModuleSyncManager, checks: SyncCoordinator? = nil, schedule: () -> Void) async {
        do {
            try await LibrarySyncPass.withPassGate(manager, waiting: true, schedule: schedule) {
                var job = self
                guard finalMode, !database.isSyncClaimed, let checks = checks ?? (database.isAppDatabase ? .shared : nil) else {
                    _ = await job.convertAtLaunch()
                    return
                }
                job.exceptionDefaults = checks.checkDefaults
                if await Task.detached(operation: { isSyncOff() }).value {
                    await checks.attemptMove(job, source: nil) {
                        let pause = await job.convertAtLaunch()
                        let final = await job.finishMove(manager: manager, checks: checks, source: nil)
                        return .moving(final ?? pause)
                    }
                } else {
                    await Task.detached { removeOldEditorCache() }.value
                    try await job.moveIfUnreachable(checks)
                }
            }
        } catch {
            logDeferred(.init(publicText: "Launch conversion deferred: \(PhoneLibrary.errorCase(error))"))
        }
    }

    // Both launch and a later failure to reach the provider enter under the pass gate.
    @MainActor func moveIfUnreachable(_ checks: SyncCoordinator) async throws {
        guard finalMode, !database.isSyncClaimed, !Task.isCancelled,
              let source = checks.unreachableSource,
              !(await Task.detached { isSyncOff() }.value),
              LampExactID.same(source, checks.unreachableSource),
              LampExactID.same(source, checks.moveSource.withLock({ $0 })) else { return }
        var job = self
        job.exceptionDefaults = checks.checkDefaults
        try await checks.attemptMove(job, source: source) {
            .moving(try await job.runOfflinePersonal(source: source))
        }
    }

    @discardableResult
    @MainActor func finishMove(manager: ModuleSyncManager, checks: SyncCoordinator, source: String?) async -> Pause? {
        guard finalMode, !database.isSyncClaimed, database.claimedKinds.isSuperset(of: ModuleType.allCases) else { return nil }
        do { try await restorePublication() }
        catch { return .failure(error) }
        return await LibraryRecordsMove.run(manager: manager, source: source, checks: checks, finalMode: finalMode)
    }

    @MainActor private func convertAtLaunch() async -> Pause? {
        let off = await Task.detached {
            removeOldEditorCache()
            return isSyncOff()
        }.value
        guard off || (!finalMode && kinds.contains(where: PersonalConversionPreflight.kinds.contains)) else { return nil }
        do { guard try await recoverPersonalClaims(source: nil) else { return nil } }
        catch {
            logDeferred(.init(publicText: "Personal recovery deferred: \(PhoneLibrary.errorCase(error))"))
            return .failure(error)
        }
        if off {
            let pause = await run(nil)
            if database.isClaimed(.devotional) {
                do { try await database.adoptInstalledWriting() }
                catch {
                    logDeferred(.init(publicText: "Writing adoption deferred: \(PhoneLibrary.errorCase(error))"))
                }
            }
            if database.isClaimed(.notes) {
                do { try await database.adoptInstalledNotes() }
                catch {
                    logDeferred(.init(publicText: "Notes adoption deferred: \(PhoneLibrary.errorCase(error))"))
                }
            }
            return pause
        }
        return nil
    }

    /// The pass gate serializes conversions. A hand import or removal can
    /// already be in flight when that gate is taken, including across awaits.
    final class Gate: Sendable {
        private struct Key: Hashable {
            let kind: ModuleType
            let endpoint: String?
        }

        enum Attempt { case listing, revision, fetch, device, collision, other }

        private struct Rest {
            let until: ContinuousClock.Instant
            let pause: Pause
            let failedStarts: Int
            var failedListings: Int
            var interruption: Attempt?

            func secondsLeft(at now: ContinuousClock.Instant) -> Int64 {
                let left = now.duration(to: until).components
                return left.seconds + (left.attoseconds > 0 ? 1 : 0)
            }
        }

        private struct State {
            var advances = 0
            var converting: ModuleType?
            var background = false
            var interrupted = false
            var rests: [Key: Rest] = [:]
            var edits: [ModuleType: Int] = [:]
        }
        private let state = OSAllocatedUnfairLock(initialState: State())

        func setBackground(_ background: Bool) {
            state.withLock {
                $0.background = background
                if background { $0.interrupted = true }
            }
        }

        var inBackground: Bool { state.withLock { $0.background } }

        // A later request in the same kind gets a fresh deadline.
        func beginRequest() { state.withLock { $0.interrupted = $0.background } }

        func beginEdit(_ kind: ModuleType) throws {
            try state.withLock {
                guard $0.converting != kind else { throw SyncError.alreadyRunning }
                $0.edits[kind, default: 0] += 1
            }
        }

        func endEdit(_ kind: ModuleType) {
            state.withLock { $0.edits[kind, default: 0] -= 1 }
        }

        @discardableResult
        func begin(
            _ kind: ModuleType, endpoint: String? = nil, at now: ContinuousClock.Instant = .now
        ) throws -> (seconds: Int64, pause: Pause)? {
            try state.withLock {
                guard $0.converting == nil, $0.edits[kind, default: 0] == 0 else { throw SyncError.alreadyRunning }
                $0.converting = kind
                guard let rest = $0.rests[Key(kind: kind, endpoint: endpoint)], rest.until > now else { return nil }
                return (rest.secondsLeft(at: now), rest.pause)
            }
        }

        // Expiry allows another attempt. Only a durable stage breaks the start failure streak.
        func staged(_ kind: ModuleType, endpoint: String?) {
            state.withLock {
                $0.advances &+= 1
                $0.rests[Key(kind: kind, endpoint: endpoint)] = nil
            }
        }

        func progress(at endpoint: String?, excluding claimed: Set<ModuleType>) -> (advances: Int, earliest: ContinuousClock.Instant?) {
            state.withLock { state in
                let rests = state.rests.filter { $0.key.endpoint == endpoint && !claimed.contains($0.key.kind) }
                return (state.advances, rests.values.map(\.until).min())
            }
        }

        func succeeded(_ attempt: Attempt, kind: ModuleType, endpoint: String?) {
            let key = Key(kind: kind, endpoint: endpoint)
            state.withLock {
                if attempt == .listing { $0.rests[key]?.failedListings = 0 }
                // A fresh listing also precedes every retry of an interrupted fetch.
                if $0.rests[key]?.interruption == attempt { $0.rests[key]?.interruption = nil }
            }
        }

        func clearRests() { state.withLock { $0.rests.removeAll() } }

        func failed(
            _ kind: ModuleType, endpoint: String?, from start: ContinuousClock.Instant? = nil,
            to now: ContinuousClock.Instant, finalMode: Bool, attempt: Attempt = .other, pause: Pause = .failed
        ) throws -> Int64 {
            try state.withLock {
                try Task.checkCancellation()
                let key = Key(kind: kind, endpoint: endpoint)
                let starts = $0.rests[key]?.failedStarts ?? 0
                let listings = $0.rests[key]?.failedListings ?? 0
                // Suspension can break a connection as well as expire its deadline.
                // Neither that nor a concurrent edit should grow the failure count.
                let listing = attempt == .listing
                let interrupted = $0.interrupted && (listing || attempt == .revision || attempt == .fetch)
                if finalMode, interrupted || attempt == .collision {
                    let delay = interrupted && $0.rests[key]?.interruption == nil ? 0 : 60
                    $0.rests[key] = Rest(until: now + .seconds(delay), pause: pause,
                                         failedStarts: starts, failedListings: listings,
                                         interruption: interrupted ? attempt : nil)
                    if delay == 0 { throw CancellationError() }
                    return Int64(delay)
                }
                let previous = listing ? listings : starts
                let cap = Duration.seconds(3600)
                let costly = attempt == .device || (attempt == .fetch && pause == .timeout)
                let first = finalMode ? Duration.seconds(costly ? 300 : 60) : cap
                // A planning blocker has no timed request. Skip at least the next poll.
                var delay = first
                if let start, attempt != .device { delay = min(first, start.duration(to: now) * 10) }
                // Even a one-attosecond attempt reaches the cap within 72 doublings.
                for _ in 0..<previous where delay > .zero && delay < cap {
                    delay = min(cap, delay * 2)
                }
                let rest = Rest(until: now + delay, pause: pause, failedStarts: listing ? starts : min(starts + 1, 72),
                                failedListings: listing ? min(listings + 1, 72) : listings)
                $0.rests[key] = rest
                return rest.secondsLeft(at: now)
            }
        }

        func end() { state.withLock { $0.converting = nil } }
    }

    enum Step: Equatable {
        case preflight, installed(String), staged(String), pruned, checked, beforeFlip, beforeCommit, committed, notified
        case exported, backedUp, joined, personalStaged
        case placingMedia([String]), beforeInstall(String), beforeRecordingIdentity(String)
    }

    enum Failure: Error {
        case blocked, changed, identity, incomplete, counts, expired, unsupported, laterStart, waitingForRevision, missingOnRead
        case replaced
    }

    enum ClaimChange: String, Error {
        case settlement, modules, ledger, conflicts, userData, library, record, sync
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
        var method: Method
        var rebuiltWithRecord: Bool?
        let fingerprint: String
        var digest: String
        // Only while staging, and only for the same usermodules.db file.
        var stagedIn: LampFileIdentity?
    }

    private enum Refusal: String, Error { case editableBook, identity, ownership, invalidDatabase, invalidMedia }

    // A refusal never grants permission to reuse or prune an installed file.
    private struct Refused: Codable {
        let id: String
        let path: String
        let endpoint: String?
        let recorded: Bool
        let revision: String?
        // Bump when a change to these checks could allow previously refused bytes.
        static let currentVersion = 1
        let checkVersion: Int?
        let reason: String

        func matches(_ id: String, path: String, record: LampSyncFileRecords.Record?) -> Bool {
            LampExactID.same(self.path, path) && LampExactID.same(self.id, id) &&
            recorded == (record != nil) && LampExactID.same(revision, record?.installedRevision)
        }
    }

    private struct Publication: Codable {
        let kind: ModuleType
        let owner: LampFileIdentity
        let data: Data
    }

    private struct Note: Codable {
        var entries: [String: [Entry]] = [:]
        var personal: [String: PersonalStage]?
        var refused: [String: [Refused]]?
        var exports: [String: [Export]]?
        var publication: Publication?

        mutating func refuse(
            _ reason: Refusal, kind: ModuleType, id: String, path: String, endpoint: String?, recorded: Bool, revision: String?
        ) {
            if refused == nil { refused = [:] }
            refused?[kind.rawValue]?.removeAll { $0.endpoint == endpoint && LampExactID.same($0.id, id) }
            refused?[kind.rawValue, default: []].append(Refused(
                id: id, path: path, endpoint: endpoint, recorded: recorded,
                revision: revision, checkVersion: Refused.currentVersion, reason: reason.rawValue
            ))
        }

        mutating func replace(_ entry: Entry, kind: ModuleType) {
            refused?[kind.rawValue]?.removeAll { $0.endpoint == entry.endpoint && LampExactID.same($0.id, entry.id) }
            entries[kind.rawValue]?.removeAll { LampExactID.same($0.id, entry.id) }
            entries[kind.rawValue, default: []].append(entry)
        }
    }

    let database: ModuleDatabase
    let phone: PhoneLibrary
    let support: URL
    var kinds = enabledKinds
    var finalMode = finalEnabled
    var exceptionDefaults: UserDefaults?
    var offlineSource: String?
    var isSyncOff: () -> Bool = { true }
    var readNote: (URL) throws -> Data = { try Data(contentsOf: $0, options: .mappedIfSafe) }
    var fileDigest: (URL) throws -> String = { try LampSyncContentRevision.digest(forFileAt: $0) }
    var requireFreeSpace: ((Int64, URL) throws -> Void)? = nil
    var logMedia: (LibraryConversionPreflight.LogLine) -> Void = { $0.write() }
    var availableBytes: (URL) -> Int64? = LibraryConversionPreflight.capacity(at:)
    var logBlocker: (LibraryConversionPreflight.LogLine) -> Void = { $0.write() }
    var logProgress: (LibraryConversionPreflight.LogLine) -> Void = { $0.write() }
    var logDeferred: (LibraryConversionPreflight.LogLine) -> Void = { $0.write(level: .error) }
    var fingerprint: (ModuleType, String, Database) throws -> String = ConversionInventory.fingerprint
    var onRebuildCheck: @Sendable () -> Void = {}
    var afterPersonalSnapshot: () throws -> Void = {}
    var copyBackup: (URL, URL) throws -> Void = { try FileManager.default.copyItem(at: $0, to: $1) }
    var hook: (Step) throws -> Void = { _ in }
    var clock: @Sendable () -> ContinuousClock.Instant = { .now }
    var sleepUntil: @Sendable (ContinuousClock.Instant) async throws -> Void = { try await Task.sleep(until: $0) }

    private var library: LampLibrary { phone.conversionLibrary }
    var noteURL: URL { support.appendingPathComponent(".lamp-conversion-staging.json") }

    private func load(recovering: Bool = false) throws -> Note {
        do {
            let data = try readNote(noteURL)
            return try JSONDecoder().decode(Note.self, from: data)
        } catch CocoaError.fileReadNoSuchFile {
            return Note()
        } catch where recovering {
            try Task.checkCancellation()
            throw UnreadableStagingNote()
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

    func endpoint(_ source: String) -> String {
        LibrarySyncPass.digest(Data(source.utf8))
    }

    private struct UnreadableStagingNote: Error {}

    // A damaged note may belong to these stores. Neither recovery nor the
    // conversion after the pass may replace it, even on the transaction recheck.
    @discardableResult
    @concurrent func recoverPersonalClaims(source: String?) async throws -> Bool {
        do {
            try await recoverUnstagedKinds(source: source)
            return true
        } catch is UnreadableStagingNote {
            logDeferred(.init(publicText: "Personal recovery deferred: unreadable staging note"))
            return false
        }
    }

    // A replacement usermodules.db has lost the claims as well as its rows.
    // Recover before a pass can import a second copy into the old store.
    private func recoverUnstagedKinds(source: String?) async throws {
        for kind in kinds where PersonalConversionPreflight.kinds.contains(kind) && !database.isClaimed(kind) {
            try Task.checkCancellation()
            let generation = database.generation
            guard try database.read({ try Self.empty(kind, in: $0) }) else { continue }
            let library = phone.library
            _ = try await library.editableModules()
            let move = PersonalConversion(database: database, library: library)
            guard try move.hasPersonalRows(kind) else { continue }
            let file = library.rootURL.appendingPathComponent("UserData.sqlite")
            func stores() throws -> PersonalStage {
                try PersonalStage(owner: LampFileIdentity(regularFileAt: database.fileURL),
                                  destination: LampFileIdentity(regularFileAt: file))
            }
            let pair = try stores()
            guard try load(recovering: true).personal?[kind.rawValue]?.belongs(to: pair) != true else { continue }
            try hook(.beforeFlip)
            try claim(kind, paths: [], source: source, generation: generation, recovering: true) { db, _ in
                guard try Self.empty(kind, in: db), try stores().belongs(to: pair),
                      try move.hasPersonalRows(kind),
                      try load(recovering: true).personal?[kind.rawValue]?.belongs(to: pair) != true
                else { throw Failure.changed }
            }
            await notify(kind)
        }
    }

    private static func empty(_ kind: ModuleType, in db: Database) throws -> Bool {
        let tables: [String]
        switch kind {
        case .highlights: tables = ["highlight_sets", "highlights", "highlight_themes"]
        case .notes: tables = ["note_entries"]
        case .devotional: tables = ["devotional_entries", "devotional_media"]
        default: return false
        }
        for table in tables where try Int.fetchOne(db, sql: "SELECT 1 FROM \(table) LIMIT 1") != nil { return false }
        for table in ["modules", "sync_pending_module_conflicts", "sync_pending_module_publications"] {
            if try Int.fetchOne(db, sql: "SELECT 1 FROM \(table) WHERE type = ? LIMIT 1",
                                arguments: [kind.rawValue]) != nil { return false }
        }
        for item in PersonalConversionPreflight.ledgerKinds(kind) {
            if try Int.fetchOne(db, sql: "SELECT 1 FROM personal_sync_ledger WHERE kind = ? LIMIT 1",
                                arguments: [item.rawValue]) != nil { return false }
        }
        let paths = try String.fetchCursor(db, sql: "SELECT path FROM sync_file_records UNION ALL SELECT path FROM sync_pending_manifest_changes")
        while let path = try paths.next() {
            if LibrarySyncPass.moduleType(of: path) == kind { return false }
            switch (kind, LampSyncFolderLayout.kind(of: path)) {
            case (.notes, .noteMedia), (.devotional, .devotionalMedia), (.devotional, .writingDocument),
                 (.devotional, .writingReview): return false
            default: break
            }
        }
        return true
    }

    @concurrent func synced(source: String, storage: any LampSyncRemoteStore, manifest: LampSyncLibraryManifest) async {
        await run(Server(source: source, storage: storage, manifest: manifest))
    }

    // A failure ends only its own kind's turn. Until a module is staged,
    // even a run past its budget must let the next kind try.
    private struct Budget {
        static let duration = Duration.seconds(20)
        private let until: ContinuousClock.Instant
        var staged = false

        init(now: ContinuousClock.Instant) { until = now + Self.duration }

        func start(at now: ContinuousClock.Instant) throws {
            try Task.checkCancellation()
            if staged && now >= until { throw Failure.laterStart }
        }
    }

    private final class Progress {
        typealias Line = LibraryConversionPreflight.LogLine
        var retryAfter: Int64?
        enum Phase { case preparing, revision, verifying }
        var phase = Phase.preparing

        func attempt(for error: Error) -> Gate.Attempt {
            if error is ClaimChange || (phase == .verifying && (error as? Failure) == .changed) { return .collision }
            return phase == .revision ? .revision : .other
        }

        var suffix: String { retryAfter.map { " retryAfter=\($0)" } ?? "" }

        // A listing or start may set a rest after preparation or picture
        // placement. Give all diagnostics for this kind the same retry time.
        private var messages: [(Line, (Line) -> Void)] = []

        func queue(_ line: Line, to emit: @escaping (Line) -> Void) {
            messages.append((line, emit))
        }

        func flush() {
            for (line, emit) in messages {
                emit(Line(publicText: line.publicText + suffix, moduleID: line.moduleID, path: line.path))
            }
        }

        var moduleID: String?
        var staged = 0
        var total = 0
    }

    struct Pause: Error, Equatable {
        let reason: String
        let moduleID: String?

        static let failed = Pause(reason: "failed", moduleID: nil)
        static let timeout = Pause(reason: "timeout", moduleID: nil)

        static func failure(_ error: Error, moduleID: String? = nil) -> Pause {
            switch error {
            case let pause as Pause: return pause
            case Failure.missingOnRead: return Pause(reason: "missingOnRead", moduleID: moduleID)
            case Failure.waitingForRevision: return Pause(reason: "waitingForRevision", moduleID: moduleID)
            case Failure.expired: return .timeout
            case let url as URLError where url.code == .timedOut: return .timeout
            case LampLibraryError.insufficientSpace:
                return Pause(reason: "lowSpace", moduleID: nil)
            case let file as NSError where file.domain == NSPOSIXErrorDomain && file.code == Int(ENOSPC):
                return Pause(reason: "lowSpace", moduleID: nil)
            case let db as GRDB.DatabaseError where db.resultCode == .SQLITE_FULL:
                return Pause(reason: "lowSpace", moduleID: nil)
            case let file as CocoaError where file.code == .fileWriteOutOfSpace:
                return Pause(reason: "lowSpace", moduleID: nil)
            default: return .failed
            }
        }
    }

    @concurrent func runOfflinePersonal(source: String) async throws -> Pause? {
        guard finalMode, !database.isSyncClaimed else { return nil }
        var job = self
        job.kinds = kinds.filter(PersonalConversionPreflight.kinds.contains)
        job.offlineSource = source
        guard try await job.recoverPersonalClaims(source: source) else { return .failed }
        return try await job.runAttempt(nil)
    }

    // The claim and defaults live in different stores. A kill between
    // commits leaves a journal in the staging note. Replay only against
    // that same, claimed database and before another kind reuses the note.
    @concurrent private func restorePublication() async throws {
        guard finalMode, !database.isSyncClaimed, let defaults = exceptionDefaults else { return }
        var note = try load()
        guard let pending = note.publication else { return }
        if database.isClaimed(pending.kind),
           try LampFileIdentity(regularFileAt: database.fileURL).place == pending.owner.place {
            defaults.set(pending.data, forKey: LibraryExceptions.key)
        }
        note.publication = nil
        try save(note)
    }

    @discardableResult
    @concurrent func run(_ server: Server?) async -> Pause? {
        try? await runAttempt(server)
    }

    @concurrent func runAttempt(_ server: Server?) async throws -> Pause? {
        var pause: Pause?
        var interrupted: Error?
        guard !kinds.isEmpty else { return nil }
        do { try await restorePublication() }
        catch { return .failure(error) }
        var budget = Budget(now: clock())
        for kind in kinds where !database.isClaimed(kind) {
            guard !Task.isCancelled else { return pause }
            let progress = Progress()
            func stop(_ reason: Pause, attempt: Gate.Attempt = .other) {
                if finalMode, progress.retryAfter == nil, !database.isClaimed(kind) {
                    do {
                        progress.retryAfter = try database.conversionGate.failed(
                            kind, endpoint: (server?.source ?? offlineSource).map(endpoint), to: clock(),
                            finalMode: true, attempt: attempt, pause: reason
                        )
                    } catch { interrupted = error; return }
                }
                pause = pause ?? reason
            }
            do {
                try await convert(kind, server: server, budget: &budget, progress: progress)
            } catch let problem as Pause {
                if finalMode || (problem.reason != "backendTransition" && problem.reason != "lowSpace") { stop(problem) }
            } catch Failure.blocked {
                if finalMode { stop(.failed) }
            } catch let change as ClaimChange {
                if finalMode { stop(.failed, attempt: .collision) }
                logDeferred(.init(publicText: "Library conversion \(kind.rawValue) deferred: changed \(change.rawValue)\(progress.suffix)"))
            } catch let refusal as Refusal {
                stop(Pause(reason: refusal.rawValue, moduleID: progress.moduleID))
                logBlocker(.init(publicText: "Library conversion \(kind.rawValue) blocked: \(refusal.rawValue)\(progress.suffix)",
                                 moduleID: progress.moduleID))
            } catch Failure.missingOnRead {
                stop(Pause(reason: "missingOnRead", moduleID: progress.moduleID))
                logBlocker(.init(publicText: "Library conversion \(kind.rawValue) blocked: missingOnRead\(progress.suffix)",
                                 moduleID: progress.moduleID))
            } catch Failure.waitingForRevision {
                stop(Pause(reason: "waitingForRevision", moduleID: progress.moduleID))
                logBlocker(.init(publicText: "Library conversion \(kind.rawValue) blocked: waitingForRevision\(progress.suffix)",
                                 moduleID: progress.moduleID))
            } catch Failure.laterStart where !Task.isCancelled {
                logProgress(.init(publicText: "Library conversion \(kind.rawValue) continues: staged=\(progress.staged) of \(progress.total)"))
            } catch ModuleRebuild.Failure.notRebuildable(let kind, let id, let column) {
                stop(Pause(reason: "notRebuildable", moduleID: id))
                // The source changed after preflight. Leave the whole kind unclaimed.
                logBlocker(.init(publicText: "Library conversion \(kind.rawValue) blocked: notRebuildable \(column)\(progress.suffix)",
                                 moduleID: id))
            } catch {
                if finalMode, !Task.isCancelled {
                    switch error {
                    case SyncError.alreadyRunning, is CancellationError: interrupted = error
                    case let url as URLError where url.code == .cancelled: interrupted = error
                    default: stop(.failure(error), attempt: progress.attempt(for: error))
                    }
                }
                let reason = PhoneLibrary.errorCase(Task.isCancelled ? CancellationError() : error)
                logDeferred(.init(publicText: "Library conversion \(kind.rawValue) deferred: \(reason)\(progress.suffix)",
                                  moduleID: progress.moduleID))
            }
        }
        if pause == nil, let interrupted { throw interrupted }
        return pause
    }

    func makeDeadline(from start: ContinuousClock.Instant, after duration: Duration) -> Deadline {
        database.conversionGate.beginRequest()
        return Deadline(instant: start + duration, clock: clock, sleepUntil: sleepUntil)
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
        _ kind: ModuleType, paths: [String?], server: Server, endpoint: String, progress: Progress
    ) async throws -> [LampExactID: LampSyncRemoteEntry] {
        // Core groups by Swift String. Reject any other spelling in a
        // requested group, even if the exact file is also listed.
        var expected: [String: LampExactID] = [:]
        for expectedPath in paths {
            try Task.checkCancellation()
            guard let path = expectedPath,
                  expected.updateValue(LampExactID(path), forKey: path) == nil,
                  server.manifest.entry(at: path).map({ LampExactID.same($0.path, path) }) != false
            else { throw Failure.changed }
        }
        guard !expected.isEmpty else { return [:] }
        let folder = kind.libraryFolder + "/"
        let start = clock()
        do {
            let items = try await makeDeadline(from: start, after: .seconds(60)).remote { [storage = server.storage] in
                try await storage.list(directory: folder)
            } ?? []
            var files: [LampExactID: LampSyncRemoteEntry] = [:]
            for item in items where !item.isDirectory {
                try Task.checkCancellation()
                let path = folder + item.name
                guard LampSyncFolderLayout.kind(of: path) == .module(.init(kind)),
                      let key = expected[path] else { continue }
                guard key == LampExactID(path) else { throw Failure.changed }
                files[key] = item
            }
            database.conversionGate.succeeded(.listing, kind: kind, endpoint: endpoint)
            return files
        } catch {
            try checkCancellation(error)
            let now = clock()
            progress.retryAfter = try database.conversionGate.failed(
                kind, endpoint: endpoint, from: start, to: now, finalMode: finalMode, attempt: .listing, pause: .failure(error)
            )
            guard case Failure.expired = error else { throw error }
            let seconds = start.duration(to: now).components.seconds
            logBlocker(.init(publicText: "Library conversion \(kind.rawValue) blocked: listTimedOut seconds=\(seconds)\(progress.suffix)"))
            if finalMode { throw Pause.timeout }
            throw Failure.blocked
        }
    }

    private func requireClear(_ report: LibraryConversionPreflight.Report) throws {
        if let blocker = report.blockers.first {
            let module = report.modules.first { $0.blockers.contains(blocker) }
            let reason = blocker == .notRebuildable ? module?.missingColumn.map { " \($0)" } ?? "" : ""
            logBlocker(.init(
                publicText: "Library conversion \(report.kind.rawValue) blocked: \(blocker.rawValue)\(reason)",
                moduleID: module?.id
            ))
            throw Pause(reason: blocker.rawValue, moduleID: module?.id)
        }
    }

    private func prepared(
        _ kind: ModuleType, since start: ContinuousClock.Instant, modules: Int, staged: Int?, progress: Progress
    ) {
        let seconds = start.duration(to: clock()).components.seconds
        let counts = "modules=\(modules)" + (staged.map { " staged=\($0)" } ?? "")
        progress.queue(.init(publicText: "Library conversion \(kind.rawValue) prepared: \(counts) seconds=\(seconds)"),
                       to: logProgress)
    }

    private func convert(
        _ kind: ModuleType, server: Server?, budget: inout Budget, progress: Progress
    ) async throws {
        let source = server?.source ?? offlineSource
        let key = source.map(endpoint)
        let preparing = clock()
        let remaining = try database.conversionGate.begin(kind, endpoint: key, at: preparing)
        defer { database.conversionGate.end() }
        defer { progress.flush() }
        if let remaining {
            logProgress(.init(publicText: "Library conversion \(kind.rawValue) resting: seconds=\(remaining.seconds)"))
            // A poll during a failed request's backoff must keep the problem visible.
            if finalMode {
                progress.retryAfter = remaining.seconds
                throw remaining.pause
            }
        }
        if PersonalConversionPreflight.kinds.contains(kind) {
            guard remaining == nil else { return }
            var note: Note
            do {
                note = try load()
                try await convertPersonal(kind, server: server, note: &note, progress: progress, preparing: preparing)
            } catch {
                // Even a refusal before export can repeat a full scan every pass.
                try checkCancellation(error)
                progress.retryAfter = try database.conversionGate.failed(
                    kind, endpoint: key, from: preparing, to: clock(), finalMode: finalMode,
                    attempt: progress.attempt(for: error), pause: .failure(error, moduleID: progress.moduleID)
                )
                throw error
            }
            try hook(.committed)
            await notify(kind)
            note.personal?[kind.rawValue] = nil
            note.refused?[kind.rawValue] = nil
            try save(note)
            try hook(.notified)
            return
        }
        var note = try load()
        let refusals = note.refused?[kind.rawValue]?.filter {
            $0.endpoint == key && $0.checkVersion == Refused.currentVersion
        } ?? []
        if remaining != nil && refusals.isEmpty { return }

        var finishedPreparation = false
        defer {
            if !finishedPreparation {
                prepared(kind, since: preparing, modules: progress.total, staged: nil, progress: progress)
            }
        }

        try ModuleRebuild.clearTemporaryFiles()
        let generation = database.generation
        guard var report = try LibraryConversionPreflight.read(
            database, kind: kind, source: source, availableBytes: availableBytes(database.fileURL), finalMode: finalMode
        ).first else { throw Failure.unsupported }
        progress.total = report.count
        func checkRefusal(_ id: String, path: String, record: LampSyncFileRecords.Record?) throws {
            if let refused = refusals.first(where: {
                $0.matches(id, path: path, record: record)
            }), let reason = Refusal(rawValue: refused.reason) {
                progress.moduleID = id
                throw reason
            }
        }

        // A matching refusal is already conclusive, even during a rest.
        // Check it before listing and again if the listing refreshed the record.
        if !finalMode, let source, !refusals.isEmpty {
            let records = try database.libraryRecords(source: source)
            for module in report.modules {
                try Task.checkCancellation()
                guard let path = module.path else { continue }
                try checkRefusal(module.id, path: path, record: records.record(path, in: source))
            }
        }
        guard remaining == nil else { return }
        var exports = [Export]()
        if finalMode {
            report.modules.removeAll(where: \.leaveOut)
            var eligible = report
            eligible.modules.removeAll(where: \.needsRawCopy)
            try requireClear(eligible)
        } else {
            try requireClear(report)
        }
        let installed = try await library.installedModuleFiles()
        let eligible = report.modules.filter { !$0.needsRawCopy }
        let ids = Set(eligible.map { LampExactID($0.id) })
        guard ids.count == eligible.count else { throw Failure.changed }
        guard !installed.contains(where: { $0.module.kind != kind && ids.contains(LampExactID($0.module.id)) })
        else { throw Failure.identity }

        // A reset or set-aside can leave the only copy in the library,
        // even if the staging note survived it too.
        let store = try LampFileIdentity(regularFileAt: database.fileURL)
        var extraIdentities: [LampExactID: LampFileIdentity] = [:]
        var extras: [LampInstalledModuleFile] = []
        func proveStaged(_ extra: LampInstalledModuleFile) throws {
            try Task.checkCancellation()
            let id = extra.module.id
            extraIdentities[LampExactID(id)] = try LampFileIdentity(regularFileAt: extra.fileURL)
            guard let cached = note.entries[kind.rawValue]?.first(where: { LampExactID.same($0.id, id) }),
                  let origin = cached.stagedIn, origin.place == store.place,
                  try fileDigest(extra.fileURL) == cached.digest else {
                logBlocker(.init(publicText: "Library conversion \(kind.rawValue) blocked: libraryOnly", moduleID: id))
                throw Pause(reason: "libraryOnly", moduleID: id)
            }
            extras.append(extra)
        }
        let reported = Set(report.modules.map { LampExactID($0.id) })
        for file in installed where file.module.kind == kind && !reported.contains(LampExactID(file.module.id)) {
            try proveStaged(file)
        }

        // Only a locally eligible kind needs a fresh listing.
        var listing: [LampExactID: LampSyncRemoteEntry] = [:]
        if let server, let key {
            listing = try await self.listing(kind, paths: eligible.map(\.path), server: server,
                                             endpoint: key, progress: progress)
            if !finalMode {
                report.checkServer(.init(manifest: server.manifest, listedPaths: Set(listing.keys)))
                try requireClear(report)
            }
        }
        // A record may have appeared while the folder was being listed.
        let records = try source.map { try database.libraryRecords(source: $0) }
        func raw(_ id: String, path: String?, editableBook: Bool = false) throws {
            exports.append(try export(Selection(kind: kind, id: id), path: path, server: server,
                                      records: records, editableBook: editableBook, note: &note))
        }
        var plans: [(id: String, path: String, revision: String?, method: Method, recorded: Bool)] = []
        var protect = Set<LampExactID>()
        let rebuilt = Set((note.entries[kind.rawValue] ?? []).compactMap {
            $0.rebuiltWithRecord == true && $0.endpoint == key ? LampExactID($0.path) : nil
        })
        for module in report.modules {
            try Task.checkCancellation()
            progress.moduleID = module.id
            if finalMode && module.needsRawCopy { continue }
            guard let path = module.path else { throw Failure.changed }
            let record = source.flatMap { records?.record(path, in: $0) }
            if !finalMode { try checkRefusal(module.id, path: path, record: record) }
            let revision = recordedRevision(record)
            let method: Method
            if finalMode, let server {
                let remote = listing[LampExactID(path)]
                let entry = server.manifest.entry(at: path)
                var listed = remote?.revision ?? (entry?.isMember == true ? entry?.revision : nil)
                // Core cannot include a name without a revision in its
                // listing. A rebuild could then look like a fresh upload.
                // On resume the manifest can still name the old revision.
                // Recheck a staged rebuild so a long replacement doesn't
                // consume every pass's start budget ahead of the next file.
                if let remote, remote.revision == nil,
                   listed == nil || (rebuilt.contains(LampExactID(path)) && LampSyncConditionalWrite.namesSameRevision(listed, revision)) {
                    progress.phase = .revision
                    listed = try await makeDeadline(from: clock(), after: .seconds(60)).remote {
                        try await server.storage.revision(path: path)
                    }
                    progress.phase = .preparing
                    database.conversionGate.succeeded(.revision, kind: kind, endpoint: key)
                    guard listed != nil else { throw Failure.waitingForRevision }
                }
                // No local file may become an offer in either agreement gap.
                if remote == nil && ((entry == nil && revision != nil) || (entry?.isMember == true && revision == nil)) {
                    do {
                        let selection = Selection(kind: kind, id: module.id)
                        let expected = try database.read { try selection.stamp(in: $0) }
                        let copy = try await ModuleRebuild.withDatabase(kind: kind, moduleID: module.id, from: database.fileURL) {
                            try export(selection, path: path, server: server, records: records,
                                       rebuilt: $0, expected: expected, note: &note)
                        }
                        exports.append(copy)
                    } catch where Self.permanentShape(error) {
                        try raw(module.id, path: path)
                    }
                    continue
                }
                if remote != nil, let listed, let revision,
                   LampSyncConditionalWrite.namesSameRevision(listed, revision) {
                    // A tombstone can cover an older copy than the one put
                    // back on the server. Ask core which copy it deletes.
                    if entry?.isMember == false {
                        let local = LampSyncFilePlan.Local(path: path, changedSinceUpload: false,
                                                          lastRevision: revision, savedAt: nil)
                        let plan = LampSyncFilePlan.plan(manifest: server.manifest, local: [local],
                                                        deletedLocally: [:], listing: [path: listed])
                        method = plan.deleteLocally.contains(path) ? .rebuilt : .fetched
                    } else {
                        method = .fetched
                    }
                } else {
                    method = .rebuilt
                    if revision == nil, remote != nil || entry != nil { protect.insert(LampExactID(path)) }
                }
            } else if let server, let remote = listing[LampExactID(path)] {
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
            if finalMode && method == .fetched {
                do { try checkRefusal(module.id, path: path, record: record) }
                catch Refusal.editableBook {
                    try raw(module.id, path: path, editableBook: true)
                    continue
                } catch is Refusal {
                    plans.append((module.id, path, revision, .rebuilt, record != nil))
                    continue
                }
            }
            plans.append((module.id, path, revision, method, record != nil))
        }

        // Rule out blockers for the whole kind before scanning any module.
        var staged: [Entry] = []
        for plan in plans {
            try Task.checkCancellation()
            progress.moduleID = plan.id
            let hash = try database.read { try fingerprint(kind, plan.id, $0) }
            staged.append(Entry(id: plan.id, path: plan.path, endpoint: key, recorded: plan.recorded,
                                revision: plan.revision, method: plan.method,
                                rebuiltWithRecord: plan.method == .rebuilt && plan.recorded ? true : nil,
                                fingerprint: hash, digest: ""))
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
        func reusable(_ file: LampInstalledModuleFile, digest: String) throws -> Bool {
            do { return try checkedDigest(file) == digest }
            catch {
                try checkCancellation(error)
                return false
            }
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
                $0.method == entry.method && $0.rebuiltWithRecord == entry.rebuiltWithRecord && $0.fingerprint == entry.fingerprint
            }), let file = file(entry.id, kind, in: installed),
               try reusable(file, digest: cached.digest) {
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
        prepared(kind, since: preparing, modules: progress.total, staged: progress.staged, progress: progress)

        for index in pending {
            var entry = staged[index]
            let start = clock()
            try budget.start(at: start)
            progress.moduleID = entry.id
            func install() async throws {
                try await attempt(entry, kind: kind, server: server, start: start, progress: progress, refuse: { reason in
                    note.refuse(reason, kind: kind, id: entry.id, path: entry.path, endpoint: entry.endpoint,
                                recorded: entry.recorded, revision: entry.revision)
                    try save(note)
                }) {
                    try hook(.installed(entry.id))
                    try Task.checkCancellation()
                    guard let file = file(entry.id, kind, in: try await library.installedModuleFiles())
                    else { throw Failure.incomplete }
                    entry.stagedIn = store
                    entry.digest = try checkedDigest(file)
                    note.replace(entry, kind: kind)
                    try save(note)
                }
            }
            do {
                do { try await install() }
                catch where finalMode && entry.method == .fetched && Self.shouldRebuild(error) {
                    if case Refusal.editableBook = error { throw error }
                    entry.method = .rebuilt
                    entry.rebuiltWithRecord = entry.recorded ? true : nil
                    try await install()
                }
            } catch where finalMode && Self.permanentShape(error) {
                try checkCancellation(error)
                try raw(entry.id, path: entry.path, editableBook: (error as? Refusal) == .editableBook)
                continue
            }
            budget.staged = true
            database.conversionGate.staged(kind, endpoint: key)
            try hook(.staged(entry.id))
            staged[index] = entry
            progress.staged += 1
            let elapsed = start.duration(to: clock())
            if elapsed >= Budget.duration {
                progress.queue(.init(publicText: "Library conversion \(kind.rawValue) ran over: seconds=\(elapsed.components.seconds)",
                                     moduleID: entry.id), to: logProgress)
            }
            progress.moduleID = nil
        }

        staged.removeAll { $0.digest.isEmpty }
        if finalMode {
            for module in report.modules where module.needsRawCopy {
                progress.moduleID = module.id
                try raw(module.id, path: module.path, editableBook: module.editableBook)
            }
            // An interrupted run may have staged a module we now export,
            // including a fetch refused or a rebuild rejected during this run.
            let aside = Set(exports.map { LampExactID($0.selection.id) })
            for file in installed where file.module.kind == kind && aside.contains(LampExactID(file.module.id)) {
                try proveStaged(file)
            }
        }
        // Once everything is staged the claim must be able to finish this pass.
        progress.phase = .verifying
        try Task.checkCancellation()
        // Core records plan removals in the library's UserData.sqlite.
        // The phone reads and syncs selection and progress from UserData/user.db.
        for extra in extras {
            try Task.checkCancellation()
            guard database.generation == generation,
                  try LampFileIdentity(regularFileAt: extra.fileURL) == extraIdentities[LampExactID(extra.module.id)]
            else { throw Failure.changed }
            if finalMode {
                guard let observed = extraIdentities[LampExactID(extra.module.id)],
                      try await library.discardInstalledCopy(moduleID: extra.module.id, ifUnchangedSince: observed)
                else { throw Failure.changed }
            } else {
                try await library.remove(moduleID: extra.module.id)
            }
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
            if kind == .translation, phone.summary(moduleID: entry.id, kind: kind) == nil {
                if finalMode {
                    try raw(entry.id, path: entry.path)
                    guard let identity = identities[LampExactID(entry.id)],
                          try await library.discardInstalledCopy(moduleID: entry.id, ifUnchangedSince: identity)
                    else { throw Failure.changed }
                    staged.removeAll { LampExactID.same($0.id, entry.id) }
                    try await phone.load()
                    continue
                }
                logBlocker(.init(publicText: "Library conversion \(kind.rawValue) blocked: summaryUnavailable",
                                 moduleID: entry.id))
                throw Pause(reason: "summaryUnavailable", moduleID: entry.id)
            }
            if protect.contains(LampExactID(entry.path)) {
                try setAside(installed.fileURL, entry: entry)
            }
        }
        progress.moduleID = nil
        try hook(.checked)
        try hook(.beforeFlip)
        try Task.checkCancellation()
        try flip(kind, staged, report: report, exports: exports, source: source, generation: generation, progress: progress)
        try hook(.committed)
        await notify(kind)
        for index in staged.indices { staged[index].stagedIn = nil }
        note.entries[kind.rawValue] = staged
        note.refused?[kind.rawValue] = nil
        try save(note)
        try hook(.notified)
    }

    // The server can replace or delete this unagreed copy on the first
    // pass. Publish a separate clone before the claim, also on a staging hit.
    private func setAside(_ archive: URL, entry: Entry) throws {
        let fm = FileManager.default
        let folder = try database.setAsideParent()
        guard try folder.resourceValues(forKeys: [.isSymbolicLinkKey]).isSymbolicLink != true else { throw Failure.changed }
        let name = (entry.path as NSString).lastPathComponent
        let filename = name.utf8.count <= 180 ? entry.digest + "-" + name : entry.digest + ".lamp"
        let destination = folder.appendingPathComponent(filename)
        if fm.fileExists(atPath: destination.path) {
            _ = try LampFileIdentity(regularFileAt: destination)
            guard try fileDigest(destination) == entry.digest else { throw Failure.changed }
            return
        }
        let scratch = folder.appendingPathComponent("." + UUID().uuidString)
        defer { try? fm.removeItem(at: scratch) }
        try fm.copyItem(at: archive, to: scratch)
        guard try fileDigest(scratch) == entry.digest else { throw Failure.changed }
        try fm.moveItem(at: scratch, to: destination)
    }

    private func recordedRevision(_ record: LampSyncFileRecords.Record?) -> String? {
        finalMode ? record?.effectiveRevision : record?.installedRevision
    }

    private func file(_ id: String, _ kind: ModuleType, in files: [LampInstalledModuleFile]) -> LampInstalledModuleFile? {
        files.first { $0.module.kind == kind && LampExactID.same($0.module.id, id) }
    }

    private func notify(_ kind: ModuleType) async {
        if kind == .devotional {
            await database.refreshWritingList()
            return
        }
        if kind == .notes {
            await database.refreshNotesList()
            return
        }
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
        if finalMode {
            switch error {
            case SyncError.alreadyRunning, Failure.laterStart: throw error
            default: break
            }
        }
    }

    private static func installFailure(_ error: Error) -> LampSyncLibraryPass.InstallFailure {
        switch error {
        case is Refusal, ModuleRebuild.Failure.notRebuildable: .refusal
        // The phone decompresses the download before core sees it.
        case is LampZlib.DecompressionError: .suspectedDamage
        default: LampSyncLibraryPass.classifyInstallFailure(error)
        }
    }

    private static func permanentShape(_ error: Error) -> Bool {
        installFailure(error) != .retryable
    }

    private static func shouldRebuild(_ error: Error) -> Bool {
        (error as? Failure) == .replaced || permanentShape(error)
    }

    // Include installation, the digest and the durable staging note in one
    // attempt. A failure after accepting the download would repeat that
    // download on every pass, even when the failure itself is immediate.
    private func attempt(
        _ entry: Entry, kind: ModuleType, server: Server?, start: ContinuousClock.Instant,
        progress: Progress, refuse: (Refusal) throws -> Void, record: () async throws -> Void
    ) async throws {
        var accepted = false
        do {
            if let server, entry.method == .fetched {
                try await fetch(entry, kind: kind, server: server, accepted: &accepted, progress: progress)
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
            var failure = error
            if let reason = error as? Refusal {
                do { try refuse(reason) }
                catch {
                    try checkCancellation(error)
                    failure = error
                }
            }
            if finalMode, Self.shouldRebuild(failure) { throw failure }
            let now = clock()
            // Bad bytes and permanent refusals belong to this revision.
            // Device work (including saving either note) gets the full rest.
            let attempt: Gate.Attempt
            if failure is Refusal || failure is LampZlib.DecompressionError { attempt = .other }
            else if accepted { attempt = .device }
            else { attempt = entry.method == .fetched ? .fetch : .other }
            progress.retryAfter = try database.conversionGate.failed(
                kind, endpoint: entry.endpoint, from: start, to: now, finalMode: finalMode,
                attempt: attempt, pause: .failure(failure, moduleID: entry.id)
            )
            guard case Failure.expired = failure, !accepted, entry.method == .fetched else { throw failure }
            let elapsed = start.duration(to: now)
            logBlocker(.init(publicText: "Library conversion \(kind.rawValue) blocked: fetchTimedOut seconds=\(elapsed.components.seconds)\(progress.suffix)",
                             moduleID: entry.id))
            if finalMode { throw Pause.timeout }
            throw Failure.blocked
        }
    }

    private func download(
        _ path: String, revision: String?, from server: Server, to archive: URL, confirmReplacement: Bool = false
    ) async throws {
        if finalMode, database.conversionGate.inBackground { throw CancellationError() }
        let backstop = makeDeadline(from: clock(), after: .seconds(300))
        let body = try await backstop.remote { [storage = server.storage] in
            try await storage.read(path: path, into: archive)
        }
        guard let body else { throw Failure.missingOnRead }
        guard let revision, let received = body.revision, !received.isEmpty else { throw Failure.waitingForRevision }
        if !LampSyncConditionalWrite.namesSameRevision(received, revision) {
            // A folder listing can repeat the manifest's old agreement. Only
            // an independent probe matching the body confirms a replacement.
            if confirmReplacement {
                let current = try await backstop.remote { [storage = server.storage] in
                    try await storage.revision(path: path)
                }
                if LampSyncConditionalWrite.namesSameRevision(received, current) { throw Failure.replaced }
            }
            throw Failure.waitingForRevision
        }
    }

    // Only a failure in the downloaded schema is a verdict on its revision.
    // Local database and filesystem failures must remain retryable.
    private func inspectionFailure(_ error: Error, stagingMedia: Bool = false) -> Error {
        switch error {
        case LampPortableModuleInspector.InspectionError.foreignRows:
            return Refusal.ownership
        case LampPortableModuleInspector.InspectionError.missingIdentity,
             LampPortableModuleInspector.InspectionError.wrongKind, Failure.identity:
            return Refusal.identity
        case LampLibraryError.invalidModuleMedia:
            return Refusal.invalidMedia
        case is LampPortableModuleInspector.InspectionError, is DecodingError:
            return Refusal.invalidDatabase
        case let failure as GRDB.DatabaseError where !stagingMedia:
            switch failure.resultCode {
            case .SQLITE_NOTADB, .SQLITE_CORRUPT, .SQLITE_ERROR, .SQLITE_MISMATCH:
                return Refusal.invalidDatabase
            default: return error
            }
        default: return error
        }
    }

    private func fetch(
        _ entry: Entry, kind: ModuleType, server: Server, accepted: inout Bool, progress: Progress
    ) async throws {
        try await LampSyncScratchFile.with { scratch in
            let folder = scratch.deletingLastPathComponent()
            let archive = scratch.appendingPathExtension("lamp")
            try await download(entry.path, revision: entry.revision, from: server, to: archive,
                               confirmReplacement: finalMode)
            accepted = true
            // Canonical read-only .lamp files cannot use a filename fallback.
            // Inspect on disk so media preparation can use the same unpack.
            try LampZlib.decompress(fileAt: archive, to: scratch, maximumBytes: LampZlib.largestModule)
            try Task.checkCancellation()
            let prepared: LampModuleMedia.Prepared
            var stagingMedia = false
            do {
                let content = try LampPortableModuleInspector.inspect(databaseAt: scratch)
                guard content.kind == kind, LampExactID.same(content.id, entry.id),
                      LampSyncModuleFiles.matchesContentIdentity(listedID: entry.id, contentID: content.id, isNotes: false)
                else { throw Refusal.identity }
                try LampPortableModuleInspector.validateOwnership(
                    databaseURL: scratch, expectedID: entry.id, kind: kind, verifyIntegrity: false
                )
                if kind == .book, try ConversionInventory.editableBook(at: scratch, id: entry.id) {
                    throw Refusal.editableBook
                }
                try Task.checkCancellation()
                let here = await LibrarySyncPass.here
                prepared = try LampModuleMedia.prepare(
                    databaseAt: scratch, moduleID: entry.id, kind: kind,
                    stagingFolder: folder.appendingPathComponent("media"),
                    beforeStaging: { bytes in
                        stagingMedia = true
                        if let requireFreeSpace { try requireFreeSpace(bytes, folder) }
                        else { try ModuleSyncManager.requireFreeSpace(bytes, at: folder, here: here) }
                    }
                )
            } catch {
                throw inspectionFailure(error, stagingMedia: stagingMedia)
            }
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
                    conversionCache: ModuleMediaStorage(documentsURL: database.documentsURL),
                    stagingFolder: folder.appendingPathComponent("placing"), placed: &placed
                )
                for file in report.files {
                    if case .leftAlone(let reason) = file.outcome {
                        progress.queue(.init(publicText: "Library conversion picture refused: \(reason)",
                                             moduleID: entry.id, path: file.path), to: logMedia)
                    }
                }
                if report.skippedForKind > 0 {
                    progress.queue(.init(publicText: "Library conversion pictures skipped: \(report.skippedForKind)",
                                         moduleID: entry.id), to: logMedia)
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

    private func flip(
        _ kind: ModuleType, _ staged: [Entry], report: LibraryConversionPreflight.Report, exports: [Export], source: String?, generation: UUID, progress: Progress
    ) throws {
        try claim(kind, paths: staged.map(\.path), source: source, generation: generation, progress: progress) { db, records in
            if finalMode {
                guard try ConversionInventory.registryOwners(in: db) == report.owners,
                      staged.count + exports.count == report.modules.count else { throw Failure.changed }
                try verifyExports(exports, in: db, source: source, records: records)
                try remember(exports, kind: kind, changed: false, source: source, in: db)
            } else {
                guard try ConversionInventory.matches(kind, staged.map { LampExactID($0.id) }, in: db) else { throw Failure.changed }
            }
            for entry in staged {
                if let source, let records {
                    let record = records.record(entry.path, in: source)
                    guard (record != nil) == entry.recorded, finalMode || record?.pendingRevision == nil,
                          LampExactID.same(recordedRevision(record), entry.revision) else { throw Failure.changed }
                }
                guard try ConversionInventory.fingerprint(kind, id: entry.id, in: db) == entry.fingerprint else { throw Failure.changed }
                try rebase(entry.path, digest: entry.digest, in: db)
            }
        }
    }

    private func claim(
        _ kind: ModuleType, paths: [String], source: String?, generation: UUID,
        recovering: Bool = false, progress: Progress? = nil, verify: (Database, LampSyncFileRecords?) throws -> Void
    ) throws {
        try database.writeWithoutTransaction { db in
            // Count only the time after BEGIN IMMEDIATE succeeds. A rollback
            // can keep other writes waiting just as long as a commit.
            var start: ContinuousClock.Instant?
            var committed = false
            defer {
                if let start, let progress {
                    let parts = start.duration(to: clock()).components
                    let ms = parts.seconds * 1000 + parts.attoseconds / 1_000_000_000_000_000
                    let label = committed ? "flip" : "flip rolled back"
                    progress.queue(.init(publicText: "Library conversion \(kind.rawValue) \(label): modules=\(paths.count) ms=\(ms)"),
                                   to: logProgress)
                }
            }
            try db.inTransaction(.immediate) {
                if kind == .translation || PersonalConversionPreflight.kinds.contains(kind) { start = clock() }
                guard database.generation == generation else { throw Failure.changed }
                let blockers = try LibraryConversionPreflight.blockers(in: db, source: source, documents: database.documentsURL)
                if recovering {
                    // Only this kind must be empty. Other kinds can have work
                    // that only the pass about to start can settle.
                    guard !blockers.contains(.backendTransition) else { throw ClaimChange.settlement }
                    try verify(db, nil)
                } else {
                    guard blockers.isEmpty || (finalMode && blockers.allSatisfy(\.settlesByPass)) else { throw ClaimChange.settlement }
                    try requireExactRecords(paths, in: db)
                    let records = try source.map {
                        try database.isSyncClaimed ? database.fileRecords() : ModuleDatabase.libraryRecords(source: $0, in: db)
                    }
                    if !finalMode, let source, let records {
                        guard !LibrarySyncPass.hasUnsentDocuments(source: source, database: database, records: records),
                              !LibrarySyncPass.hasUnsentReviews(source: source, database: database, records: records)
                        else { throw Failure.changed }
                    }
                    try verify(db, records)
                }
                try database.recordClaim(kind, in: db)
                try hook(.beforeCommit)
                // Settings live in the personal database. Check as late as
                // possible so a change during the fingerprint reads rolls back
                // the provisional claim and every digest with it.
                // Recovery only restores ownership. It publishes no files or digests.
                guard recovering || source != nil || isSyncOff() else { throw ClaimChange.sync }
                try Task.checkCancellation()
                return .commit
            }
            committed = true
        }
        database.conversionGate.staged(kind, endpoint: source.map(endpoint))
    }
}

private extension LibraryConversion {
    private struct PersonalStage: Codable {
        let owner: LampFileIdentity
        let destination: LampFileIdentity
        struct Install: Codable {
            let id: String
            // Older notes recorded only the identity after installation.
            let digest: String?
            var identity: LampFileIdentity?
        }
        // Older staging notes predate read-only installs.
        var installs: [Install]? = []

        func belongs(to other: Self) -> Bool {
            owner.place == other.owner.place && destination.place == other.destination.place
        }
    }

    // A read-only personal file must survive adoption as an installed archive.
    // The pass writer cannot reproduce it, even when every row matches.
    private func fetchReadOnlyModule(
        kind: ModuleType, id: String, path: String, revision: String, server: Server, move: PersonalConversion,
        recordIntent: (String) throws -> Void
    ) async throws -> PersonalConversion.FetchedModule? {
        try await LampSyncScratchFile.with { scratch in
            let archive = scratch.appendingPathExtension("lamp")
            do {
                try await download(path, revision: revision, from: server, to: archive)
            } catch where finalMode && !(error is Failure) && !(error is CocoaError) {
                try checkCancellation(error)
                if Pause.failure(error).reason == "lowSpace" { throw error }
                throw Failure.waitingForRevision
            }
            let digest = try fileDigest(archive)
            try LampZlib.decompress(fileAt: archive, to: scratch, maximumBytes: LampZlib.largestModule)
            try Task.checkCancellation()
            do {
                let content = try LampPortableModuleInspector.inspect(databaseAt: scratch, requireImportSchema: true)
                guard content.kind == kind, LampExactID.same(content.id, id) else { throw Refusal.identity }
                try LampPortableModuleInspector.validateOwnership(
                    databaseURL: scratch, expectedID: id, kind: kind, verifyIntegrity: false
                )
                try move.readOnly(scratch) { db in
                    // Core strips carried media on install. We need the exact server bytes.
                    guard try !db.tableExists(LampModuleMedia.tableName) else { throw Refusal.invalidMedia }
                    let flag = try Int64.fetchOne(db, sql: "SELECT is_editable FROM module_meta WHERE id = ?", arguments: [id])
                    guard LampSyncEditableModules.moduleFileReadOnly(isEditable: flag) else { throw Refusal.identity }
                }
            } catch {
                if finalMode && Self.installFailure(error) == .suspectedDamage { throw error }
                throw inspectionFailure(error)
            }
            let matches = try move.readOnly(scratch) { db in
                try PersonalConversionPreflight.matchesReadOnlyRows(database, kind: kind, id: id, server: db)
            }
            guard matches else { return nil }
            try FileManager.default.removeItem(at: scratch)
            try FileManager.default.setAttributes([.modificationDate: Date(timeIntervalSince1970: 0)],
                                                  ofItemAtPath: archive.path)
            try recordIntent(digest)
            try hook(.beforeInstall(id))
            try Task.checkCancellation()
            try await library.installReporting(from: archive, dating: .keepSourceDate)
            try hook(.beforeRecordingIdentity(id))
            guard let installed = file(id, kind, in: try await library.installedModuleFiles()) else {
                throw Failure.incomplete
            }
            return .init(archive: installed.fileURL, identity: try LampFileIdentity(regularFileAt: installed.fileURL),
                         digest: digest)
        }
    }

    private func discardArchive(_ kind: ModuleType, _ id: String, identity: LampFileIdentity) async throws {
        let discarded = try await library.discardInstalledCopy(moduleID: id, ifUnchangedSince: identity)
        if !discarded {
            logDeferred(.init(publicText: "Library conversion \(kind.rawValue) discard skipped: archive changed or missing",
                              moduleID: id))
        }
    }

    private func convertPersonal(
        _ kind: ModuleType, server: Server?, note: inout Note, progress: Progress, preparing: ContinuousClock.Instant
    ) async throws {
        var finishedPreparation = false
        defer {
            if !finishedPreparation {
                prepared(kind, since: preparing, modules: progress.total, staged: nil, progress: progress)
            }
        }
        let source = server?.source ?? offlineSource
        let generation = database.generation
        // Opening through core ensures its schema is current. Pin both
        // stores before writing the note that authorizes a later discard.
        _ = try await library.editableModules()
        let userData = library.rootURL.appendingPathComponent("UserData.sqlite")
        var stage = PersonalStage(owner: try LampFileIdentity(regularFileAt: database.fileURL),
                                 destination: try LampFileIdentity(regularFileAt: userData))
        let group: LampPersonalDataKind = kind == .highlights ? .highlights : kind == .notes ? .notes : .writing
        func requireSameStores() throws {
            guard database.generation == generation,
                  try LampFileIdentity(regularFileAt: database.fileURL).place == stage.owner.place,
                  try LampFileIdentity(regularFileAt: userData).place == stage.destination.place else { throw Failure.changed }
        }
        func discard() async throws {
            guard let prior = note.personal?[kind.rawValue], prior.belongs(to: stage) else { throw Failure.changed }
            try requireSameStores()
            try database.read { try ModuleDatabase.requireUnclaimed(kind, in: $0) }
            if let installs = prior.installs, !installs.isEmpty {
                let files = try await library.installedModuleFiles()
                for install in installs {
                    try Task.checkCancellation()
                    guard let archive = file(install.id, kind, in: files)?.fileURL else { continue }
                    let current = try LampFileIdentity(regularFileAt: archive)
                    if current != install.identity {
                        // A kill can leave just the intent. A later local choice
                        // can have the same bytes, but not the download date.
                        guard current.modifiedSeconds == 0, current.modifiedNanoseconds == 0,
                              let digest = install.digest, try fileDigest(archive) == digest else { continue }
                    }
                    try Task.checkCancellation()
                    try await discardArchive(kind, install.id, identity: current)
                }
                try await phone.load()
            }
            // Until the claim, this kind's entire ledger derives from the phone.
            try await library.erasePersonalData(kinds: [group], includingLedger: true, keepingModules: false)
            // The queue may also hold an earlier wipe. Keep the unclaimed
            // kind's agreements because they still describe the old store.
            let pending = try await library.pendingErasure()
            try database.forgetErasedRecords(pending.paths, claims: database.claimedKinds)
            try await library.clearPendingErasure(pending)
        }
        try Task.checkCancellation()
        guard database.generation == generation else { throw Failure.changed }
        if note.personal?[kind.rawValue]?.belongs(to: stage) == true {
            try await discard()
        }

        let snapshot = try database.read { try PersonalConversion.Snapshot(kind, in: $0, finalMode: finalMode) }
        try afterPersonalSnapshot()
        let inputs = try LibraryConversionPreflight.Inputs(database, source: source, finalMode: finalMode)
        guard var scan = try PersonalConversionPreflight.read(database, inputs: inputs, kind: kind).first
        else { throw Failure.unsupported }
        progress.total = scan.modules.count
        func block(_ reason: String, id: String? = nil) throws -> Never {
            logBlocker(.init(publicText: "Library conversion \(kind.rawValue) blocked: \(reason)", moduleID: id))
            throw Pause(reason: reason, moduleID: id)
        }
        if let reason = (finalMode ? scan.common.first?.rawValue : scan.blockers.first) {
            let owner = scan.modules.first { module in
                module.counts.keys.contains { $0.rawValue == reason && $0.blocks(kind, role: module.role) }
            }
            try block(reason, id: owner?.id)
        }
        let registered = scan.modules.filter { $0.role != nil }
        let ids = Set(registered.map { LampExactID($0.id) })
        guard ids.count == registered.count, ids == Set(snapshot.changes.keys) else { throw Failure.changed }
        var exports = [Export]()
        var withheldLedger = Set<PersonalConversion.Key>()
        var omitted = Set<LampExactID>()
        var changed = false
        func setAside(_ selection: Selection, path: String? = nil) throws {
            exports.append(try export(selection, path: path, server: server, records: inputs.records,
                                      note: &note))
            withheldLedger.formUnion(try database.read { try selection.ledgerKeys(in: $0) })
        }
        if finalMode {
            for module in scan.modules {
                try Task.checkCancellation()
                if module.needsCopy(kind) {
                    let path = module.path ?? (try? LampSyncFolderLayout.modulePath(kind: .init(kind), moduleID: module.id))
                    try setAside(Selection(kind: kind, id: module.id), path: path)
                    omitted.insert(LampExactID(module.id))
                    continue
                }
                for key in module.orphans.sorted() {
                    try setAside(Selection(kind: kind, id: module.id, conflict: key.string))
                }
                for key in module.rejected.sorted() {
                    try setAside(Selection(kind: kind, id: module.id, item: key.string))
                }
                if module.role == nil { omitted.insert(LampExactID(module.id)) }
                if module.counts[.differingPairs] != nil || module.counts[.oldCollection] != nil {
                    changed = true
                }
            }
            scan.modules.removeAll { omitted.contains(LampExactID($0.id)) }
        }
        let installed = try await library.installedModuleFiles()
        let folded = Set(scan.modules.map { LampBookMediaFiles.fileSystemKey($0.id) })
        if let file = installed.first(where: {
            $0.module.kind == kind || folded.contains(LampBookMediaFiles.fileSystemKey($0.module.id))
        }) { try block("libraryOnly", id: file.module.id) }

        let paths = try scan.modules.map { try LampSyncFolderLayout.modulePath(kind: .init(kind), moduleID: $0.id) }
        var readOnly = scan.modules.indices.filter { kind != .highlights && scan.modules[$0].role == .readOnly }
        func omit(_ index: Int, exportCopy: Bool) throws {
            let id = scan.modules[index].id
            if exportCopy { try setAside(Selection(kind: kind, id: id), path: paths[index]) }
            omitted.insert(LampExactID(id))
        }
        func unconfirmed(_ index: Int) throws {
            // Keep the rows without blocking a retry when the server copy is uncertain.
            let id = scan.modules[index].id
            try setAside(Selection(kind: kind, id: id))
            omitted.insert(LampExactID(id))
        }
        if finalMode && server == nil {
            for index in readOnly { try unconfirmed(index) }
            readOnly = []
        }
        // The dry run skips these archives. A real move must clone their
        // pictures, so reject missing or malformed references before fetching.
        if kind == .devotional {
            for index in readOnly {
                let module = scan.modules[index]
                for check in [PersonalConversionPreflight.Check.invalidMedia, .readOnlyMissingPictures]
                    where module.counts[check] != nil {
                    try block(check.rawValue, id: module.id)
                }
            }
        }
        func reject(_ check: PersonalConversionPreflight.Check, at index: Int) throws -> Never {
            // A launch scan has no remote bytes. Report the evidence learned during the pass.
            scan.modules[index].add(check)
            logProgress(.init(publicText: "Library conversion \(kind.rawValue) \(check.rawValue)=\(scan.count(check))"))
            try block(check.rawValue, id: scan.modules[index].id)
        }
        if let server {
            if !readOnly.isEmpty {
                try database.read { try requireExactRecords(paths, in: $0) }
                let key = endpoint(server.source)
                if !finalMode, let refusals = note.refused?[kind.rawValue] {
                    for index in readOnly {
                        try Task.checkCancellation()
                        let id = scan.modules[index].id
                        let path = paths[index]
                        let record = inputs.records?.record(path, in: server.source)
                        if let refusal = refusals.first(where: {
                            $0.endpoint == key && $0.checkVersion == Refused.currentVersion &&
                            $0.matches(id, path: path, record: record)
                        }), let reason = Refusal(rawValue: refusal.reason) {
                            try block(reason.rawValue, id: id)
                        }
                    }
                }
                let files: [LampExactID: LampSyncRemoteEntry]
                do {
                    files = try await listing(kind, paths: readOnly.map { paths[$0] }, server: server,
                                              endpoint: key, progress: progress)
                } catch {
                    try checkCancellation(error)
                    guard finalMode, !(error is Failure) else { throw error }
                    for index in readOnly { try unconfirmed(index) }
                    readOnly = []
                    files = [:]
                }
                for index in readOnly {
                    let path = paths[index]
                    let member = server.manifest.entry(at: path)
                    guard member?.isMember != false, let remote = files[LampExactID(path)] else {
                        if finalMode {
                            try omit(index, exportCopy: member?.isMember != true)
                            continue
                        }
                        try reject(.readOnlyNoServerCopy, at: index)
                    }
                    let recorded = recordedRevision(inputs.records?.record(path, in: server.source))
                    if let listed = remote.revision ?? member?.revision,
                       !LampSyncConditionalWrite.namesSameRevision(listed, recorded) {
                        if finalMode {
                            try omit(index, exportCopy: false)
                            continue
                        }
                        try block("waitingForRevision", id: scan.modules[index].id)
                    }
                    if finalMode, recorded == nil { try omit(index, exportCopy: false) }
                }
                readOnly.removeAll { omitted.contains(LampExactID(scan.modules[$0].id)) }
            }
            for (module, path) in zip(scan.modules, paths) {
                // Personal exports can merge, including a module recreated
                // after the phone forgot its previous agreement.
                if finalMode { continue }
                let entry = server.manifest.entry(at: path)
                if entry?.isMember == false || (entry != nil && inputs.records?.record(path, in: server.source) == nil) {
                    try block("unsettled", id: module.id)
                }
            }
        }
        try hook(.preflight)
        try Task.checkCancellation()
        var move = PersonalConversion(database: database, library: library, hook: hook, keepBackup: {
            try saveBackup($0, kind: kind)
        })
        try requireSameStores()
        if try move.hasPersonalRows(kind) { try block("libraryOnly") }
        if kind == .notes || kind == .devotional {
            try move.sweepTemporaryPictures(kind == .notes ? .note : .devotional)
        }
        if note.personal == nil { note.personal = [:] }
        note.personal?[kind.rawValue] = stage
        try save(note)

        if let server, let records = inputs.records {
            move.damagedPicture = { id, path, kept in
                let action = kept ? "kept published picture" : "blocked"
                progress.queue(.init(publicText: "Library conversion \(kind.rawValue) \(action): local bytes differ from the published copy",
                                     moduleID: id, path: path), to: kept ? logMedia : logBlocker)
            }
            move.uploadedDigest = { records.record($0, in: server.source)?.uploadedDigest }
            for index in readOnly {
                try Task.checkCancellation()
                let id = scan.modules[index].id
                let path = paths[index]
                progress.moduleID = id
                guard let revision = recordedRevision(records.record(path, in: server.source)) else {
                    try reject(.readOnlyNoServerCopy, at: index)
                }
                let fetched: PersonalConversion.FetchedModule
                do {
                    let copy = try await fetchReadOnlyModule(kind: kind, id: id, path: path, revision: revision,
                                                           server: server, move: move) { digest in
                        stage.installs?.append(.init(id: id, digest: digest, identity: nil))
                        note.personal?[kind.rawValue] = stage
                        try save(note)
                    }
                    guard let copy else {
                        if finalMode {
                            try omit(index, exportCopy: true)
                            continue
                        }
                        try reject(.readOnlyRowsDiffer, at: index)
                    }
                    fetched = copy
                } catch Failure.waitingForRevision where finalMode, Failure.expired where finalMode {
                    try omit(index, exportCopy: false)
                    continue
                } catch Failure.missingOnRead {
                    if finalMode {
                        if server.manifest.entry(at: path)?.isMember == true {
                            try unconfirmed(index)
                        } else {
                            try omit(index, exportCopy: true)
                        }
                        continue
                    }
                    try reject(.readOnlyNoServerCopy, at: index)
                } catch where finalMode && Self.permanentShape(error) {
                    try checkCancellation(error)
                    if Self.installFailure(error) == .suspectedDamage {
                        try unconfirmed(index)
                    } else {
                        try omit(index, exportCopy: true)
                    }
                    continue
                } catch let reason as Refusal {
                    try Task.checkCancellation()
                    note.refuse(reason, kind: kind, id: id, path: path, endpoint: endpoint(server.source),
                                recorded: true, revision: revision)
                    try save(note)
                    try block(reason.rawValue, id: id)
                }
                guard let offset = stage.installs?.indices.last else { throw Failure.changed }
                stage.installs?[offset].identity = fetched.identity
                note.personal?[kind.rawValue] = stage
                do { try save(note) }
                catch {
                    try await discardArchive(kind, id, identity: fetched.identity)
                    throw error
                }
                move.fetchedModules[LampExactID(id)] = fetched
                try hook(.installed(id))
                progress.moduleID = nil
            }
            move.renameTimes = { [scan] exported in
                try await renameTimes(scan, paths: paths, server: server, records: records, exported: exported)
            }
        }

        let fetchedIDs = readOnly.filter { !omitted.contains(LampExactID(scan.modules[$0].id)) }
            .map { (scan.modules[$0].id, paths[$0]) }
        scan.modules.removeAll { omitted.contains(LampExactID($0.id)) }
        move.finalMode = finalMode
        move.withheldLedger = withheldLedger
        progress.phase = .verifying
        let (report, fingerprint) = try await LampSyncScratchFile.with { file in
            try await move.compare(scan, exporter: .forPass(in: database),
                                   folder: file.deletingLastPathComponent(), snapshot: snapshot)
        }
        try hook(.checked)
        let total = report.total
        let tokenOnly = finalMode && total.differences.keys.allSatisfy { $0 == .notKept }
            && total.differingColumns == ["record_change_tag"]
        changed = changed || tokenOnly
        guard total.differences.isEmpty || tokenOnly else {
            try await discard()
            let failure = report.modules.first { $0.result.firstPictureMismatch != nil }
                ?? report.modules.first { !$0.result.differences.isEmpty }
            let message = "Library conversion \(kind.rawValue) blocked: \(total.fields(for: kind))\(total.columns)"
            progress.queue(.init(publicText: message, moduleID: failure?.id, path: failure?.result.firstPictureMismatch),
                           to: logBlocker)
            throw Pause(reason: "comparison", moduleID: failure?.id)
        }
        if kind == .devotional, let server, let records = inputs.records {
            try move.keepPublishedPictures(server, records: records)
        }
        finishedPreparation = true
        prepared(kind, since: preparing, modules: paths.count, staged: paths.count, progress: progress)
        if !readOnly.isEmpty { try await phone.load() }
        try hook(.beforeFlip)
        try Task.checkCancellation()
        try claim(kind, paths: paths, source: source, generation: generation, progress: progress) { db, records in
            try PersonalConversion.Snapshot(kind, in: db, finalMode: finalMode).verifyUnchanged(from: snapshot)
            guard try LampFileIdentity(regularFileAt: userData).place == stage.destination.place else {
                throw ClaimChange.userData
            }
            if let source, let records {
                for path in paths {
                    let before = inputs.records?.record(path, in: source)
                    let current = records.record(path, in: source)
                    guard finalMode || current?.pendingRevision == nil, (current == nil) == (before == nil),
                          LampExactID.same(recordedRevision(current), recordedRevision(before))
                    else { throw ClaimChange.record }
                }
            }
            guard try move.libraryFingerprint(kind) == fingerprint else { throw ClaimChange.library }
            try verifyExports(exports, in: db, source: source, records: records)
            try remember(exports, kind: kind, changed: changed, source: source, in: db)
            for (id, path) in fetchedIDs {
                guard let fetched = move.fetchedModules[LampExactID(id)],
                      try LampFileIdentity(regularFileAt: fetched.archive) == fetched.identity else {
                    throw ClaimChange.library
                }
                try rebase(path, digest: fetched.digest, in: db)
            }
        }
    }

    private func saveBackup(_ folder: URL, kind: ModuleType) throws {
        let fm = FileManager.default
        let parent = try database.setAsideParent()
        // UTC timestamps sort in creation order. A repeated failed compare
        // needs another backup only if an input or the last copy changed.
        let prefix = "Before moving \(kind.rawValue) "
        let temporaryPrefix = ".lamp-conversion-backup-"
        let entries = try fm.contentsOfDirectory(at: parent, includingPropertiesForKeys: [.isDirectoryKey])
        for entry in entries where entry.lastPathComponent.hasPrefix(temporaryPrefix) {
            if try entry.resourceValues(forKeys: [.isDirectoryKey]).isDirectory == true {
                try fm.removeItem(at: entry)
            }
        }
        let newest = entries.filter {
            $0.lastPathComponent.hasPrefix(prefix) && (try? $0.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) == true
        }.max { $0.lastPathComponent < $1.lastPathComponent }
        if let newest, fm.contentsEqual(atPath: folder.path, andPath: newest.path) { return }
        let format = ISO8601DateFormatter()
        format.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        let stamp = format.string(from: Date()).replacingOccurrences(of: ":", with: "-")
        let name = prefix + stamp
        let target = parent.appendingPathComponent(name, isDirectory: true)
        // Keep private inputs for comparison even if someone opens or
        // replaces a backup in Files. Never overwrite an earlier attempt.
        let temporary = parent.appendingPathComponent(temporaryPrefix + UUID().uuidString, isDirectory: true)
        do {
            try copyBackup(folder, temporary)
            try fm.moveItem(at: temporary, to: target)
        } catch {
            try? fm.removeItem(at: temporary)
            throw error
        }
    }

    // Only the date of the name can come from a server. A missing date,
    // failed listing or failed fetch leaves the editable record undated.
    private func renameTimes(
        _ scan: PersonalConversionPreflight.Report, paths: [String], server: Server, records: LampSyncFileRecords,
        exported: PersonalConversion.Records
    ) async throws -> [LampExactID: Int64] {
        let candidates = zip(scan.modules, paths).filter { $0.0.role == .editable }
        guard !candidates.isEmpty else { return [:] }
        let folder = scan.kind.libraryFolder + "/"
        let deadline = makeDeadline(from: clock(), after: .seconds(60))
        let listing: [LampSyncRemoteEntry]
        do {
            listing = try await deadline.remote { try await server.storage.list(directory: folder) } ?? []
        } catch {
            try checkCancellation(error)
            return [:]
        }
        var times: [LampExactID: Int64] = [:]
        for (module, path) in candidates {
            try Task.checkCancellation()
            guard let local = exported[LampExactID(module.id)],
                  let revision = recordedRevision(records.record(path, in: server.source)),
                  let file = listing.first(where: { !$0.isDirectory && LampExactID.same(folder + $0.name, path) }),
                  LampSyncConditionalWrite.namesSameRevision(file.revision ?? server.manifest.entry(at: path)?.revision, revision)
            else { continue }
            do {
                times[LampExactID(module.id)] = try await LampSyncScratchFile.with { scratch -> Int64? in
                    let archive = scratch.appendingPathExtension("lamp")
                    guard let body = try await deadline.remote({ try await server.storage.read(path: path, into: archive) }),
                          LampSyncConditionalWrite.namesSameRevision(body.revision, revision) else { return nil }
                    try LampZlib.decompress(fileAt: archive, to: scratch, maximumBytes: LampZlib.largestModule)
                    let meta = try LampPortableModuleInspector.inspect(databaseAt: scratch)
                    guard meta.kind == scan.kind, LampExactID.same(meta.id, module.id) else { return nil }
                    var config = Configuration()
                    config.readonly = true
                    let queue = try DatabaseQueue(path: scratch.path, configuration: config)
                    return try await queue.read { db in
                        // Match the actual export (including its default version).
                        // IS distinguishes an absent field from an empty string.
                        try Int64.fetchOne(db, sql: """
                            SELECT renamed_at FROM module_meta WHERE id = ? AND typeof(renamed_at) = 'integer'
                              AND name COLLATE BINARY IS ? AND description COLLATE BINARY IS ?
                              AND author COLLATE BINARY IS ? AND version COLLATE BINARY IS ?
                            """, arguments: [module.id, local.name, local.description, local.author, local.version])
                    }
                }
            } catch {
                try checkCancellation(error)
            }
        }
        return times
    }
}

private extension LibraryConversion {
    typealias Selection = ConversionInventory.Selection

    struct Export: Codable {
        let selection: Selection
        let stamp: Selection.Stamp
        let name: String
        let folder: String
        let digest: String
        let path: String?
        let revision: String?
        let agreement: String?
        let rebuilt: Bool
        let editableBook: Bool?
    }

    func directory(_ url: URL, create: Bool = false) throws {
        if create { try FileManager.default.createDirectory(at: url, withIntermediateDirectories: false) }
        let values = try url.resourceValues(forKeys: [.isDirectoryKey, .isSymbolicLinkKey])
        guard values.isDirectory == true, values.isSymbolicLink != true else { throw Failure.changed }
    }

    func exportParent(_ kind: ModuleType) throws -> URL {
        var url = try database.setAsideParent()
        try directory(url)
        for part in ["Not moved", kind.rawValue] {
            url.appendPathComponent(part, isDirectory: true)
            try directory(url, create: !FileManager.default.fileExists(atPath: url.path))
        }
        return url
    }

    // Check every file, including pictures, without following links supplied
    // through Files. Frame the names so different trees cannot hash alike.
    func treeDigest(_ folder: URL) throws -> String {
        try directory(folder)
        let children = try FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil)
        var parts = [String]()
        for child in children.sorted(by: { $0.path.utf8.lexicographicallyPrecedes($1.path.utf8) }) {
            try Task.checkCancellation()
            let values = try child.resourceValues(forKeys: [.isDirectoryKey, .isSymbolicLinkKey])
            guard values.isSymbolicLink != true else { throw Failure.changed }
            parts.append(child.lastPathComponent)
            if values.isDirectory == true {
                parts.append("d" + (try treeDigest(child)))
            } else {
                _ = try LampFileIdentity(regularFileAt: child)
                parts.append("f" + (try fileDigest(child)))
            }
        }
        return LibrarySyncPass.digest(try JSONEncoder().encode(parts))
    }

    func pictureSource(_ selection: Selection) throws -> URL? {
        guard let url = selection.pictures(in: database.documentsURL) else { return nil }
        var cursor = url
        var chain = [URL]()
        let root = database.documentsURL.standardizedFileURL.path
        while cursor.standardizedFileURL.path != root {
            guard cursor.path != "/", chain.count < 4 else { throw Failure.changed }
            chain.append(cursor)
            cursor.deleteLastPathComponent()
        }
        for directoryURL in chain.reversed() {
            do { try directory(directoryURL) }
            catch CocoaError.fileReadNoSuchFile { return nil }
            catch CocoaError.fileNoSuchFile { return nil }
        }
        return url
    }

    // A rebuilt archive is never installed on the way to Files. For personal
    // modules keep the exact rows too, since the portable writer normalizes
    // fields and has no place for pending conflicts or ledger entries.
    private func export(
        _ selection: Selection, path: String?, server: Server?, records: LampSyncFileRecords?,
        editableBook: Bool = false, rebuilt: URL? = nil,
        expected: Selection.Stamp? = nil, note: inout Note
    ) throws -> Export {
        try Task.checkCancellation()
        let kind = selection.kind
        var selection = selection
        let (stamp, name) = try database.read { db in
            try selection.resolveVerse(in: db)
            return (try selection.stamp(in: db), try selection.name(in: db))
        }
        guard expected == nil || expected == stamp, stamp.counts.values.contains(where: { $0 > 0 }) else { throw Failure.changed }
        let parent = try exportParent(kind)
        let fm = FileManager.default
        let agreement = (server?.source ?? offlineSource).flatMap { source in
            path.flatMap { records?.record($0, in: source)?.effectiveRevision }
        }
        let member = path.flatMap { server?.manifest.entry(at: $0) }
        func publish(_ destination: URL, digest: String) throws -> Export {
            let receipt = Export(selection: selection, stamp: stamp, name: name, folder: destination.lastPathComponent,
                                 digest: digest, path: path, revision: editableBook ? nil : member?.revision ?? agreement,
                                 agreement: agreement, rebuilt: rebuilt != nil, editableBook: editableBook ? true : nil)
            if note.exports == nil { note.exports = [:] }
            note.exports?[kind.rawValue]?.removeAll { $0.folder == receipt.folder }
            note.exports?[kind.rawValue, default: []].append(receipt)
            try save(note)
            return receipt
        }
        if let cached = note.exports?[kind.rawValue]?.last(where: {
            $0.stamp == stamp && $0.rebuilt == (rebuilt != nil) && Selection.component($0.folder)
                && LampExactID.same($0.selection.id, selection.id)
                && LampExactID.same($0.selection.item, selection.item)
                && LampExactID.same($0.selection.conflict, selection.conflict)
        }) {
            let folder = parent.appendingPathComponent(cached.folder)
            if (try? treeDigest(folder)) == cached.digest, try picturesMatch(selection, folder: folder) {
                return try publish(folder, digest: cached.digest)
            }
        }
        let scratch = parent.appendingPathComponent("." + UUID().uuidString, isDirectory: true)
        try directory(scratch, create: true)
        defer { try? fm.removeItem(at: scratch) }
        let id = selection.item ?? selection.conflict ?? selection.id
        let safe = Selection.component(id) && id.utf8.count <= 175 && !id.hasPrefix(".")
            ? id : "Item-" + LibrarySyncPass.digest(Data(id.utf8))
        let archive = scratch.appendingPathComponent(safe + ".lamp")
        if let rebuilt {
            try LampZlib.compress(fileAt: rebuilt, to: archive)
            guard try LampZlib.sha256OfDecompressed(fileAt: archive, maximumBytes: LampZlib.largestModule) == fileDigest(rebuilt)
            else { throw Failure.counts }
            try PersonalConversion(database: database, library: library).readOnly(rebuilt) { db in
                for shape in LampModuleCompiledSchema.tables(for: kind) {
                    guard let table = CompiledModuleLanding.table(shape.table, of: kind)?.destination,
                          let count = stamp.counts[table], try db.tableExists(shape.table) else { continue }
                    guard try Int.fetchOne(db, sql: "SELECT COUNT(*) FROM \(shape.table.quotedDatabaseIdentifier)") == count
                    else { throw Failure.counts }
                }
            }
        } else {
            try selection.copy(from: database.fileURL, to: scratch.appendingPathComponent("Rows.sqlite"), expected: stamp)
            if selection.whole, kind == .notes || kind == .devotional {
                guard var module = try database.read({ try Module.fetchOne($0,
                    sql: "SELECT * FROM modules WHERE id = CAST(? AS TEXT)", arguments: [Data(selection.id.utf8)]) }),
                    module.type == kind else { throw Failure.changed }
                module.id = selection.id
                let writer = ModuleSyncManager.forPass(in: database)
                let data = try kind == .notes ? writer.exportNoteModuleToSQLite(module) : writer.exportDevotionalModuleToSQLite(module)
                try data.write(to: archive)
                guard try fileDigest(archive) == LampSyncContentRevision.digest(for: data) else { throw Failure.counts }
            }
        }
        if let pictures = try pictureSource(selection) {
            let digest = try treeDigest(pictures)
            let copy = scratch.appendingPathComponent("Pictures", isDirectory: true)
            try fm.copyItem(at: pictures, to: copy)
            guard try treeDigest(copy) == digest else { throw Failure.counts }
        }
        try Task.checkCancellation()
        let digest = try treeDigest(scratch)
        // A crash can also fall between the atomic rename and saving the note.
        let prefix = safe + " "
        let siblings = try fm.contentsOfDirectory(at: parent, includingPropertiesForKeys: nil)
        let destination: URL
        if let existing = siblings.first(where: {
            $0.lastPathComponent.utf8.starts(with: prefix.utf8) && (try? treeDigest($0)) == digest
        }) {
            destination = existing
        } else {
            let format = ISO8601DateFormatter()
            format.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
            let stamp = format.string(from: Date()).replacingOccurrences(of: ":", with: "-")
            destination = parent.appendingPathComponent(prefix + stamp, isDirectory: true)
            try fm.moveItem(at: scratch, to: destination)
        }
        return try publish(destination, digest: digest)
    }

    func picturesMatch(_ selection: Selection, folder: URL) throws -> Bool {
        let pictures = folder.appendingPathComponent("Pictures")
        guard let original = try pictureSource(selection) else {
            return !FileManager.default.fileExists(atPath: pictures.path)
        }
        guard FileManager.default.fileExists(atPath: pictures.path) else { return false }
        return try treeDigest(original) == treeDigest(pictures)
    }

    func verifyExports(_ exports: [Export], in db: Database, source: String?, records: LampSyncFileRecords?) throws {
        for copy in exports {
            let folder = try exportParent(copy.selection.kind).appendingPathComponent(copy.folder)
            guard try copy.selection.stamp(in: db) == copy.stamp, try treeDigest(folder) == copy.digest else {
                throw Failure.changed
            }
            guard try picturesMatch(copy.selection, folder: folder) else { throw Failure.changed }
            if let source, let path = copy.path {
                guard LampExactID.same(records?.record(path, in: source)?.effectiveRevision, copy.agreement)
                else { throw ClaimChange.record }
            }
        }
    }

    func remember(_ exports: [Export], kind: ModuleType, changed: Bool, source: String?, in db: Database) throws {
        guard finalMode else { return }
        guard let defaults = exceptionDefaults else { throw Failure.incomplete }
        guard !exports.isEmpty || changed else { return }
        var state = try LibraryExceptions.load(defaults)
        if changed { state.changed.insert(kind) }
        for copy in exports {
            if !state.items.contains(where: { $0.kind == kind && $0.folder == copy.folder }) {
                state.items.append(.init(name: copy.name, kind: kind, folder: copy.folder, path: copy.path, source: source))
            }
            guard copy.selection.whole, let path = copy.path ?? (try? LampSyncFolderLayout.modulePath(
                kind: .init(kind), moduleID: copy.selection.id
            )) else { continue }
            // An offline backup has no server verdict. A frozen removal
            // must still not delete that path, even under its old spelling.
            let legacy = LampSyncFolderLayout.formatThreePath(ofFormatFour: path)
            let queued = try String.fetchAll(db, sql: """
                SELECT source FROM sync_pending_manifest_changes WHERE path IN (?, ?)
                """, arguments: [path, legacy])
            for endpoint in queued {
                state.protectRemoval(source: endpoint, path: path)
            }
            guard copy.path != nil else { continue }
            func withhold(_ endpoint: String, _ revision: String?) {
                guard revision != nil || copy.editableBook == true else { return }
                state.withheld.insert(.init(source: endpoint, path: path, revision: copy.editableBook == true ? nil : revision))
            }
            if let source { withhold(source, copy.revision) }
            // A revision from Devotionals/ does not identify the Writing/ file.
            let rows = try Row.fetchAll(db, sql: """
                SELECT source, COALESCE(pending_revision, last_revision) AS revision, 0 AS queued
                FROM sync_file_records WHERE path = ?
                UNION ALL SELECT source, revision, 1 FROM sync_pending_manifest_changes
                WHERE path = ? ORDER BY queued
                """, arguments: [path, path])
            var seen = Set<LampExactID>()
            if let source { seen.insert(LampExactID(source)) }
            for row in rows {
                let other: String = row["source"]
                guard seen.insert(LampExactID(other)).inserted else { continue }
                withhold(other, row["revision"])
            }
        }
        let data = try JSONEncoder().encode(state)
        var journal = try load(recovering: true)
        journal.publication = try Publication(kind: kind, owner: LampFileIdentity(regularFileAt: database.fileURL), data: data)
        try save(journal)
        db.afterNextTransaction(onCommit: { _ in defaults.set(data, forKey: LibraryExceptions.key) })
    }
}

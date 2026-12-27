import Foundation
import LampCore
import LampModuleKit
import SwiftUI
import os

/// Pinned by the first editor per database generation. Fixtures have their own
/// database and roots, so they never touch the app's files.
struct PhoneRoots {
    let documents: URL
    let library: URL?

    var documentStore: LampWritingDocumentStore {
        if let library {
            return LampWritingDocumentStore(rootURL: LampWritingWorkspace.root(libraryRootURL: library))
        }
        return LibrarySyncPass.documentStore(in: documents)
    }

    var reviewStore: LampWritingReviewStore { LampWritingReviewStore(rootURL: library ?? documents) }

    func pictures(_ id: String, kind: LampBookMediaFiles.Kind, among ids: [String]) -> LampBookMediaFiles.Folders {
        if let library {
            return LampBookMediaFiles.libraryFolders(
                libraryRootURL: library, moduleID: id, kind: kind, otherModulesOfKind: ids
            )
        }
        return LampBookMediaFiles.cacheFolders(
            cacheRootURL: documents.appendingPathComponent("ModuleMediaCache"),
            moduleID: id, kind: kind, otherModulesOfKind: ids
        )
    }
}

// MARK: - Open files

/// The writings and chapters of notes something here can still save files
/// for. A pass leaves their folders alone, even with their rows deleted.
enum OpenFiles {
    struct Held: Sendable {
        var writings: Set<String> = []
        /// Verse references divided by 1,000.
        var chapters: Set<Int> = []
    }
    typealias Read = @MainActor @Sendable () -> Held

    private static let holds = OSAllocatedUnfairLock(initialState: [UUID: Read]())

    /// Ends when told to, or with its last owner. A view owns one through
    /// `holdsOpenFiles`. Work that can outlast its view takes its own before
    /// it starts, and ends it however it finishes.
    final class Hold: ObservableObject, Sendable {
        private let key = UUID()

        /// Read on every ask, as an open view moves between chapters or a
        /// recovery gives a writing a new ID.
        init(_ held: @escaping Read) {
            OpenFiles.holds.withLock { $0[key] = held }
        }

        convenience init(writing id: String) { self.init(writings: [id]) }

        convenience init(writings ids: Set<String>) {
            self.init { Held(writings: ids) }
        }

        convenience init(notes scope: NotesScope) {
            self.init { Held(chapters: [scope.chapterKey]) }
        }

        func end() {
            // Freed outside the lock. What the closure kept alive can own
            // another hold, which ends as it goes.
            let read = OpenFiles.holds.withLock { $0.removeValue(forKey: key) }
            withExtendedLifetime(read) {}
        }

        deinit { end() }
    }

    @MainActor private static var held: [Held] {
        holds.withLock { Array($0.values) }.map { $0() }
    }

    @MainActor static var writings: Set<String> {
        held.reduce(into: []) { $0.formUnion($1.writings) }
    }

    @MainActor static var notes: LampSyncOpenNotes {
        LampSyncOpenNotes(chapters: held.reduce(into: []) { $0.formUnion($1.chapters) })
    }
}

/// Apart from the state of the view it is for. The editor's page keeps that
/// view's callbacks, and would keep a hold among its state after it closed.
private struct OpenFilesHold: ViewModifier {
    @StateObject private var hold: OpenFiles.Hold
    private let opening: OpenFiles.Hold?

    init(after opening: OpenFiles.Hold?, _ held: @escaping OpenFiles.Read) {
        self.opening = opening
        _hold = StateObject(wrappedValue: OpenFiles.Hold(held))
    }

    func body(content: Content) -> some View {
        // SwiftUI never runs a body that only returns its content, and would
        // never make the hold.
        let hold = hold
        content.onAppear { withExtendedLifetime(hold) { opening?.end() } }
    }
}

extension View {
    /// Holds the files `held` names for as long as this view exists, shown
    /// or covered. It takes over from `opening`, the hold they were read under.
    func holdsOpenFiles(after opening: OpenFiles.Hold? = nil, _ held: @escaping OpenFiles.Read) -> some View {
        modifier(OpenFilesHold(after: opening, held))
    }
}

// MARK: - Claimed pass diagnostics

struct ClaimedPassTally: Codable {
    static let key = "LibrarySync.claimedPasses.v1"
    private static let lineLimit = 1024

    struct Entry: Codable {
        let time: Date
        let line: String
    }

    enum Outcome: String, Codable { case ok, failed }

    struct Cause: Codable, Equatable {
        let domain: String
        let code: Int

        init(_ error: Error) {
            let cause = error as NSError
            domain = cause.domain
            code = cause.code
        }
    }

    let since: Date
    var passes = 0
    var succeeded = 0
    var moved = 0
    var cancelled = 0
    var lastOutcome: Outcome?
    var lastAt: Date?
    var quiet = 0
    var sent = 0
    var broughtDown = 0
    var deletedHere = 0
    /// The notes, writings and highlights passes removed because another
    /// device deleted them, beyond the paths in `deletedHere`.
    var removedItems = 0
    var deletionsSent = 0
    // Tripwire counts come only from passes that produced a report.
    var fetchedAgain = 0
    var notCarriedOut = 0
    var failed = 0
    var recent: [Entry] = []
    var fingerprint: Data?
    var tablesChanged = false
    var claimsRestored = false
    var markerRepaired = false
    var markerRepairFailed = false
    var recordsUnreadable = false
    var recordsUnreadableCause: Cause?

    // Gate C also needs a successful last pass and independent safety checks.
    var hasEnoughPassesForGateC: Bool { succeeded >= 50 }

    /// What has gone wrong since the claim. Nothing takes one back.
    var flags: [String] {
        var flags: [String] = []
        if tablesChanged { flags.append("tablesChanged") }
        if claimsRestored { flags.append("claimsRestored") }
        if markerRepaired { flags.append("markerRepaired") }
        if markerRepairFailed { flags.append("markerRepairFailed") }
        if recordsUnreadable { flags.append("recordsUnreadable") }
        return flags
    }

    init(since: Date) { self.since = since }

    // Older tallies cannot prove how many successes moved files. Start new counters
    // at zero. A downgrade can discard unknown fields when the old build writes.
    init(from decoder: Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        since = try values.decode(Date.self, forKey: .since)
        passes = try values.decodeIfPresent(Int.self, forKey: .passes) ?? 0
        succeeded = try values.decodeIfPresent(Int.self, forKey: .succeeded) ?? 0
        moved = try values.decodeIfPresent(Int.self, forKey: .moved) ?? 0
        cancelled = try values.decodeIfPresent(Int.self, forKey: .cancelled) ?? 0
        lastOutcome = try values.decodeIfPresent(Outcome.self, forKey: .lastOutcome)
        lastAt = try values.decodeIfPresent(Date.self, forKey: .lastAt)
        quiet = try values.decodeIfPresent(Int.self, forKey: .quiet) ?? 0
        sent = try values.decodeIfPresent(Int.self, forKey: .sent) ?? 0
        broughtDown = try values.decodeIfPresent(Int.self, forKey: .broughtDown) ?? 0
        deletedHere = try values.decodeIfPresent(Int.self, forKey: .deletedHere) ?? 0
        removedItems = try values.decodeIfPresent(Int.self, forKey: .removedItems) ?? 0
        deletionsSent = try values.decodeIfPresent(Int.self, forKey: .deletionsSent) ?? 0
        fetchedAgain = try values.decodeIfPresent(Int.self, forKey: .fetchedAgain) ?? 0
        notCarriedOut = try values.decodeIfPresent(Int.self, forKey: .notCarriedOut) ?? 0
        failed = try values.decodeIfPresent(Int.self, forKey: .failed) ?? 0
        let entries = try values.decodeIfPresent([Entry].self, forKey: .recent) ?? []
        recent = entries.suffix(20).map { Entry(time: $0.time, line: Self.clipped($0.line, to: Self.lineLimit)) }
        fingerprint = try values.decodeIfPresent(Data.self, forKey: .fingerprint)
        tablesChanged = try values.decodeIfPresent(Bool.self, forKey: .tablesChanged) ?? false
        claimsRestored = try values.decodeIfPresent(Bool.self, forKey: .claimsRestored) ?? false
        markerRepaired = try values.decodeIfPresent(Bool.self, forKey: .markerRepaired) ?? false
        markerRepairFailed = try values.decodeIfPresent(Bool.self, forKey: .markerRepairFailed) ?? false
        recordsUnreadable = try values.decodeIfPresent(Bool.self, forKey: .recordsUnreadable) ?? false
        recordsUnreadableCause = try values.decodeIfPresent(Cause.self, forKey: .recordsUnreadableCause)
    }

    private mutating func markUnreadable(_ cause: Cause) {
        recordsUnreadable = true
        if recordsUnreadableCause == nil { recordsUnreadableCause = cause }
    }

    // A report can precede a throw while finishing settings or mirroring decks.
    @MainActor final class Attempt {
        var report: LibrarySyncPass.Report?
        var recordsError: Cause?

        func finish(_ pass: LibrarySyncPass, error: Error? = nil) async {
            // The system can cancel a request while this task runs on. A completed pass
            // or an incomplete pass with transfer failures keeps its own result.
            let cancelled = error.map(LibrarySyncPass.isEnded) ?? false
            let claimLost = !pass.database.isSyncClaimed || (error == nil && report == nil)
            await record(defaults: pass.defaults, report: report, recordsError: recordsError,
                         failure: claimLost ? "claimLost" : error?.localizedDescription,
                         cancelled: cancelled && !claimLost)
        }
    }

    private static func clipped(_ text: String, to limit: Int) -> String {
        guard text.utf8.count > limit else { return text }
        var prefix = ""
        for scalar in text.unicodeScalars {
            guard prefix.utf8.count + scalar.utf8.count <= limit - 3 else { break }
            prefix.unicodeScalars.append(scalar)
        }
        return prefix + "…"
    }

    // Reserve room for every category and the failure before dividing the
    // remaining bytes among paths, so one long name cannot hide later counts.
    private static func storedLine(_ report: LibrarySyncPass.Report?, failure: String?) -> String {
        let groups = report?.categories ?? []
        let reason = failure.map { clipped("failed: " + $0, to: 256) }
        func line(pathLimit: Int) -> String {
            var parts = groups.map { label, paths in
                let names = paths.prefix(3).map { clipped($0, to: pathLimit) }.joined(separator: ", ")
                let more = paths.count > 3 ? ", +\(paths.count - 3) more" : ""
                return "\(label) \(paths.count): \(names)\(more)"
            }
            if let reason { parts.append(reason) }
            return parts.joined(separator: "; ")
        }
        let samples = groups.reduce(0) { $0 + min(3, $1.1.count) }
        guard samples > 0 else { return reason ?? "nothing to do" }
        let summary = line(pathLimit: lineLimit)
        if summary.utf8.count <= lineLimit { return summary }
        let minimum = line(pathLimit: 3).utf8.count
        return line(pathLimit: 3 + (lineLimit - minimum) / samples)
    }

    @concurrent private static func record(
        defaults: UserDefaults, report: LibrarySyncPass.Report?, recordsError: Cause?,
        failure: String?, cancelled: Bool
    ) async {
        let full = [report?.line, failure.map { "failed: " + $0 }].compactMap { $0 }.joined(separator: "; ")
        libraryPassLogger.log("Library sync: \(full, privacy: .private)")
        let moved = report?.movedFiles == true
        let quiet = failure == nil && report?.isQuiet == true
        let line = quiet || cancelled ? nil : storedLine(report, failure: failure)
        save(defaults) { tally in
            if let recordsError { tally.markUnreadable(recordsError) }
            if let report {
                tally.fetchedAgain += report.fetchedAgain.count
                tally.notCarriedOut += report.deletionsNotCarriedOut.count
                // Told by one report only, so counted even where the pass
                // was cancelled after it.
                tally.removedItems += report.removedItems.count + report.removedItemsEarlier.count
            }
            if cancelled {
                tally.cancelled += 1
                return
            }
            let time = Date()
            tally.passes += 1
            tally.lastAt = time
            if failure == nil {
                tally.lastOutcome = .ok
                tally.succeeded += 1
                if quiet { tally.quiet += 1 }
                if moved { tally.moved += 1 }
            } else {
                tally.lastOutcome = .failed
                tally.failed += 1
            }
            if let report {
                tally.sent += report.sent.count
                tally.broughtDown += report.broughtDown.count
                tally.deletedHere += report.deletedHere.count
                tally.deletionsSent += report.deletionsSent.count
            }
            if let line, moved || failure != nil || tally.recent.last?.line != line {
                tally.recent.append(Entry(time: time, line: line))
                if tally.recent.count > 20 { tally.recent.removeFirst() }
            }
        }
    }

    // Open can repair claims while a launch or a pass is recording evidence.
    private static let lock = NSLock()
    private static let unreadable = LibraryConversionPreflight.LogLine(publicText: "LIBRARY SOAK sync tally=unreadable")

    private static func load(_ defaults: UserDefaults) throws -> Self {
        guard let value = defaults.object(forKey: key) else { return Self(since: Date()) }
        guard let data = value as? Data else { throw CocoaError(.coderReadCorrupt) }
        return try JSONDecoder().decode(Self.self, from: data)
    }

    private static func update(_ defaults: UserDefaults, change: (inout Self) -> Void) throws -> Self {
        try lock.withLock {
            var tally = try load(defaults)
            change(&tally)
            defaults.set(try JSONEncoder().encode(tally), forKey: key)
            return tally
        }
    }

    private static func save(_ defaults: UserDefaults, change: (inout Self) -> Void) {
        do {
            _ = try update(defaults, change: change)
        } catch {
            unreadable.write(level: .error)
        }
    }

    static func stored(in defaults: UserDefaults) throws -> Self {
        try lock.withLock { try load(defaults) }
    }

    static func recordRepair(_ flag: WritableKeyPath<Self, Bool>, defaults: UserDefaults?) {
        guard let defaults else { return }
        save(defaults) { $0[keyPath: flag] = true }
    }

    @concurrent static func atClaim(_ database: ModuleDatabase, defaults: UserDefaults) async {
        do {
            guard try lock.withLock({ try load(defaults).fingerprint == nil }) else { return }
            _ = try await checkTables(database, defaults: defaults, probe: {})
        } catch {
            unreadable.write(level: .error)
        }
    }

    @concurrent private static func checkTables(
        _ database: ModuleDatabase, defaults: UserDefaults, probe: @Sendable () -> Void
    ) async throws -> String {
        // Nothing opens the file to write now, so nothing can have changed it.
        guard !database.isRetired else {
            return try lock.withLock { try load(defaults) }.publicLine(tables: "retired")
        }
        let current = Result { try database.frozenTablesFingerprint(probe: probe) }
        let tally = try update(defaults) { tally in
            switch current {
            case .success(let digest):
                if let first = tally.fingerprint {
                    if first != digest { tally.tablesChanged = true }
                } else {
                    tally.fingerprint = digest
                }
            case .failure(let error):
                tally.markUnreadable(Cause(error))
            }
        }
        let tables: String
        if case .failure = current { tables = "unreadable" }
        else { tables = tally.tablesChanged ? "changed" : "unchanged" }
        return tally.publicLine(tables: tables)
    }

    @MainActor static func atLaunch(
        _ database: ModuleDatabase, defaults: UserDefaults = .standard,
        probe: @Sendable () -> Void = {},
        log: (LibraryConversionPreflight.LogLine) -> Void = { $0.write() }
    ) async {
        guard database.isSyncClaimed else { return }
        do {
            let line = try await checkTables(database, defaults: defaults, probe: probe)
            log(.init(publicText: line))
        } catch {
            log(unreadable)
        }
    }

    private func publicLine(tables: String) -> String {
        "LIBRARY SOAK sync passes=\(passes) succeeded=\(succeeded) moved=\(moved) cancelled=\(cancelled)"
            + " last=\(lastOutcome?.rawValue ?? "none") quiet=\(quiet) sent=\(sent) down=\(broughtDown)"
            + " deletedHere=\(deletedHere) removedItems=\(removedItems)"
            + " deletionsSent=\(deletionsSent) fetchedAgain=\(fetchedAgain) notCarriedOut=\(notCarriedOut) failed=\(failed) tables=\(tables)"
            + " flags=\(flags.isEmpty ? "none" : flags.joined(separator: ","))"
    }
}

enum MoveProgress: Equatable {
    case due
    case resting(until: ContinuousClock.Instant, pause: LibraryConversion.Pause, name: String?, streak: Int, retry: Bool)
    case needsRelaunch

    var streak: Int {
        switch self {
        case .due, .needsRelaunch: 0
        case .resting(_, _, _, let count, _): count
        }
    }

    func isDue(at now: ContinuousClock.Instant) -> Bool {
        switch self {
        case .due: true
        case .resting(let until, _, _, _, _): now >= until
        case .needsRelaunch: false
        }
    }

    static func settle(
        _ outcome: LibrarySyncPass.Outcome, claimed: Bool, advanced: Bool, pinned: Bool,
        from previous: Self, started: ContinuousClock.Instant, earliest: ContinuousClock.Instant?,
        now: ContinuousClock.Instant, name: String?
    ) -> Self? {
        if claimed {
            guard case .moving(let pause) = outcome, pause?.reason == missingBundle else { return nil }
        }
        // The last kind can commit while an editor holds the roots. No further pass can move them.
        if pinned && !claimed { return .needsRelaunch }
        if advanced && !claimed { return .due }
        let pause: LibraryConversion.Pause
        switch outcome {
        case .moving(let reason): pause = reason ?? .failed
        case .notMigrated, .phoneLibrary, .synced: pause = .failed
        }
        // A forced pass can update the reason without moving the deadline.
        let due = previous.isDue(at: started)
        if !due, case .resting(let until, _, _, let streak, let retry) = previous {
            return .resting(until: until, pause: pause, name: name, streak: streak, retry: retry)
        }
        let streak = previous.streak
        let step = streak == 0 ? 0 : min(3600, 60 << min(streak - 1, 6))
        let until = min(now + .seconds(3600), max(earliest ?? now, now + .seconds(step)))
        return .resting(until: until, pause: pause, name: name, streak: due ? streak + 1 : streak, retry: until >= now + .seconds(60))
    }

    /// The library's bundle isn't where this device last synced.
    static let missingBundle = "missingBundle"

    var awaitsBundle: Bool {
        if case .resting(_, let pause, _, _, _) = self { pause.reason == Self.missingBundle } else { false }
    }

    func notice(at now: ContinuousClock.Instant? = nil, date: Date = Date()) -> String? {
        switch self {
        case .due: return nil
        case .needsRelaunch:
            return "Close Lamp and open it again to finish moving your library. Sync is paused until then."
        case .resting(let until, let pause, let name, _, let retry):
            var message = "Lamp couldn’t finish moving your library"
            switch LibraryRecordsMove.Stop(rawValue: pause.reason) {
            case .disabled, .rootsInUse, .missingClaims, .switchPending, .changed, .noListing, .unplaceable:
                break
            case nil:
                if pause.reason == "lowSpace" {
                    message = "Not enough free space to finish moving your library"
                } else if pause.reason == "timeout" {
                    message = "The server took too long to answer"
                } else if pause.reason == Self.missingBundle {
                    let subject = name.map { "Sync for “\($0)”" } ?? "Sync"
                    message = "\(subject) is paused. Lamp will try again when the library settings are available on the server."
                } else if let name {
                    message = "Sync is paused because Lamp couldn’t move “\(name)” into the library."
                }
            }
            if retry, let now, until > now {
                let left = now.duration(to: until).components
                let target = date.addingTimeInterval(Double(left.seconds) + Double(left.attoseconds) / 1e18)
                let time = target.formatted(date: .omitted, time: .shortened)
                if !message.hasSuffix(".") { message += "." }
                message += " Lamp will try again at \(time), or tap Sync Now."
            }
            return message
        }
    }
}

extension SyncCoordinator {
    @discardableResult
    func attemptMove(
        _ job: LibraryConversion, source: String?, run: () async throws -> LibrarySyncPass.Outcome
    ) async rethrows -> LibrarySyncPass.Outcome {
        let store = job.database
        let wasClaimed = store.isSyncClaimed
        let previous = moveProgress ?? .due
        let started = job.clock()
        let endpoint = source.map(job.endpoint)
        let gate = store.conversionGate
        let before = gate.progress(at: endpoint, excluding: store.claimedKinds).advances
        func finish(_ result: LibrarySyncPass.Outcome) async {
            let claims = store.claimedKinds
            let progress = gate.progress(at: endpoint, excluding: claims)
            let name: String?
            if case .moving(let pause) = result, let id = pause?.moduleID {
                name = await Task.detached {
                    if let name = try? store.read({ try ConversionInventory.moduleName(id: id, in: $0) }) { return name }
                    return try? store.phone.installedModules().first { LampExactID.same($0.module.id, id) }?.module.name
                }.value
            } else { name = nil }
            guard store.isSyncClaimed || (!Task.isCancelled && LampExactID.same(source, moveSource.withLock { $0 })) else { return }
            let next = MoveProgress.settle(
                result, claimed: store.isSyncClaimed, advanced: progress.advances != before,
                pinned: source != nil && store.rootsResolved && claims.isSuperset(of: ModuleType.allCases),
                from: previous, started: started, earliest: progress.earliest, now: job.clock(), name: name
            )
            // A claim says nothing goes on waiting, whatever server it was made at.
            guard next == nil || LampExactID.same(source, moveSource.withLock({ $0 })) else { return }
            setMove(next, source: source)
        }
        if wasClaimed {
            // The pass can still have to wait for the library's bundle.
            let result = try await run()
            if case .moving = result { await finish(result) }
            return result
        }
        do {
            let result = try await run()
            await finish(result)
            return result
        } catch {
            if store.isSyncClaimed || !MoveProgress.interrupted(error) {
                await finish(.moving(.failure(error)))
            } else if case SyncError.alreadyRunning = error, !Task.isCancelled,
                      LampExactID.same(source, moveSource.withLock({ $0 })) {
                setMove(.due, source: source)
            }
            throw error
        }
    }
}

extension MoveProgress {
    static func interrupted(_ error: Error) -> Bool {
        if case SyncError.alreadyRunning = error { return true }
        return Task.isCancelled || error is CancellationError || (error as? URLError)?.code == .cancelled
    }
}

// MARK: - Running it

extension LibrarySyncPass {
    private static let revisionsKey = "LibrarySync.bundleRevisions.v1"
    private static var scheduled: Task<Void, Never>?
    /// A pass was asked for while one ran, which may have read before the
    /// change it's for: another follows it, however either was started.
    private static var passAgain = false

    #if DEBUG
    static func hasWaiter(for owner: AnyObject) -> Bool { gateWaiters[ObjectIdentifier(owner)] != nil }
    static func resetPassAgainForTesting() { passAgain = false }
    #endif

    /// Passes ended since launch, however they ended, and whether the one
    /// running has saved its records and cleared the changes it carried:
    /// what a wait on it watches. The records say what's unsent from there,
    /// before the pass's slower work after them; and a follow-up can start
    /// the moment one ends, `isSyncing` never seen false between them.
    private(set) static var passesEnded = 0
    private(set) static var runningPassSettled = false

    static func markPassSettled() { runningPassSettled = true }

    static func takeGate(_ modules: ModuleSyncManager) {
        modules.isSyncing = true
        runningPassSettled = false
    }

    /// Another pass once the one running ends.
    static func passAgainAfterThisOne() {
        passAgain = true
    }

    // A refresh that found the gate occupied waits for two completions,
    // including the launch conversion if that was holding it.
    static func releaseGate(_ modules: ModuleSyncManager, schedule: () -> Void) {
        modules.isSyncing = false
        resumeWaiters(for: modules)
        passesEnded += 1
        guard passAgain else { return }
        passAgain = false
        schedule()
    }

    /// The bundle revision this device last read or wrote at an endpoint, or
    /// nil while the endpoint still holds the archive.
    static func bundleRevision(for source: String, defaults: UserDefaults = .standard) -> String? {
        (defaults.dictionary(forKey: revisionsKey) as? [String: String])?[source]
    }

    static func remember(_ revision: String?, for source: String, defaults: UserDefaults = .standard) {
        var revisions = (defaults.dictionary(forKey: revisionsKey) as? [String: String]) ?? [:]
        revisions[source] = revision
        defaults.set(revisions, forKey: revisionsKey)
    }

    /// The server a deletion is recorded for. iCloud's stays known while its
    /// folder isn't there, so the deletion waits like any other made offline.
    @concurrent nonisolated static func activeSource(
        for storage: ModuleStorage?, defaults: UserDefaults = .standard
    ) async -> String? {
        guard let source = librarySource(for: storage),
              await bundleRevision(for: source, defaults: defaults) != nil else { return nil }
        return source
    }

    static func isInUse(at storage: any LibraryEndpoint) -> Bool {
        bundleRevision(for: storage.librarySource) != nil
    }

    /// The revision of the archive this device last imported, so that until
    /// the Mac migrates, finding out costs one HEAD rather than the library.
    private static func knownArchiveRevision() -> String? {
        guard let data = UserDefaults.standard.data(forKey: ModuleSyncManager.portableArchiveImportStateKey),
              let state = try? JSONDecoder().decode(
                ModuleSyncManager.PortableArchiveImportState.self, from: data
              ) else { return nil }
        return state.revision
    }

    typealias Run = @MainActor (any LibraryEndpoint, Bool, @escaping @MainActor () -> Void) async throws -> Outcome

    /// An unclaimed device finishes conversion first, which asks the endpoint
    /// nothing. An earlier library then waits for the Mac, or for consent to
    /// move a library kept only by this device.
    @discardableResult
    static func runIfMigrated(storage: any LibraryEndpoint, waiting: Bool = false,
                              begin: @escaping @MainActor () -> Void = {}) async throws -> Outcome {
        try await atActiveEndpoint(storage, modules: .shared, checks: .shared, waiting: waiting, ready: {
            // A one-time search index rebuild may be running on its own
            // connection, and this pass writes the content it indexes. The
            // search text it fills in is also part of what a conversion
            // checks is unchanged.
            await SearchIndexMaintenance.waitUntilFinished()
        }, schedule: { schedule(on: storage, after: 0) }) {
            begin()
            let pass = LibrarySyncPass(storage: storage, source: storage.librarySource)
            // Only WebDAV ever held the archive; a folder library has none.
            let archiveRevision = storage is WebDAVModuleStorage && !isInUse(at: storage)
                ? knownArchiveRevision() : nil
            return try await pass.runIfMigrated(conversion: .live, knownArchiveRevision: archiveRevision)
        }
    }

    /// Runs a pass inside the gate, at a library still in use. Waiting for
    /// the search index or the gate can outlast a whole switch, and a pass
    /// at the library just left would bring back what a wipe erased. It ends
    /// where a change of server has begun that ends one running (`endPass`).
    static func atActiveEndpoint<Result>(
        _ storage: any LibraryEndpoint, modules: ModuleSyncManager, checks: SyncCoordinator, waiting: Bool = false,
        ready: () async -> Void, schedule: () -> Void, run: @escaping @MainActor () async throws -> Result
    ) async throws -> Result {
        await ready()
        return try await withPassGate(modules, waiting: waiting, schedule: schedule) {
            if waiting || !modules.database.isSyncClaimed { try Task.checkCancellation() }
            guard isActiveLibraryEndpoint(storage, checks: checks), !checks.endsPasses else { throw CancellationError() }
            return try await untilEnded(of: modules, run)
        }
    }

    // What to call to end the pass, or the move, that holds each gate.
    private static var endings: [ObjectIdentifier: () -> Void] = [:]

    /// Runs `work` in a task of its own, which `endPass` can cancel. Its
    /// caller's can't be: that can be one that starts every pass.
    private static func untilEnded<Result>(
        of modules: ModuleSyncManager, _ work: @escaping @MainActor () async throws -> Result
    ) async throws -> Result {
        let running = Task { @MainActor in Unchecked(value: try await work()) }
        endings[ObjectIdentifier(modules)] = { running.cancel() }
        defer { endings[ObjectIdentifier(modules)] = nil }
        return try await withTaskCancellationHandler { try await running.value.value } onCancel: { running.cancel() }
    }

    /// Made and read on the main actor.
    private struct Unchecked<Value>: @unchecked Sendable { let value: Value }

    /// Ends the pass running at the server, or the move there. It lets go of
    /// the gate in its own time: a request already sent ends at once, and a
    /// library's first bundle on its way is finished.
    static func endPass(of modules: ModuleSyncManager) { endings[ObjectIdentifier(modules)]?() }

    /// Whether `error` says a pass was ended rather than that it failed.
    /// WebDAVClient wraps what URLSession throws.
    static func isEnded(_ error: any Error) -> Bool {
        if case WebDAVError.networkError(let cause) = error { return isEnded(cause) }
        return error is CancellationError || (error as? URLError)?.code == .cancelled
    }

    // A change of server or explicit move waits for the pass and its conversion.
    private struct Waiter {
        let ticket: UUID?
        let resume: CheckedContinuation<Void, any Error>
    }

    private static var gateWaiters: [ObjectIdentifier: [Waiter]] = [:]

    static func waitForRelease(of owner: AnyObject, ticket: UUID? = nil) async throws {
        try await withCheckedThrowingContinuation {
            gateWaiters[ObjectIdentifier(owner), default: []].append(Waiter(ticket: ticket, resume: $0))
        }
        try Task.checkCancellation()
    }

    static func resumeWaiters(for owner: AnyObject) {
        for waiter in gateWaiters.removeValue(forKey: ObjectIdentifier(owner)) ?? [] { waiter.resume.resume() }
    }

    /// Ends one wait with a `CancellationError`. The pass it was for is not
    /// touched (`endPass` ends that).
    static func stopWaiting(_ ticket: UUID) {
        for (owner, waiters) in gateWaiters {
            for waiter in waiters where waiter.ticket == ticket { waiter.resume.resume(throwing: CancellationError()) }
            gateWaiters[owner] = waiters.filter { $0.ticket != ticket }
        }
    }

    static func withPassGate<Result>(
        _ modules: ModuleSyncManager, waiting: Bool = false, ticket: UUID? = nil, schedule: () -> Void,
        run: () async throws -> Result
    ) async throws -> Result {
        while waiting && modules.isSyncing {
            try await waitForRelease(of: modules, ticket: ticket)
        }
        guard !modules.isSyncing else {
            passAgain = true
            throw SyncError.alreadyRunning
        }
        takeGate(modules)
        defer { releaseGate(modules, schedule: schedule) }
        return try await run()
    }

    // Keep the same pass and conversion wiring for a fixture with its own
    // database, defaults, library and enabled kinds.
    func runIfMigrated(conversion: LibraryConversion, knownArchiveRevision: String? = nil) async throws -> Outcome {
        precondition(conversion.database === database)
        // Scheduled and polled passes also refresh the missing-module marks.
        checks?.libraryCheckStarted(source: source)
        func run() async throws -> Outcome {
            try await performMigration(conversion, knownArchiveRevision: knownArchiveRevision)
        }
        guard let checks else { return try await run() }
        return try await checks.attemptMove(conversion, source: source, run: run)
    }

    private func performMigration(
        _ conversion: LibraryConversion, knownArchiveRevision: String?
    ) async throws -> Outcome {
        var pass = self
        if database.isSyncClaimed { pass.claimedAttempt = ClaimedPassTally.Attempt() }
        let outcome: Outcome
        do {
            if !database.isSyncClaimed {
                if let stopped = try await prepareFinal(conversion) { return stopped }
                pass.claimedAttempt = ClaimedPassTally.Attempt()
            }
            do {
                outcome = try await pass.run(knownArchiveRevision: knownArchiveRevision, claims: database.claimedKinds)
            } catch { throw ICloudLibraryStorage.inThisAppsWords(error) }
        } catch {
            await pass.claimedAttempt?.finish(pass, error: error)
            // Ended, it found nothing out about the library's files.
            if !Self.isEnded(error), database.isSyncClaimed || !MoveProgress.interrupted(error) {
                checks?.libraryCheckFailed(source: source, reason: error.localizedDescription)
            }
            throw error
        }
        // What it installed or changed is in the indexes, not yet their lists.
        if database.isAppDatabase { SearchIndexMaintenance.refreshWordLists() }
        switch outcome {
        case .synced(let revision, _):
            await pass.claimedAttempt?.finish(pass)
            Self.remember(revision, for: source, defaults: defaults)
        case .moving: break
        case .notMigrated, .phoneLibrary: Self.remember(nil, for: source, defaults: defaults)
        }
        if case .synced = outcome { return outcome }
        print("[LibrarySync] \(outcome)")
        return outcome
    }

    // The move needs only what is on this phone. What is at the endpoint is
    // for the pass that follows the claim.
    private func prepareFinal(_ conversion: LibraryConversion) async throws -> Outcome? {
        var conversion = conversion
        conversion.exceptionDefaults = defaults
        let pause = try await conversion.runWithoutServer(source: source)
        try Task.checkCancellation()
        if let checks, let manager = noticeManager ?? (database.isAppDatabase ? .shared : nil) {
            if let failure = await conversion.finishMove(manager: manager, checks: checks, source: source) {
                return .moving(failure)
            }
        }
        return database.isSyncClaimed ? nil : .moving(pause)
    }

    /// The bundle at an endpoint this phone hasn't met since it moved. With none
    /// to read where it has records, nothing may be written, claimed or offered,
    /// not even the folder: a provider still filling its local folder can look
    /// just like a new library.
    func awaitingBundle(
        knownArchiveRevision: String?
    ) async throws -> (pause: LibraryConversion.Pause?, snapshot: LampSyncSettingsStore.Snapshot?) {
        let met = try await database.phone.library.syncServersMet().servers
        guard !met.contains(where: { LampExactID.same($0.source, source) }) else { return (nil, nil) }
        do {
            if let snapshot = try await LampSyncSettingsStore.read(
                from: storage, knownArchiveRevision: knownArchiveRevision, patience: patience
            ) { return (nil, snapshot) }
        } catch LampSyncSettingsStore.StoreError.notMigrated {}
        try Task.checkCancellation()
        return (try await Self.missingBundlePause(database, source: source), nil)
    }

    // History at this endpoint means a bundle once existed. The new records
    // leave out the blank rows, which say too that the server had the file.
    @concurrent private static func missingBundlePause(
        _ database: ModuleDatabase, source: String
    ) async throws -> LibraryConversion.Pause? {
        var paths: [String] = []
        for (name, records) in try database.fileRecords().sources where LampExactID.same(name, source) {
            paths += records.files.keys
        }
        if paths.isEmpty {
            paths = try database.frozenRead {
                try String.fetchAll($0, sql: "SELECT path FROM sync_file_records WHERE source = ?", arguments: [source])
            } ?? []
        }
        guard !paths.isEmpty else { return nil }
        let id = paths.sorted().lazy.compactMap { LampSyncFolderLayout.remoteModuleID(of: $0) }.first
        return .init(reason: MoveProgress.missingBundle, moduleID: id)
    }

    private static let archiveJudgementsKey = "LibrarySync.archiveJudgements.v1"

    /// Whether a library not moved yet was kept only by this device, which
    /// may then offer to move it. A folder is judged by its files. An archive
    /// is judged by what is in it, by core, once for each revision: it only
    /// changes when the device keeping it syncs, and a Mac's archive is told
    /// apart from its first entries.
    static func isThisDevicesOwnLibrary(
        in storage: Store, source: String, archiveRevision: String?, defaults: UserDefaults = .standard
    ) async throws -> Bool {
        guard let archiveRevision else {
            return try await LampSyncSettingsStore.earlierLibrary(in: storage) == .phone
        }
        let token = LampSyncConditionalWrite.token(for: archiveRevision)
        var all = (defaults.dictionary(forKey: archiveJudgementsKey) as? [String: [String: String]]) ?? [:]
        if let judged = all[source]?[token] { return judged == "phone" }
        let phone = try await LampSyncSettingsStore.earlierLibrary(in: storage) == .phone
        all[source] = [token: phone ? "phone" : "mac"]
        defaults.set(all, forKey: archiveJudgementsKey)
        return phone
    }

    /// Moves a library only this device kept onto the settings bundle, once
    /// the person has agreed: claims it, then runs the pass, which adopts
    /// every file and compares it by value. Core refuses a library the Mac
    /// kept, writing nothing. A pass that fails after the claim throws
    /// `MovedButNotSynced`: the library has moved, and moving it again is
    /// not what to try. So does a claim the server took but couldn't confirm.
    ///
    /// The claim holds the gate, and a change of server ends it unless its
    /// bundle is on the way, so it can't write to a server left. The pass
    /// after it takes the gate itself. It claims a folder only where that is
    /// there, if this device has synced with it, as a pass does, and the pass
    /// after it makes none.
    @discardableResult
    static func movePhoneLibrary(
        storage: any LibraryEndpoint, modules: ModuleSyncManager = .shared, checks: SyncCoordinator = .shared,
        claim: @escaping @MainActor (any LampSyncRemoteStore) async throws -> Void = {
            _ = try await LampSyncSettingsStore.migratePhoneLibrary(in: $0)
        },
        sync: Run = LibrarySyncPass.runIfMigrated
    ) async throws -> Outcome {
        let rooted: any LibraryEndpoint
        do {
            rooted = try await withPassGate(modules, waiting: true, schedule: { schedule(on: storage, after: 0) }) {
                guard isActiveLibraryEndpoint(storage, checks: checks), !checks.endsPasses else { throw CancellationError() }
                return try await untilEnded(of: modules) {
                    let rooted = try await LampSyncLibraryPass.requiringItsFolder(
                        storage, at: storage.librarySource, of: modules.database.phone.library
                    )
                    try await claim(rooted)
                    return rooted
                }
            }
        } catch let unconfirmed as LampSyncConditionalWrite.Unconfirmed {
            throw MovedButNotSynced(underlying: unconfirmed)
        } catch { throw ICloudLibraryStorage.inThisAppsWords(error) }
        do {
            return try await sync(rooted, true, {})
        } catch {
            // Left since: no Sync Now here would reach it.
            guard isActiveLibraryEndpoint(storage, checks: checks) else { throw CancellationError() }
            throw MovedButNotSynced(underlying: error)
        }
    }

    /// A move whose bundle was written but whose first sync didn't finish.
    struct MovedButNotSynced: LocalizedError {
        let underlying: any Error

        var errorDescription: String? {
            "The library has moved to the new sync, but its first sync didn't finish: \(underlying.localizedDescription) Tap Sync Now in Settings to try again."
        }
    }

    /// Check a claimed library without filling the UI cache from a background task.
    static func hasLocalWork(at storage: any LibraryEndpoint) async -> Bool {
        guard let settings = try? await Task.detached(priority: .utility, operation: {
            try UserDatabase.shared.syncSnapshot().settings
        }).value else { return true }
        if UserDatabase.hasUnsyncedChanges(in: settings) { return true }
        if SharedPreferenceArchiveSync.hasLocalChanges(
            source: UserSettingsSyncManager.shared.bundleSource(for: storage), settings: settings
        ) { return true }
        let librarySource = storage.librarySource
        return await LibrarySyncPass(storage: storage, source: librarySource).hasLocalWork()
    }

    func hasLocalWork() async -> Bool {
        if await hasPersonalWork() { return true }
        let marks = await localMarks()
        return (defaults.dictionary(forKey: Self.marksKey)?[source] as? [String: Int64]) != marks
    }

    nonisolated static let personalStampsKey = "LibrarySync.personalStamps.v1"

    func hasPersonalWork() async -> Bool {
        await Self.hasPersonalWork(source: source, database: database, defaults: defaults)
    }

    @concurrent nonisolated private static func hasPersonalWork(
        source: String, database: ModuleDatabase, defaults: UserDefaults
    ) async -> Bool {
        guard !database.claimedKinds.isDisjoint(with: PersonalConversionPreflight.kinds) else { return false }
        guard let stamp = try? await database.phone.library.personalChangeStamp() else { return true }
        return (defaults.dictionary(forKey: personalStampsKey)?[source] as? NSNumber)?.int64Value != stamp
    }

    /// Which saves and deletions of notes and writings had reached a server
    /// by the end of the last good pass there. The ledger that pass published
    /// can name others: a pass reads it again after its files are gathered.
    /// So one counts only if it was made before the pass began, or was in
    /// the server's ledger as the pass opened, as another device's is
    /// whatever that device's clock said.
    nonisolated struct SentSaves: Codable, Equatable, Sendable {
        private struct Pass: Codable, Equatable {
            /// Everything stamped before this had gone. It is a day before
            /// the pass, so that a clock set back a little since hides no edit.
            let since: Int64
            /// The time each later one was stamped with, by kind and item.
            var later: [String: [String: Int64]] = [:]
        }

        private let last: Pass
        /// The last pass that sent each module this one left out.
        private let earlier: [String: Pass]

        /// `known` are the ledgers from before the files were gathered, and
        /// `paths` the files the pass left out.
        init(
            _ published: LampPersonalDeletionLedger, known: [LampPersonalDeletionLedger],
            leavingOut paths: [String], after previous: Self?, began: Int64
        ) {
            var pass = Pass(since: began - 86_400_000)
            for kind in [LampPersonalItemKind.note, .devotional] {
                let known = known.map { $0.entries(of: kind) }
                for (key, entry) in published.entries(of: kind) {
                    guard let time = Self.time(entry), time >= pass.since,
                          known.contains(where: { $0[key].flatMap(Self.time) == time }) else { continue }
                    pass.later[kind.rawValue, default: [:]][key] = time
                }
            }
            last = pass
            earlier = paths.reduce(into: [:]) { earlier, path in
                let kind: LampPersonalItemKind
                switch LampSyncFolderLayout.kind(of: path) {
                case .module(.notes): kind = .note
                case .module(.devotionals): kind = .devotional
                default: return
                }
                guard let id = LampSyncFolderLayout.remoteModuleID(of: path) else { return }
                let module = Self.name(kind, id)
                // With none before it, nothing is known to have gone.
                earlier[module] = previous.map { $0.earlier[module] ?? $0.last } ?? Pass(since: 0)
            }
        }

        /// Whether what the ledger here says of a module's item had gone.
        func has(
            _ entry: LampPersonalDeletionLedger.Entry, _ kind: LampPersonalItemKind, _ key: String, in module: String
        ) -> Bool {
            let pass = earlier[Self.name(kind, module)] ?? last
            guard let time = Self.time(entry), time >= pass.since else { return true }
            return pass.later[kind.rawValue]?[key] == time
        }

        private static func name(_ kind: LampPersonalItemKind, _ module: String) -> String { "\(kind.rawValue)/\(module)" }

        private static func time(_ entry: LampPersonalDeletionLedger.Entry) -> Int64? {
            [entry.presentSince, entry.deletedAt].compactMap(\.self).max()
        }
    }

    nonisolated private static let sentSavesKey = "LibrarySync.sentSaves.v1"

    nonisolated private static func sentSaves(source: String, defaults: UserDefaults) -> SentSaves? {
        (defaults.dictionary(forKey: sentSavesKey)?[source] as? Data)
            .flatMap { try? JSONDecoder().decode(SentSaves.self, from: $0) }
    }

    /// Notes what a good pass had sent. `before` is this device's ledger as
    /// the pass began, and `opened` the server's bundle as it read it first.
    /// A held module is never among those withheld (`LibraryExceptions`):
    /// each pass releases it first.
    @concurrent nonisolated private static func noteSentSaves(
        _ written: LampSyncSettingsStore.Snapshot, leavingOut paths: [String], before: LampPersonalDeletionLedger,
        opened: LampSyncSettingsStore.Snapshot?, began: Int64, source: String, defaults: UserDefaults
    ) async {
        func ledger(_ bundle: LampSyncSettingsBundle) throws -> LampPersonalDeletionLedger {
            try bundle.personalDeletions.map(LampPersonalDeletionLedger.decode) ?? .init()
        }
        let server = opened.map { [$0.bundle] + $0.versions.map(\.bundle) } ?? []
        guard let published = try? ledger(written.bundle),
              let data = try? JSONEncoder().encode(SentSaves(
                published, known: [before] + server.compactMap { try? ledger($0) },
                leavingOut: paths, after: sentSaves(source: source, defaults: defaults), began: began
              )) else { return }
        var bySource = defaults.dictionary(forKey: sentSavesKey) ?? [:]
        bySource[source] = data
        defaults.set(bySource, forKey: sentSavesKey)
    }

    /// What was noted at every other server goes as a pass starts at this
    /// one. It can bring items here that they never had, with old stamps.
    private func forgetOtherSources() {
        for key in [Self.personalStampsKey, Self.sentSavesKey] {
            guard let noted = defaults.dictionary(forKey: key), noted.keys.contains(where: { $0 != source }) else { continue }
            defaults.set(noted.filter { $0.key == source }, forKey: key)
        }
    }

    /// Whether a writing was saved here since the last good pass at `source`,
    /// or a document beside it was. It reads a row or two, for a status asked
    /// over and over, and says nothing of words a pass kept back
    /// (`WritingStore.isWaiting`). Until a pass has noted what it sent, any
    /// change the poll would send counts as this writing's.
    @concurrent nonisolated static func hasUnsentSave(
        ofWriting id: String, inModule moduleID: String, source: String,
        database: ModuleDatabase = .shared, defaults: UserDefaults = .standard
    ) async -> Bool {
        guard database.isSyncClaimed else { return false }
        let library = database.phone.library
        do {
            if let sent = sentSaves(source: source, defaults: defaults) {
                guard let entry = try await library.writingDeletion(id: id), entry.presentSince != nil,
                      !sent.has(entry, .devotional, id, in: moduleID) else { return false }
            } else if await !hasPersonalWork(source: source, database: database, defaults: defaults) {
                return false
            }
            // An installed module's writing can have the ID of one kept here.
            if LampExactID.same(moduleID, WritingCollection.id) { return true }
            return try await library.editableModule(id: moduleID)?.kind == .devotional
        } catch { return false }
    }

    /// The modules with notes not sent yet, good until a note is saved or
    /// deleted, or a pass ends.
    nonisolated private struct UnsentNotes: Sendable {
        let library: URL
        let revision: LampLibrary.PersonalRevision
        let sent: SentSaves
        let modules: Set<LampExactID>
    }

    /// With how many passes have ended since launch, so that an answer read
    /// before one did isn't kept after it.
    nonisolated private static let unsentNotes = OSAllocatedUnfairLock(initialState: (passes: 0, kept: UnsentNotes?.none))

    /// The same for the notes of a module, a deleted one among them. It reads
    /// the whole ledger, once for every module after each change.
    @concurrent nonisolated static func hasUnsentNotes(
        inModule moduleID: String, source: String,
        database: ModuleDatabase = .shared, defaults: UserDefaults = .standard
    ) async -> Bool {
        guard database.isSyncClaimed else { return false }
        /// An ID with no module in it is one of My Notes'.
        func module(ofNote key: String) -> String {
            guard let colon = key.lastIndex(of: ":"), Int(key[key.index(after: colon)...]) != nil,
                  !LampExactID.same(String(key[..<colon]), LampPersonalModule.notes.id)
            else { return LampSyncLocalDeletion.notesCollectionID }
            return String(key[..<colon])
        }
        let library = database.phone.library
        /// An installed module's notes can have the ID of ones kept here.
        func isEditable() async throws -> Bool {
            if NoteMedia.isKeptByVerse(moduleID) { return true }
            return try await library.editableModule(id: moduleID)?.kind == .notes
        }
        do {
            guard let sent = sentSaves(source: source, defaults: defaults) else {
                guard await hasPersonalWork(source: source, database: database, defaults: defaults) else { return false }
                return try await isEditable()
            }
            let (passes, kept) = unsentNotes.withLock { $0 }
            // Read before the ledger, so a save between the two is asked about again.
            let revision = try await library.personalRevision(of: .note)
            if let kept, kept.library == library.rootURL, kept.revision == revision, kept.sent == sent {
                guard kept.modules.contains(LampExactID(moduleID)) else { return false }
                return try await isEditable()
            }
            #if DEBUG
            readingNotesLedger?()
            #endif
            let modules = try await library.personalDeletionLedger().entries(of: .note).reduce(into: Set<LampExactID>()) {
                let module = module(ofNote: $1.key)
                if !sent.has($1.value, .note, $1.key, in: module) { $0.insert(LampExactID(module)) }
            }
            unsentNotes.withLock {
                guard $0.passes == passes else { return }
                $0.kept = .init(library: library.rootURL, revision: revision, sent: sent, modules: modules)
            }
            guard modules.contains(LampExactID(moduleID)) else { return false }
            return try await isEditable()
        } catch { return false }
    }

    /// A module waiting to go up, a membership change, or a writing's
    /// document or marks unlike what was last sent.
    nonisolated static func hasStoredWork(
        librarySource: String, database: ModuleDatabase, records: LampSyncFileRecords?
    ) -> Bool {
        if ModuleType.allCases.contains(where: {
            !((try? database.pendingModulePublications(type: $0).isEmpty) ?? true)
        }) { return true }
        if !((try? database.pendingManifestChanges(source: librarySource).isEmpty) ?? true) { return true }
        return hasUnsentReviews(source: librarySource, database: database, records: records)
            || hasUnsentDocuments(source: librarySource, database: database, records: records)
    }

    /// A writing's document unlike what this device last sent or took in for
    /// it, written here or kept as a copy beside a download, or sent but not
    /// yet in a bundle the other devices read.
    nonisolated static func hasUnsentDocuments(
        source: String, database: ModuleDatabase, records: @autoclosure () -> LampSyncFileRecords?
    ) -> Bool {
        let documents = database.readRoots.documentStore
        guard let held = try? documents.held(), !held.isEmpty, let records = records() else { return false }
        return held.contains { path, url in
            guard let digest = try? LampSyncContentRevision.digest(forFileAt: url) else { return false }
            let record = records.record(path, in: source)
            return record?.uploadedDigest != digest || record?.pendingRevision != nil
        }
    }

    /// A writing's review marks unlike what this device last sent or took in
    /// for them: a clear or a mark made here, or a merge of a download with
    /// marks the server lacked, which goes back up.
    nonisolated static func hasUnsentReviews(
        source: String, database: ModuleDatabase, records: @autoclosure () -> LampSyncFileRecords?
    ) -> Bool {
        let reviews = database.readRoots.reviewStore
        guard let paths = try? reviews.paths(), !paths.isEmpty, let records = records() else { return false }
        return paths.contains { path in
            guard let digest = try? LampSyncContentRevision.digest(forFileAt: reviews.rootURL.appendingPathComponent(path))
            else { return false }
            return records.record(path, in: source)?.uploadedDigest != digest
        }
    }

    /// Whether a writing isn't at the endpoint `source` names as this device
    /// holds it: its collection, or a file kept with it, differs from what
    /// the records say was sent there or taken from there, or was sent but
    /// isn't yet in a bundle the other devices read. Judged at that endpoint,
    /// so a collection sent only to an earlier server, or a picture whose
    /// upload failed in a pass that sent the rest, still is. A writing held
    /// over a picture link is unsent and the others in its collection aren't,
    /// once a pass has run; until then each of them reads as unsent.
    @concurrent nonisolated static func hasUnsentWriting(
        _ writingID: String, inModule moduleID: String, source: String,
        database: ModuleDatabase = .shared
    ) async -> Bool {
        let claimed = database.isClaimed(.devotional)
        if !claimed, (try? database.registry.getModule(id: moduleID)) == nil {
            return false
        }
        guard let records = try? database.libraryRecords(source: source) else { return true }
        let unlisted: Set<String>
        if database.isSyncClaimed {
            guard let waiting = try? await database.phone.library.removalsWaiting(at: source) else { return true }
            unlisted = Set(waiting.keys)
        } else {
            guard let queued = try? database.pendingManifestChanges(source: source) else { return true }
            unlisted = Set(queued.map(\.path))
        }
        func unsent(_ path: String, digest: String) -> Bool {
            records.changedSinceUpload(path, in: source, digest: digest)
                || records.record(path, in: source)?.pendingRevision != nil
                || unlisted.contains(path)
        }
        // An installed writing has no editable export but can have local documents.
        func unsentDocuments() -> Bool {
            let folder = LampWritingWorkspaceLayout.directoryName(for: writingID)
            guard let held = try? database.readRoots.documentStore.documents(writingID: writingID) else { return true }
            for document in held {
                guard let path = try? LampWritingWorkspaceLayout.documentPath(folder: folder, name: document.name)
                else { continue }
                if unsent(path, digest: LampSyncContentRevision.digest(for: document.data)) { return true }
            }
            return unlisted.contains { LampWritingWorkspaceLayout.document(ofPath: $0)?.folder == folder }
        }
        let collection = "\(ModuleType.devotional.libraryFolder)/\(moduleID).lamp"
        if claimed {
            // The stamp covers other kinds too, and can advance even on
            // a failed upload. Core compares what a pass would send with
            // this source's copy, and the stamp catches an edit meanwhile.
            let library = database.phone.library
            do {
                let before = try await library.personalChangeStamp()
                if !LampExactID.same(moduleID, WritingCollection.id),
                   try await library.editableModule(id: moduleID)?.kind != .devotional {
                    guard try await library.installedModules().contains(where: {
                        $0.kind == .devotional && LampExactID.same($0.id, moduleID)
                    }) else { return false }
                    return unsentDocuments()
                }
                let record = records.record(collection, in: source)
                if try await library.isWritingUnsent(
                    writingID, inModule: moduleID, agreedDigest: record?.uploadedDigest
                ) { return true }
                guard try await library.personalChangeStamp() == before,
                      record?.pendingRevision == nil, !unlisted.contains(collection) else { return true }
            } catch { return true }
        } else {
            guard let exported = exportDigest(ofCollection: moduleID), !unsent(collection, digest: exported)
            else { return true }
        }
        if unsentDocuments() { return true }
        let directory = LampSyncFolderLayout.devotionalMediaDirectory
        let own = "\(directory)/\(moduleID)/\(writingID)/"
        if claimed {
            // Match gather. A picture removed before its first sync can
            // remain on disk, but no writing or endpoint names it.
            let library = database.phone.library
            do {
                guard let writing = try await library.heldWriting(id: writingID) else { return false }
                let known = records.sources[source]?.files.keys.filter { $0.utf8.starts(with: own.utf8) } ?? []
                let media = LampSyncLocalFiles.devotionalMedia(
                    for: [writing], remoteModuleID: moduleID, inLibraryAt: library.rootURL, members: Set(known)
                )
                // A picture that isn't here is none of this device's to send,
                // and where it holds the writing back, that is asked above.
                for file in media.candidates {
                    if unsent(file.path, digest: try LampSyncContentRevision.digest(forFileAt: file.url)) { return true }
                }
                return false
            } catch { return true }
        }
        let documents = database.documentsURL
        return mediaFiles(in: documents, directory: directory, under: own).contains { path, url in
            guard let digest = try? LampSyncContentRevision.digest(forFileAt: url) else { return true }
            return unsent(path, digest: digest)
        }
    }

    /// Before conversion, reuse a collection's digest while the database
    /// generation and the collection's change count still match.
    nonisolated private static let collectionDigests = NSLock()
    nonisolated(unsafe) private static var collectionDigestsByID:
        [String: (generation: UUID, changes: Int64, digest: String)] = [:]

    /// A collection's export digest, as a pass would send it. The count is
    /// read before the collection, so a change made while it's exported
    /// counts as after it.
    nonisolated private static func exportDigest(ofCollection moduleID: String) -> String? {
        let database = ModuleDatabase.shared
        guard let changes = try? database.devotionalCollectionChanges(moduleID: moduleID) else { return nil }
        let generation = database.generation
        collectionDigests.lock()
        let kept = collectionDigestsByID[moduleID]
        collectionDigests.unlock()
        if let kept, kept.changes == changes, kept.generation == generation { return kept.digest }
        guard let module = try? database.registry.getModule(id: moduleID),
              let exported = try? ModuleSyncManager.shared.exportDevotionalModuleToSQLite(module)
        else { return nil }
        let taken = digest(exported)
        collectionDigests.lock()
        collectionDigestsByID[moduleID] = (generation, changes, taken)
        collectionDigests.unlock()
        return taken
    }

    /// Coalesce edits and check the selected endpoint when the pass starts.
    static func schedule(on storage: any LibraryEndpoint, after delay: TimeInterval = 3) {
        schedule(after: delay, modules: .shared, checks: .shared) {
            guard isActiveLibraryEndpoint(storage) else { return }
            try await runIfMigrated(storage: storage)
        }
    }

    @discardableResult
    static func schedule(
        after delay: TimeInterval, modules: ModuleSyncManager, checks: SyncCoordinator? = nil,
        clock: @escaping () -> ContinuousClock.Instant = { .now }, run: @escaping @MainActor () async throws -> Void
    ) -> Task<Void, Never>? {
        // Cancelling the scheduled task here would restart an in-flight download on every save.
        if modules.isSyncing, !modules.database.isSyncClaimed {
            passAgain = true
            return nil
        }
        scheduled?.cancel()
        scheduled = Task { @MainActor in
            try? await Task.sleep(nanoseconds: UInt64(delay * 1_000_000_000))
            guard !Task.isCancelled, checks?.moveDue(at: clock()) != false else { return }
            do {
                try await run()
            } catch {
                // The poll comes round again; a pass already running has
                // the edit in hand or the next one will.
                print("[LibrarySync] scheduled pass did not run: \(error)")
            }
        }
        return scheduled
    }
}

// MARK: - The library's own records

extension LibrarySyncPass {
    var checks: SyncCoordinator? { coordinator ?? (database.isAppDatabase ? .shared : nil) }
    private static let marksKey = "LibrarySync.localMarks.v1"

    #if DEBUG
    @TaskLocal nonisolated static var readingQueue: (@Sendable () -> Void)?
    @TaskLocal nonisolated static var readingRecords: (@Sendable () -> Void)?
    @TaskLocal nonisolated static var readingNotesLedger: (@Sendable () -> Void)?
    /// Holds a removal between its deletion and its record.
    @TaskLocal nonisolated static var beforeRecordingRemoval: (@Sendable () async -> Void)?
    @TaskLocal nonisolated static var afterRecordingRemoval: (@Sendable () async -> Void)?
    #endif

    // Core can start fresh on an unreadable file. The phone must stop
    // before even claiming an empty server in that case.
    @concurrent static func checkRecords(_ database: ModuleDatabase) async throws {
        #if DEBUG
        readingRecords?()
        #endif
        _ = try LampSyncFileRecords.readIfPresent(fromLibraryAt: database.phone.library.rootURL)
    }

    private func localMarks() async -> [String: Int64] {
        await Self.localMarks(database, decks: decks, source: source)
    }

    /// A deck deleted here is work to send, which its record's date shows.
    @concurrent private static func localMarks(
        _ database: ModuleDatabase, decks: PresentationDeckStorage, source: String
    ) async -> [String: Int64] {
        LampSyncLocalWork.marks(
            inLibraryAt: database.phone.library.rootURL, includingWorkspaceFiles: false,
            mirroredDecks: (root: decks.syncedStore.rootURL, source: source)
        )
    }

    /// Where this device mirrors the decks.
    private var decks: PresentationDeckStorage {
        database.isAppDatabase ? .shared : PresentationDeckStorage(documentsURL: database.documentsURL, defaults: defaults)
    }

    /// The writings' documents and review marks here, by their paths in sync.
    @concurrent private static func writingFiles(_ database: ModuleDatabase) async -> [LampExactID: LampFileIdentity] {
        let documents = database.roots.documentStore, reviews = database.roots.reviewStore
        var files = (try? documents.held()) ?? [:]
        for path in (try? reviews.paths()) ?? [] { files[path] = reviews.rootURL.appendingPathComponent(path) }
        return Dictionary(uniqueKeysWithValues: files.compactMap { path, url in
            (try? LampFileIdentity(regularFileAt: url)).map { (LampExactID(path), $0) }
        })
    }

    @concurrent private static func settingsDatabase(_ database: ModuleDatabase) async -> UserDatabase {
        database.userDatabase
    }

    // The claim freezes SQLite. The move hands over what it held for every
    // server. One by an earlier build left the rest to a pass at each.
    @concurrent private static func frozenDeletions(
        _ database: ModuleDatabase, source: String
    ) async throws -> [SyncPendingManifestChange] {
        #if DEBUG
        readingQueue?()
        #endif
        let wiped = try database.userDatabase.lastWipe()
        return try database.frozenRead {
            try LibraryRecordsMove.deletions(in: $0, source: source, active: source, wiped: wiped, retired: database.isRetired)
        } ?? []
    }

    func handOverQueuedDeletions() async throws {
        let key = LibraryRecordsMove.handOverKey(source)
        guard !defaults.bool(forKey: key) else { return }
        try Task.checkCancellation()
        let rows = try await Self.frozenDeletions(database, source: source)
        if !rows.isEmpty {
            let protected = try LibraryExceptions.load(defaults).excludedRemovals(source)
            try await LibraryRecordsMove.mergeDeletions(rows, at: database, source: source, protected: protected)
        }
        defaults.set(true, forKey: key)
    }

    // Keep media digests across passes only on volumes with stable file identities.
    nonisolated private static let digestCacheLock = NSLock()
    nonisolated(unsafe) private static var heldDigestCache: (root: String, cache: LampSyncDigestCache?)?

    nonisolated static func digestCache(forLibraryAt root: URL) -> LampSyncDigestCache? {
        let path = root.standardizedFileURL.path
        digestCacheLock.lock()
        defer { digestCacheLock.unlock() }
        if let held = heldDigestCache, held.root == path { return held.cache }
        let trusted = LampSyncIdentityTrust.trustsIdentity(ofVolumeAt: root)
        let cache = trusted ? LampSyncDigestCache() : nil
        heldDigestCache = (path, cache)
        return cache
    }

    #if DEBUG
    enum SafetyRead: Sendable { case records, archive }
    @TaskLocal nonisolated static var readingForSafetyCopy: (@Sendable (SafetyRead) -> Void)?
    /// For a test to refuse a stand-in's copy, or stop before it.
    @TaskLocal nonisolated static var copyingStandIn: (@Sendable (URL) throws -> Void)?
    @TaskLocal static var afterSafetyCheck: (@MainActor @Sendable () async throws -> Void)?
    #endif

    /// What became of the stand-ins a pass would replace or remove.
    private struct StandInCopies: Sendable {
        /// Copied, with the copy's name in Set Aside.
        var copied: [(file: LibraryExceptions.StandIn, name: String, copy: String)] = []
        /// No longer the file the claim left.
        var gone: [LibraryExceptions.StandIn] = []
        /// Not copied, so the pass must leave them.
        var waiting: [(file: LibraryExceptions.StandIn, name: String)] = []

        var handled: Set<LampExactID> { Set((copied.map(\.file) + gone + waiting.map(\.file)).map { LampExactID($0.path) }) }
    }

    /// Copies each of these files that a pass over this manifest and listing
    /// would put the server's file over, or take on a deletion there.
    @concurrent private static func copyStandIns(
        _ files: [LibraryExceptions.StandIn], manifest: LampSyncLibraryManifest, listing: [String: String],
        database: ModuleDatabase, source: String
    ) async throws -> StandInCopies {
        let library = database.phone.library
        // Core plans with what a wipe asked to forget already forgotten.
        let erased = try await library.pendingErasure().paths
        let records = try database.fileRecords()
        let installed = try await library.installedModuleFiles()
        var result = StandInCopies()
        for file in files {
            try Task.checkCancellation()
            let module = installed.first { $0.module.kind == file.kind && LampExactID.same($0.module.id, file.id) }?.module
            let isForgotten = erased.contains { file.path == $0 || $0.hasSuffix("/") && file.path.hasPrefix($0) }
            guard isAtRisk(file, isListedHere: module != nil && !isForgotten, manifest: manifest, listing: listing,
                           records: records, source: source) else { continue }
            let trimmed = module?.name.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            let name = trimmed.isEmpty ? file.id : trimmed
            let archive = LibraryConversion.archive(of: file.id, in: library.rootURL)
            do {
                #if DEBUG
                try copyingStandIn?(archive)
                #endif
                guard try PathKind(at: archive) == .file else { result.gone.append(file); continue }
                let digest = try LampSyncContentRevision.digest(forFileAt: archive)
                guard file.digest == nil || digest == file.digest else { result.gone.append(file); continue }
                let copy = try LibraryConversion.setAside(archive, path: file.path, digest: digest, database: database,
                                                          fileDigest: { try LampSyncContentRevision.digest(forFileAt: $0) })
                result.copied.append((file, name, copy.lastPathComponent))
            } catch {
                try Task.checkCancellation()
                if error is CancellationError { throw error }
                libraryPassLogger.error("Copy before replacing failed: \(error, privacy: .private)")
                result.waiting.append((file, name))
            }
        }
        return result
    }

    /// Whether core's plan would fetch over it or delete it. In doubt, it would.
    /// `isListedHere` is whether core knows of the file and may use its record.
    nonisolated private static func isAtRisk(
        _ file: LibraryExceptions.StandIn, isListedHere: Bool, manifest: LampSyncLibraryManifest, listing: [String: String],
        records: LampSyncFileRecords, source: String
    ) -> Bool {
        if let entry = manifest.entry(at: file.path), !entry.isMember, entry.deletedAt != nil,
           records.hasShared(file.path, in: source) { return true }
        guard let listed = listing[file.path] else { return false }
        return !isListedHere
            || !LampSyncConditionalWrite.namesSameRevision(listed, record(of: file, in: records, source: source)?.effectiveRevision)
    }

    /// By the exact path. A canonical twin's says nothing of this file.
    nonisolated private static func record(
        of file: LibraryExceptions.StandIn, in records: LampSyncFileRecords, source: String
    ) -> LampSyncFileRecords.Record? {
        guard let server = records.sources.index(forKey: source), LampExactID.same(records.sources[server].key, source) else { return nil }
        let files = records.sources[server].value.files
        guard let index = files.index(forKey: file.path), LampExactID.same(files[index].key, file.path) else { return nil }
        return files[index].value
    }

    /// Lists the copies before anything can go over their files. A pass killed
    /// here finds them again by their digest.
    private func note(_ copies: StandInCopies) throws {
        guard !copies.copied.isEmpty || !copies.gone.isEmpty else { return }
        var state = try LibraryExceptions.load(defaults)
        for (file, name, copy) in copies.copied { state.listReplaced(name, kind: file.kind, copy: copy) }
        state.dropStandIns(where: copies.gone.contains)
        try state.save(defaults)
        defaults.synchronize()
    }

    /// Those the server and this phone agree on now. What replaces one after
    /// that is a change at that server, as for any other module.
    @concurrent private static func settledStandIns(
        _ files: [LibraryExceptions.StandIn], manifest: LampSyncLibraryManifest, database: ModuleDatabase, source: String
    ) async throws -> [LibraryExceptions.StandIn] {
        let records = try database.fileRecords()
        return files.filter { file in
            guard let entry = manifest.entry(at: file.path), entry.isMember, let revision = entry.revision,
                  let record = record(of: file, in: records, source: source), record.pendingRevision == nil else { return false }
            return LampSyncConditionalWrite.namesSameRevision(revision, record.installedRevision)
        }
    }

    private func settleStandIns(
        _ files: [LibraryExceptions.StandIn], result: LampSyncLibraryPass.Result
    ) async throws {
        let changed = Set(result.outcome.changedDuringPass.map(LampExactID.init))
        let settled = try await Self.settledStandIns(files.filter { !changed.contains(LampExactID($0.path)) },
                                                     manifest: result.manifest, database: database, source: source)
        guard !settled.isEmpty else { return }
        var state = try LibraryExceptions.load(defaults)
        state.settleStandIns(at: source, where: settled.contains)
        try state.save(defaults)
    }

    /// A deletion takes only what `hasShared` says the server had. With no
    /// revision, though, the record can be of a file an earlier build rebuilt.
    @concurrent private static func protectArchives(
        _ manifest: LampSyncLibraryManifest, except handled: Set<LampExactID>, database: ModuleDatabase, source: String
    ) async throws {
        guard manifest.paths.contains(where: { path in
            guard let entry = manifest.entry(at: path), !entry.isMember, entry.deletedAt != nil,
                  case .module = LampSyncLocalDeletion.target(of: path) else { return false }
            return true
        }) else { return }

        let library = database.phone.library
        let installed = try await library.installedModuleFiles()
        let candidates = LampSyncLocalFiles.installedModules(installed).candidates.filter { file in
            guard !handled.contains(LampExactID(file.path)), let entry = manifest.entry(at: file.path) else { return false }
            return !entry.isMember && entry.deletedAt != nil
        }
        guard !candidates.isEmpty else { return }
        #if DEBUG
        readingForSafetyCopy?(.records)
        #endif
        let records = try database.fileRecords()
        let sources = records.sources
        let files = sources.index(forKey: source).flatMap {
            LampExactID.same(sources[$0].key, source) ? sources[$0].value.files : nil
        } ?? [:]
        // Core has already forgotten any pending personal erasures in memory.
        let erased = try await Set(library.pendingErasure().paths)
        for file in candidates {
            try Task.checkCancellation()
            guard records.hasShared(file.path, in: source) else { continue }
            // Core plans by String. Only an exact agreement belongs to
            // this archive, even if a canonical twin has a revision.
            if !erased.contains(file.path), let index = files.index(forKey: file.path),
               LampExactID.same(files[index].key, file.path), files[index].value.effectiveRevision != nil { continue }
            #if DEBUG
            readingForSafetyCopy?(.archive)
            #endif
            let digest: String
            do {
                digest = try LampSyncContentRevision.digest(forFileAt: file.url)
            } catch CocoaError.fileNoSuchFile, CocoaError.fileReadNoSuchFile {
                // Removed since the listing. There is no archive left to protect.
                continue
            } catch {
                libraryPassLogger.error("Cannot read installed archive: \(error, privacy: .private)")
                let module = installed.first { $0.fileURL == file.url }?.module
                let id = module?.id ?? (file.path as NSString).lastPathComponent
                let name = module?.name.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
                throw LibrarySyncError.unreadableArchive(name.isEmpty ? id : name)
            }
            try LibraryConversion.setAside(file.url, path: file.path, digest: digest, database: database,
                                           fileDigest: { try LampSyncContentRevision.digest(forFileAt: $0) })
        }
    }

    /// The files of a held writing that aren't here, without those the server
    /// has: held over some other link, it can name one that didn't download.
    private static func lostPictures(in result: LampSyncLibraryPass.Result) -> Set<LostPictures.Picture> {
        Set(result.heldWritings.flatMap { writing in
            let mine = LampExactID.same(writing.moduleID, LampPersonalModule.writing.id)
            return writing.missingFiles.filter { file in
                guard let path = try? LampPortableDevotionalMedia.iOSRemotePath(
                    moduleID: mine ? WritingCollection.id : writing.moduleID, devotionalID: writing.id, filename: file
                ) else { return false }
                return result.manifest.entry(at: path)?.isMember != true
            }.map { LostPictures.Picture(module: writing.moduleID, writing: writing.id, file: $0) }
        })
    }

    /// `known` is the manifest the caller has just read, if it did.
    func runCore(started: ContinuousClock.Instant = .now, known: LampSyncLibraryManifest? = nil) async throws -> Outcome {
        forgetOtherSources()
        // Before the deletions this pass takes in are weighed against them.
        await database.unrecordedDocumentSaves.retry(through: database.personalWrites)
        let library = database.phone.library
        let began = ModuleDatabase.nowMilliseconds()
        let stamp = try await library.personalChangeStamp()
        let marks = await localMarks()
        let translations = database.phone.translationFiles
        let writing = await Self.writingFiles(database)
        let reading = BookReadingState.store(defaults: defaults)
        let preferenceSource = UserSettingsSyncManager.shared.bundleSource(for: storage)
        let part = PhoneSettingsPart(source: preferenceSource, defaults: defaults,
                                     database: await Self.settingsDatabase(database), reading: reading)
        // Core keeps a path away only if it is told so before it starts.
        let standIns = try LibraryExceptions.load(defaults).standIns(unsettledAt: source)
        var copies = StandInCopies(), planned = known
        if !standIns.isEmpty {
            if planned == nil { planned = try await LampSyncSettingsStore.read(from: storage, patience: patience)?.bundle.manifest }
            let manifest = planned ?? .init()
            let listing = try await LampSyncFilePlan.listing(in: storage, manifest: manifest)
            copies = try await Self.copyStandIns(standIns, manifest: manifest, listing: listing, database: database, source: source)
            try note(copies)
        }
        let waiting = copies.waiting.map(\.file.path)
        part.beforeGather = { [self, copies, planned] manifest in
            do {
                // Another device can have written since that manifest was read.
                let handled = copies.handled
                let moved = standIns.filter {
                    !handled.contains(LampExactID($0.path)) && manifest.entry(at: $0.path) != planned?.entry(at: $0.path)
                }
                var late = StandInCopies()
                if !moved.isEmpty {
                    let listing = Dictionary(moved.compactMap { file in
                        manifest.entry(at: file.path).flatMap { entry in entry.revision.map { (file.path, $0) } }
                    }, uniquingKeysWith: { first, _ in first })
                    late = try await Self.copyStandIns(moved, manifest: manifest, listing: listing, database: database, source: source)
                    try note(late)
                    guard late.waiting.isEmpty else { throw LibrarySyncError.safetyCopy }
                }
                try await Self.protectArchives(manifest, except: handled.union(late.handled), database: database, source: source)
                checks?.copyingFinished(source: source, message: Self.waitingNotice(copies.waiting.map(\.name)),
                                        stopsSync: false, started: started)
            } catch {
                try Task.checkCancellation()
                if error is CancellationError { throw error }
                let failure: LibrarySyncError
                if let reason = error as? LibrarySyncError {
                    failure = reason
                } else {
                    libraryPassLogger.error("Safety copy failed: \(error, privacy: .private)")
                    failure = .safetyCopy
                }
                checks?.copyingFinished(source: source, message: failure.localizedDescription, started: started)
                throw failure
            }
            #if DEBUG
            try await Self.afterSafetyCheck?()
            #endif
        }
        var hold: BackgroundHold?
        var exceptions = try LibraryExceptions.load(defaults)
        // A hand import is a new local choice. Release it before core
        // filters the plan, or the upload itself would be withheld.
        if exceptions.hasExceptions(for: source) {
            let held = try await LibraryRecordsMove.heldModules(library, merging: true)
            try Task.checkCancellation()
            if exceptions.release(held, source: source) { try exceptions.save(defaults) }
        }
        let pass = LampSyncLibraryPass(
            library: library, store: storage, source: source, preferenceSource: preferenceSource,
            workspace: FileManager.default.temporaryDirectory, defaults: defaults, defaultsDomain: nil,
            readingState: reading, deviceName: Self.deviceName, syncsWorkspaceFiles: false,
            syncsDecks: false, mirroredDecksRoot: decks.syncedStore.rootURL, adoptsEditableModules: true,
            openWritings: { OpenFiles.writings }, openNotes: { OpenFiles.notes }, here: Self.here,
            settings: .client(part), confirmByReading: Self.confirmsByReading, patience: patience,
            digests: Self.digestCache(forLibraryAt: library.rootURL),
            setAside: exceptions.withheld.union(waiting.map { .init(source: source, path: $0) }),
            log: { _, message, path in
                libraryPassLogger.info("\(message, privacy: .private) \(path ?? "", privacy: .private)")
            },
            holdWhileSavingRecords: .init(begin: {
                if database.isAppDatabase {
                    hold = BackgroundHold(name: "Save sync records")
                }
            }, end: {
                hold?.end()
                hold = nil
                if database.isAppDatabase { Self.markPassSettled() }
            })
        )
        let before = try await library.personalDeletionLedger()
        let result: LampSyncLibraryPass.Result
        do {
            result = try await pass.run()
            // Core tells what went only once, so keep it whatever fails next.
            claimedAttempt?.report = Report(result)
            do {
                try await settleStandIns(standIns.filter { !waiting.contains($0.path) }, result: result)
            } catch {
                // Left as they are, the next pass copies them again if it must.
                try Task.checkCancellation()
                libraryPassLogger.error("Stand-ins not settled: \(PhoneLibrary.errorCase(error), privacy: .public)")
            }
            exceptions = try LibraryExceptions.load(defaults)
            try exceptions.record(result, source: source, defaults: defaults)
        } catch {
            try? await part.finish()
            // An install, deletion or fold may already have committed.
            await refreshAfterCorePass(nil, translations: translations, writing: writing)
            throw error
        }
        await refreshAfterCorePass(result, translations: translations, writing: writing)
        let outcome = result.outcome
        let report = Report(result)
        guard let written = outcome.written else { throw LampSyncSettingsStore.StoreError.tooManyAttempts }
        if let checks {
            checks.recordMissingModules(report.missing, source: source, checked: result.refusals.isEmpty)
            if await olderDeviceIsWriting() { checks.olderDeviceSyncing = true }
            // Notes' alone: a writing's are in the two lists below.
            let unsupplied = result.gaps.map(\.path).filter {
                LampSyncFolderLayout.kind(of: $0) == .noteMedia && result.manifest.entry(at: $0)?.isMember != true
            }.sorted()
            // What came from the server with such a link (`passedOnWritings`)
            // isn't said: nothing here waits, and the device it was written
            // on is the one that can mend it.
            checks.passFinished(at: source, held: result.heldWritings, lost: Self.lostPictures(in: result),
                                unsupplied: unsupplied,
                                needsAnotherPass: result.needsAnotherPass || !outcome.deferred.isEmpty || !waiting.isEmpty)
        }
        try await part.finish()
        var failures = outcome.failures
        await mirrorDecks(written, failures: &failures)
        for failure in failures { libraryPassLogger.error("Library sync: \(failure, privacy: .private)") }
        guard failures.isEmpty else { throw LibrarySyncError.incomplete(failures) }
        // Keep what we began with. An edit during the pass must still
        // wake the poll, even if the pass succeeded.
        var stamps = defaults.dictionary(forKey: Self.personalStampsKey) ?? [:]
        stamps[source] = stamp
        defaults.set(stamps, forKey: Self.personalStampsKey)
        var bySource = defaults.dictionary(forKey: Self.marksKey) ?? [:]
        bySource[source] = marks
        defaults.set(bySource, forKey: Self.marksKey)
        await Self.noteSentSaves(written, leavingOut: outcome.changedDuringPass, before: before, opened: part.opened,
                                 began: began, source: source, defaults: defaults)
        return .synced(bundleRevision: written.revision, report: report)
    }

    static func waitingNotice(_ names: [String]) -> String? {
        guard !names.isEmpty else { return nil }
        let list = names.map { "“\($0)”" }.formatted(.list(type: .and))
        return "Lamp couldn’t save a safety copy of \(list) in Files, under Lamp › Set Aside, "
            + "so it hasn’t taken the server’s changes to \(names.count == 1 ? "it" : "them"). Everything else syncs. "
            + "Free up space, or import \(names.count == 1 ? "it" : "them") here again, then tap Sync Now."
    }

    /// `translations` and `writing` are from before the pass. A pass can stop
    /// partway, and be tried again every poll: what's here now tells what it
    /// changed, so one that changed nothing leaves an open screen alone.
    private func refreshAfterCorePass(
        _ result: LampSyncLibraryPass.Result?, translations: [LampExactID: LampFileIdentity]?,
        writing: [LampExactID: LampFileIdentity]
    ) async {
        // Even one that failed can have joined the server's ledger to ours.
        Self.unsentNotes.withLock { $0 = ($0.passes + 1, nil) }
        var changed = Set<ModuleType>()
        if let result {
            let paths = result.broughtDown + result.outcome.deletedLocally + result.outcome.changedDuringPass
            changed.formUnion(paths.compactMap(Self.moduleType(of:)))
            changed.formUnion(result.adoption.filter { $0.verdict.madeEditable }.map(\.kind))
            if !result.foldedHighlightSets.isEmpty {
                let writes = highlightManager?.writes ?? (database.isAppDatabase ? .shared : nil)
                await writes?.applyFolds(result.foldedHighlightSets, defaults: defaults)
                changed.insert(.highlights)
            }
        } else {
            // A throw gives us no list of the changes already committed.
            // Refresh all claimed lists so a partial pass cannot leave stale rows.
            changed = database.claimedKinds
        }
        // A pass at launch can begin before the library is first listed. With
        // no list to compare, any translation may have changed.
        if !changed.isEmpty { await database.phone.refreshAfterChange(since: translations ?? [:]) }
        if (try? await database.phone.refreshEditableNotes()) == true { changed.insert(.notes) }
        if (try? await database.phone.refreshEditableWriting()) == true { changed.insert(.devotional) }
        if !changed.isEmpty { post(.libraryModulesDidChange, [LibraryModulesChange.typesKey: changed]) }
        let now = await Self.writingFiles(database)
        let files = Set(Set(writing.keys).union(now.keys).filter { writing[$0] != now[$0] }
            .compactMap { LampSyncFolderLayout.kind(of: $0.string) })
        if files.contains(.writingDocument) { post(.writingDocumentsDidChange) }
        if files.contains(.writingReview) { post(.writingReviewsDidChange) }
    }

    private func post(_ name: Notification.Name, _ info: [AnyHashable: Any]? = nil) {
        if let postNotice { return postNotice(name, info) }
        guard database.isAppDatabase else { return }
        NotificationCenter.default.post(name: name, object: nil, userInfo: info)
    }

    func mirrorDecks(_ written: LampSyncSettingsStore.Snapshot, failures: inout [String]) async {
        do {
            let manifest = written.bundle.manifest
            let pulled = try await PresentationDeckSync.pull(
                from: storage,
                source: source,
                deletions: written.bundle.deckDeletions,
                libraryHas: { manifest.entry(at: $0)?.isMember == true },
                into: decks,
                isAppDatabase: database.isAppDatabase
            )
            // Files a deck wanted that couldn't be fetched don't fail the
            // pass, which would leave its revision unremembered and the poll
            // running it again every 30 seconds: they're retried on their own.
            if database.isAppDatabase { PresentationDeckSync.recordUnfetched(pulled.unfetched) }
            if !pulled.unfetched.isEmpty {
                print("[LibrarySync] decks: \(pulled.unfetched.count) file(s) not fetched, tried again later: \(pulled.unfetched.sorted().joined(separator: ", "))")
            }
        } catch {
            failures.append("mirroring decks: \(error.localizedDescription)")
        }
    }
}

// A local export and a failed remote install have different lifetimes.
// The first remains in Files even after a newer server revision arrives.
struct LibraryExceptions: Codable, Sendable {
    typealias Member = LampSyncLibraryPass.SetAside
    static let key = "LibrarySync.notMoved.v1"

    struct Item: Codable, Sendable {
        let name: String
        let kind: ModuleType
        let folder: String
        /// Whether it is the person's own rather than an installed module's,
        /// kept for a wipe once the old store that could say is gone.
        var personal: Bool?
        /// Whether it is everything there was of its kind.
        var whole: Bool?
        /// Whether the library had some of the kind already, and kept that.
        var libraryHeld: Bool?
        /// Whether a pass was left to bring the module, as its server had it.
        var returns: Bool?
        /// Whether it is the file a server's went over, or that one's deletion
        /// took. `folder` is then its name in Set Aside itself.
        var replaced: Bool?
    }
    /// A file a claim left in the library with nothing to say that a server has
    /// one like it: made from the old store's rows, or there already. Its record
    /// lets a pass put the server's in its place, so the pass keeps a copy first.
    ///
    /// It is one only while the file has this digest, if the claim could read
    /// it. What a person imports over it is their choice.
    struct StandIn: Codable, Equatable, Sendable {
        let kind: ModuleType
        let id: String
        let path: String
        let digest: String?
        /// The servers a pass has compared it with since, or that it is from.
        var settled: [String] = []

        func isSettled(at source: String) -> Bool { settled.contains { LampExactID.same($0, source) } }
    }
    /// Writings whose footnotes or summary moved as plain text, and the folder
    /// in Set Aside that has them as they were.
    struct Form: Codable, Sendable {
        let names: [String]
        let folder: String
    }
    struct Refused: Codable, Sendable {
        let member: Member
        let reason: String
    }

    var items: [Item] = []
    var withheld: Set<Member> = []
    var refusals: [Refused] = []
    var changed = Set<ModuleType>()
    var form: Form?
    /// What hadn't moved when the whole old store went to Set Aside, by kind.
    var store: [ModuleType]?
    // Protect a frozen deletion independently of whether core may fetch.
    private var protectedRemovals: Set<Member>?
    private var standIns: [StandIn]?

    var hasStandIns: Bool { standIns != nil }

    func standIns(of kind: ModuleType) -> [StandIn] { (standIns ?? []).filter { $0.kind == kind } }

    func standIns(unsettledAt source: String) -> [StandIn] { (standIns ?? []).filter { !$0.isSettled(at: source) } }

    /// What the claim of this kind leaves, in place of any earlier claim's.
    mutating func setStandIns(_ new: [StandIn], of kind: ModuleType) {
        let all = (standIns ?? []).filter { $0.kind != kind } + new
        standIns = all.isEmpty ? nil : all
    }

    mutating func dropStandIns(where isGone: (StandIn) -> Bool) {
        let left = (standIns ?? []).filter { !isGone($0) }
        standIns = left.isEmpty ? nil : left
    }

    mutating func settleStandIns(at source: String, where isSettled: (StandIn) -> Bool) {
        standIns = standIns?.map {
            var file = $0
            if !file.isSettled(at: source), isSettled(file) { file.settled.append(source) }
            return file
        }
    }

    /// Lists the copy a pass made of a file, once, before the file goes.
    mutating func listReplaced(_ name: String, kind: ModuleType, copy: String) {
        guard !items.contains(where: { $0.replaced == true && $0.folder == copy }) else { return }
        items.append(.init(name: name, kind: kind, folder: copy, replaced: true))
    }

    mutating func protectRemoval(source: String, path: String) {
        if protectedRemovals == nil { protectedRemovals = [] }
        protectedRemovals?.insert(Member(source: source, path: path))
    }

    func forDisplay(source: String?) -> Self {
        var visible = self
        visible.refusals.removeAll { !LampExactID.same($0.member.source, source) }
        visible.withheld = withheld.filter { LampExactID.same($0.source, source) }
        return visible
    }

    func hasExceptions(for source: String) -> Bool {
        withheld.contains { LampExactID.same($0.source, source) }
            || refusals.contains { LampExactID.same($0.member.source, source) }
    }

    var refusedPaths: [String] {
        var seen = Set<Member>()
        return refusals.compactMap {
            let member = $0.member
            return seen.insert(Member(source: member.source, path: member.path)).inserted ? member.path : nil
        }
    }

    static func load(_ defaults: UserDefaults) throws -> Self {
        guard let value = defaults.object(forKey: key) else { return Self() }
        guard let data = value as? Data else { throw CocoaError(.fileReadCorruptFile) }
        return try JSONDecoder().decode(Self.self, from: data)
    }

    func save(_ defaults: UserDefaults) throws {
        defaults.set(try JSONEncoder().encode(self), forKey: Self.key)
    }

    func excludedRemovals(_ source: String?) -> Set<LampExactID> {
        Set(withheld.union(protectedRemovals ?? []).compactMap {
            LampExactID.same($0.source, source) ? NotesSyncSnapshot.currentPath($0.path) : nil
        })
    }

    /// Lets core have what is now installed. The list in Settings stays: a file
    /// at the same path doesn't prove that the saved copy reached the library.
    mutating func release(_ installed: Set<LampExactID>, source: String) -> Bool {
        guard !installed.isEmpty else { return false }
        let paths = Set(installed.map { LampBookMediaFiles.fileSystemKey($0.string) })
        func matches(_ member: Member) -> Bool {
            LampExactID.same(member.source, source) && paths.contains(LampBookMediaFiles.fileSystemKey(member.path))
        }
        let previous = refusals.count
        refusals.removeAll { matches($0.member) }
        let released = withheld.filter(matches)
        withheld.subtract(released)
        return previous != refusals.count || !released.isEmpty
    }

    @MainActor mutating func record(_ result: LampSyncLibraryPass.Result, source: String, defaults: UserDefaults) throws {
        let released = release(Set(result.broughtDown.map(LampExactID.init)), source: source)
        for refusal in result.refusals {
            let member = Member(source: refusal.source, path: refusal.path, revision: refusal.revision)
            refusals.removeAll { $0.member == member }
            refusals.append(Refused(member: member, reason: refusal.reason))
        }
        if !result.refusals.isEmpty || released {
            try save(defaults)
        }
    }
}

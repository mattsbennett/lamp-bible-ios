import Combine
import LampCore
import UIKit

/// Moves the old store into the library before anything that could read or
/// write it is shown. One for every scene.
///
/// A store with nothing in it to move only gets its claims, unannounced. Any
/// other holds the app at the splash, which names what is moving, until each
/// kind is claimed. What can't move holds it at a screen (`Stop`), and only
/// the person's own tap goes past that.
@MainActor
final class LibraryLaunchGate: ObservableObject {
    enum State: Equatable {
        case opening
        case moving(ModuleType)
        case stopped(Stop)
        case settingAside
        case open
    }

    struct Stop: Equatable {
        enum Reason: Equatable {
            case lowSpace(needed: Int64?)
            case serverChange
            /// The way past it failed too.
            case notSetAside
            case other
        }
        let reason: Reason
        /// What the old store has that couldn't move.
        let kinds: [ModuleType]
    }

    static let shared = LibraryLaunchGate()

    @Published private(set) var state = State.opening { didSet { keepAwake() } }
    /// The splash after a first stop has no slow start to wait for.
    private(set) var hasStopped = false

    // Asked for only once the databases are open, never as a view is made.
    private let conversion: @MainActor () -> LibraryConversion
    private let manager: @MainActor () -> ModuleSyncManager
    private let checks: @MainActor () -> SyncCoordinator
    /// What else reads or writes the library as the app starts. The search
    /// upkeep starts only once the app may open.
    private let settled: () async -> Void
    private let isInBackground: @MainActor () -> Bool
    private let sleep: (Duration) async throws -> Void
    private let schedule: @MainActor () -> Void
    /// Nil for the app's own log, which hears of old branches only in the
    /// app's own database.
    private let log: (@Sendable (LibraryConversionPreflight.LogLine) -> Void)?

    private var gate: Task<Void, Never>?
    private var attempt: Task<Ending, Never>?
    private var waiter: CheckedContinuation<Ask, Never>?
    /// It stopped with no one to see it, perhaps because no one was there.
    private var stoppedUnseen = false
    private var scenesInFront = Set<UUID>()
    private var isKeptAwake = false

    init(
        conversion: @escaping () -> LibraryConversion = { .live },
        manager: @escaping () -> ModuleSyncManager = { .shared },
        checks: @escaping () -> SyncCoordinator = { .shared },
        settled: @escaping () async -> Void = {
            await PhoneLibrary.launchTask.value
        },
        isInBackground: @escaping () -> Bool = { UIApplication.shared.applicationState == .background },
        sleep: @escaping (Duration) async throws -> Void = { try await Task.sleep(for: $0) },
        schedule: @escaping @MainActor () -> Void = {
            if let storage = libraryEndpoint(for: ModuleSyncManager.shared.getStorage()) {
                LibrarySyncPass.schedule(on: storage, after: 0)
            }
        },
        log: (@Sendable (LibraryConversionPreflight.LogLine) -> Void)? = nil
    ) {
        self.conversion = conversion
        self.manager = manager
        self.checks = checks
        self.settled = settled
        self.isInBackground = isInBackground
        self.sleep = sleep
        self.schedule = schedule
        self.log = log
    }

    /// Returns once the app may open.
    func pass() async {
        if gate == nil { gate = Task { await run() } }
        await gate?.value
    }

    // MARK: Asked from outside

    private enum Ask { case tryAgain, openWithout, front }

    func tryAgain() {
        guard case .stopped = state else { return }
        conversion().database.conversionGate.clearRests()
        answer(.tryAgain)
    }

    /// Only from the screen's confirmation.
    func openWithout() {
        guard case .stopped = state else { return }
        answer(.openWithout)
    }

    func cameToForeground() {
        guard waiter != nil else { return }
        if case .stopped = state {
            let job = conversion()
            if stoppedUnseen {
                job.database.conversionGate.clearRests()
            } else {
                let source = checks().moveSource.withLock { $0 }
                let rests = [nil, source, Self.noServer].compactMap {
                    job.database.conversionGate.progress(at: $0.map(job.endpoint), excluding: job.database.claimedKinds).earliest
                }
                guard rests.allSatisfy({ $0 <= job.clock() }) else { return }
            }
        }
        answer(.front)
    }

    /// A scene that shows this came to the front, or left it.
    func scene(_ id: UUID, isInFront: Bool) {
        if isInFront { scenesInFront.insert(id) } else { scenesInFront.remove(id) }
        keepAwake()
    }

    /// A phone left alone locks itself, which suspends the app and what it is
    /// moving. The question it can stop at needn't be waited for awake.
    private func keepAwake() {
        let isMoving = switch state {
        case .moving, .settingAside: true
        case .opening, .stopped, .open: false
        }
        let stays = isMoving && !scenesInFront.isEmpty
        guard stays != isKeptAwake else { return }
        isKeptAwake = stays
        UIApplication.shared.isIdleTimerDisabled = stays
    }

    /// The system won't let the app go on in the background. What it was
    /// moving goes on from where it was.
    func outOfTime() { attempt?.cancel() }

    private func answer(_ ask: Ask) {
        let waiting = waiter
        waiter = nil
        waiting?.resume(returning: ask)
    }

    private func nextAsk() async -> Ask {
        await withCheckedContinuation { waiter = $0 }
    }

    // MARK: Moving

    private enum Ending {
        case open
        /// Nothing starts in the background, where it could be cut off.
        case background
        /// Something else had the store, or it changed meanwhile.
        case passing(Stop)
        case stopped(Stop)
    }

    /// What passes by itself does so long before this many tries.
    private static let tries = 30
    /// For a provider with no address to name. No server has it.
    private static let noServer = ""

    private func run() async {
        let start = ContinuousClock.now
        var tries = 0
        var setsAside: Stop?
        var recovers = false, isInFront = false
        while true {
            let task = Task { [setsAside, recovers, isInFront] in
                await makeAttempt(settingAside: setsAside, recovering: recovers, inFront: isInFront)
            }
            attempt = task
            let ending = await task.value
            attempt = nil
            setsAside = nil
            recovers = true
            isInFront = false
            let stop: Stop
            switch ending {
            case .open:
                let waited = start.duration(to: .now).components
                let ms = waited.seconds * 1000 + waited.attoseconds / 1_000_000_000_000_000
                logOpening(of: conversion().database, milliseconds: ms)
                state = .open
                return
            case .background:
                tries = 0
                // It may have come to the front since it was asked.
                if isInBackground() { _ = await nextAsk() }
                isInFront = true
                continue
            case .passing(let reason):
                tries += 1
                if tries < Self.tries {
                    conversion().database.conversionGate.clearRests()
                    try? await sleep(.seconds(1))
                    continue
                }
                stop = reason
            case .stopped(let reason): stop = reason
            }
            tries = 0
            stoppedUnseen = isInBackground()
            hasStopped = true
            state = .stopped(stop)
            if await nextAsk() == .openWithout {
                state = .settingAside
                setsAside = stop
            } else {
                state = .opening
            }
        }
    }

    /// Says what is still in the old store, and has it name what uses it from
    /// here on. None of that code can go while anything does.
    private func logOpening(of store: ModuleDatabase, milliseconds: Int64) {
        let write = log ?? { $0.write() }
        let left = Set(ModuleType.allCases).subtracting(store.claimedKinds).map(\.rawValue).sorted()
        write(.init(publicText: "LIBRARY MOVE gate wait ms=\(milliseconds) stopped=\(hasStopped)"
            + " unclaimed=\(left.isEmpty ? "none" : left.joined(separator: ","))"
            + " sync=\(store.isSyncClaimed ? "claimed" : "unclaimed")"))
        guard store.isAppDatabase || log != nil else { return }
        store.oldBranches.withLock { $0 = .init(log: write) }
    }

    private struct Due {
        var isSyncOff = false
        var kinds: [ModuleType] = []
        /// Those with something to move.
        var full: [ModuleType] = []

        init(_ job: LibraryConversion) {
            kinds = job.kinds.filter { !job.database.isClaimed($0) }
            guard !kinds.isEmpty else { return }
            isSyncOff = job.isSyncOff()
            full = kinds.filter(job.holdsRows(of:))
        }
    }

    private func makeAttempt(settingAside stop: Stop?, recovering: Bool, inFront: Bool) async -> Ending {
        let checks = checks(), manager = manager()
        // A change of server that didn't finish keeps every kind unclaimed.
        // Finishing it reaches no server.
        if recovering { await checks.prepareForSettings() }
        var job = conversion()
        let store = job.database
        guard !store.isSyncClaimed, !job.kinds.isEmpty else { return .open }
        job.exceptionDefaults = checks.checkDefaults
        await job.replayPublication()
        let due = await Task.detached { [job] in Due(job) }.value
        guard !due.kinds.isEmpty else { return .open }
        if let first = due.full.first {
            guard inFront || !isInBackground() else { return stop.map(Ending.stopped) ?? .background }
            if stop == nil { state = .moving(first) }
            await settled()
        }
        job.kinds = due.kinds
        let source = due.isSyncOff ? nil : checks.moveSource.withLock { $0 }
        var pause: LibraryConversion.Pause?
        var failure: Error?
        do {
            try await LibrarySyncPass.withPassGate(manager, waiting: true, schedule: schedule) {
                _ = try await checks.attemptMove(job, source: source) {
                    if stop != nil {
                        try await job.openWithout(source: due.isSyncOff ? nil : source ?? Self.noServer)
                    } else {
                        pause = try await move(job, due, source: due.isSyncOff ? nil : source ?? Self.noServer)
                    }
                    // With nothing moved `LibraryRecordsMove.atLaunch` does
                    // this, and lets the app open if it takes long.
                    guard !due.full.isEmpty else { return .moving(pause) }
                    let final = await job.finishMove(manager: manager, checks: checks, source: nil)
                    return .moving(pause ?? final)
                }
            }
        } catch { failure = error }

        let isPassing = Task.isCancelled || failure.map(MoveProgress.interrupted) == true
        if let stop {
            // Every row is in Set Aside by now. A claim that still can't be
            // made waits for the next launch, not for the person.
            guard let failure else { return .open }
            job.logDeferred(.init(publicText: "Library not set aside: \(PhoneLibrary.errorCase(failure))"))
            return .stopped(isPassing ? stop : Stop(reason: .notSetAside, kinds: stop.kinds))
        }
        var left: [ModuleType] = []
        for kind in due.kinds where !store.isClaimed(kind) {
            if await job.awaitsClaim(kind) { left.append(kind) }
        }
        guard !left.isEmpty else { return .open }
        if pause == nil, let failure, !isPassing { pause = .failure(failure) }
        let kinds = left.filter(due.full.contains)
        let reason: Stop.Reason = switch pause?.reason {
        case "lowSpace": .lowSpace(needed: await Self.neededBytes(job, left))
        case LibraryConversionPreflight.Blocker.backendTransition.rawValue: .serverChange
        default: .other
        }
        let found = Stop(reason: reason, kinds: kinds)
        return isPassing || pause == .changed || pause == nil ? .passing(found) : .stopped(found)
    }

    /// One kind at a time, each by a route that reaches no server.
    private func move(_ job: LibraryConversion, _ due: Due, source: String?) async throws -> LibraryConversion.Pause? {
        let store = job.database
        // Before anything is put in the library, which has the only copy of a
        // kind this store lost.
        do { try await job.recoverClaims(source: source, orEmpty: true) } catch where !MoveProgress.interrupted(error) {
            job.logDeferred(.init(publicText: "Claim recovery deferred: \(PhoneLibrary.errorCase(error))"))
        }
        var pause: LibraryConversion.Pause?, interrupted: Error?
        for kind in due.kinds {
            var one = job
            one.kinds = [kind]
            if due.full.contains(kind) { state = .moving(kind) }
            // A long kind takes turns, each one going on from the last.
            while !store.isClaimed(kind) {
                try Task.checkCancellation()
                let endpoint = source.map(job.endpoint)
                let before = store.conversionGate.progress(at: endpoint, excluding: []).advances
                var stopped: LibraryConversion.Pause?
                do {
                    stopped = if let source { try await one.runWithoutServer(source: source) } else { try await one.runAttempt(nil) }
                } catch where !Task.isCancelled && MoveProgress.interrupted(error) {
                    // Something has this kind. The others needn't wait for it.
                    interrupted = error
                    break
                }
                pause = pause ?? stopped
                if stopped != nil || store.conversionGate.progress(at: endpoint, excluding: []).advances == before { break }
            }
        }
        if pause == nil, let interrupted { throw interrupted }
        return pause
    }

    /// Known only for content, which is measured before it is moved.
    @concurrent private static func neededBytes(_ job: LibraryConversion, _ kinds: [ModuleType]) async -> Int64? {
        guard Set(kinds).isDisjoint(with: PersonalConversionPreflight.kinds) else { return nil }
        let reports = kinds.flatMap {
            (try? LibraryConversionPreflight.read(job.database, kind: $0, source: nil, availableBytes: nil, forConversion: true)) ?? []
        }
        // They are moved one after another, and each one stays.
        guard let largest = reports.map(\.largestBytes).max(), largest > 0 else { return nil }
        return reports.reduce(LibraryConversionPreflight.spareBytes + 3 * largest) { $0 + $1.estimatedBytes }
    }
}

// MARK: - What the person is told

extension ModuleType {
    /// What the person calls them, within a sentence.
    var things: String {
        switch self {
        case .quiz: "quizzes"
        case .plan: "reading plans"
        case .dictionary: "dictionaries"
        case .book: "books"
        case .commentary: "commentaries"
        case .translation: "translations"
        case .highlights: "highlights"
        case .notes: "notes"
        case .devotional: "writing"
        }
    }

    /// Notes and writing first, as those are the person's own.
    static func list(_ kinds: [ModuleType]) -> String {
        let order = [ModuleType.notes, .devotional, .highlights] + LibraryConversionPreflight.kinds
        return order.filter(kinds.contains).map(\.things).formatted(.list(type: .and))
    }

    static func them(_ kinds: [ModuleType]) -> String { kinds == [.devotional] ? "it" : "them" }
}

extension LibraryLaunchGate.Stop {
    var sentence: String {
        let things = kinds.isEmpty ? "library" : ModuleType.list(kinds)
        switch reason {
        case .lowSpace(let needed?):
            let size = needed.formatted(.byteCount(style: .file))
            return "There isn’t enough free space on this device. Lamp needs about \(size) to move your \(things)."
        case .lowSpace(nil): return "There isn’t enough free space on this device to move your \(things)."
        case .serverChange: return "A change to your sync settings hasn’t finished, and your \(things) can’t move until it has."
        case .notSetAside: return "Lamp couldn’t move your \(things), or set \(kinds.isEmpty ? "it" : ModuleType.them(kinds)) aside."
        case .other: return "Something went wrong while moving your \(things)."
        }
    }

    /// What `openWithout` will do, said before it is done.
    var consequence: String {
        guard !kinds.isEmpty else { return "Lamp will open with your library as it is now. Nothing is deleted." }
        return "Lamp will open without your \(ModuleType.list(kinds)). Everything stays in Set Aside, in Files. Nothing is deleted."
    }
}

extension LibraryExceptions {
    static func wholeKinds(_ kinds: [ModuleType], libraryHeld: Bool) -> String {
        let names = ModuleType.list(kinds)
        if libraryHeld {
            return "Your library already had \(names), so Lamp kept what was there. The \(names) still to move went to Set Aside."
        }
        return "Lamp couldn’t move your \(names), so your library started without \(ModuleType.them(kinds)). Everything that was here is in Set Aside."
    }

    /// The library can have had some of them, so this doesn't say it started
    /// without.
    static func wholeStore(_ kinds: [ModuleType]) -> String {
        "Lamp couldn’t move the \(ModuleType.list(kinds)) from your old library. All of the old library is in Files, under Lamp › Set Aside."
    }

    private static let toldKey = "LibrarySync.notMovedTold.v1"

    /// What went to Set Aside whole and hasn't been told of, and what to call
    /// once it has.
    static func untold(_ defaults: UserDefaults) -> (message: String, told: () -> Void)? {
        guard let state = try? load(defaults) else { return nil }
        let told = Set(defaults.stringArray(forKey: toldKey) ?? [])
        var keys = Set<String>()
        func isNew(_ key: String) -> Bool { !told.contains(key) && keys.insert(key).inserted }
        let items = state.items.filter { $0.whole == true && isNew("\($0.kind.rawValue)/\($0.folder)") }
        var sentences = [false, true].compactMap { held -> String? in
            let kinds = items.filter { ($0.libraryHeld == true) == held }.map(\.kind)
            return kinds.isEmpty ? nil : wholeKinds(kinds, libraryHeld: held)
        }
        if let store = state.store, isNew("store") { sentences.append(wholeStore(store)) }
        guard !sentences.isEmpty else { return nil }
        return (sentences.joined(separator: "\n\n") + "\n\nSettings has this too.", { [told, keys] in
            defaults.set(told.union(keys).sorted(), forKey: toldKey)
        })
    }
}

extension LibraryLaunchGate {
    private static var isTelling = false

    /// One alert for the app, whichever scene opens first, until it is read.
    static func tellWhatWasSetAside(_ defaults: UserDefaults = .standard) {
        guard !isTelling, let notice = LibraryExceptions.untold(defaults) else { return }
        isTelling = true
        TopAlert(title: "Some things didn’t move", message: notice.message, buttons: [("OK", .default, notice.told)]).show()
    }
}

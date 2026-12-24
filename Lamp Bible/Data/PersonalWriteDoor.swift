import Foundation
import LampModuleKit
import os

/// A write asked for by something that began before this device ended what
/// it writes to. It isn't a failure: nothing is to be tried again or put back.
enum PersonalWriteEnded: LocalizedError, Equatable {
    /// A wipe committed since. Silent, since the person asked for it.
    case wiped
    /// A wipe is past its commit and hasn't finished, so whatever is written
    /// now would go with the rest.
    case unfinished

    var errorDescription: String? {
        switch self {
        case .wiped: "This was cleared from the device."
        case .unfinished: "Lamp hasn’t finished clearing this device, so nothing new can be saved."
        }
    }

    /// What an open editor says while a wipe is unfinished.
    static func notice(holdingText: Bool) -> String {
        [
            unfinished.localizedDescription,
            holdingText ? "Copy your text before leaving." : nil,
            "Lamp tries again each time you open the app or Settings."
        ].compactMap { $0 }.joined(separator: " ")
    }
}

/// What a wipe reports when a save outlasts its patience.
struct PersonalWritesBusy: LocalizedError {
    /// A first run gives up before it has touched anything.
    let nothingCleared: Bool

    var errorDescription: String? {
        nothingCleared
            ? "Something is still being saved on this device, so nothing was cleared. Try again in a moment."
            : "Something is still being saved."
    }
}

/// Every write of notes, writing, highlights, marks and pictures outside a
/// sync pass goes through here, so a wipe can hold them off and none begun
/// before it lands after it.
///
/// Its count is of the wipes this device has committed. Whatever can write
/// later keeps the count from when it read or began, and gives that, never
/// the count as it writes.
///
/// It counts the writings deleted here apart (`deletions`). A wipe ends
/// everything; a deletion ends one writing or one module, and must refuse
/// nothing else.
///
/// Go through the door before joining a line or taking a lock that others
/// write under: a writer waiting here with a place in one would hold up
/// those already inside, which the wipe is waiting for. Nothing inside may
/// wait for the pass gate, which the wipe holds. Passes, conversion and
/// imports that hold the gate don't come through; an import asks `check`.
final class PersonalWriteDoor: Sendable {
    private enum Phase { case open, closing, unfinished }

    /// A write under way. The wipe waits for it to end, once.
    final class Entry: Sendable {
        fileprivate let door: PersonalWriteDoor
        /// What this device had ended as it went in, which stands until it ends.
        let count: Int
        // Read and written under the door's lock.
        nonisolated(unsafe) fileprivate var isInside = true

        fileprivate init(_ door: PersonalWriteDoor, count: Int) {
            self.door = door
            self.count = count
        }

        func end() { door.leave(self) }

        /// For work this write hands on, which may outlast it.
        func handOn() -> Entry? { door.join(self) }

        deinit { assert(!isInside, "A write left the door shut to wipes") }
    }

    enum Answer {
        case enter(Entry)
        /// A wipe is under way: `entry(since:)` waits for how it ends.
        case wait
        case refused(PersonalWriteEnded)
    }

    private struct Waiting {
        let since: Int
        let resume: @Sendable (Result<Entry, PersonalWriteEnded>) -> Void
    }

    private struct State {
        var phase = Phase.open
        var count = 0
        var inside = 0
        var waiting: [Waiting] = []
        var drained: CheckedContinuation<Bool, Never>?
        var deletions = 0
        /// The count each was last deleted at, by its ID's exact bytes.
        var writings: [LampExactID: Int] = [:]
        var writingModules: [LampExactID: Int] = [:]
    }

    private let state = OSAllocatedUnfairLock(uncheckedState: State())
    private let sleep: @Sendable (Duration) async -> Void

    /// The write the current task is part of. A task it starts that outlives
    /// it finds it over, and goes to the door as a new arrival.
    @TaskLocal private static var current: Entry?

    init(sleep: @escaping @Sendable (Duration) async -> Void = { try? await Task.sleep(for: $0) }) {
        self.sleep = sleep
    }

    /// Kept by whatever may write later, from before it reads.
    var count: Int { state.withLockUnchecked { $0.count } }

    var isUnfinished: Bool { state.withLockUnchecked { $0.phase == .unfinished } }

    /// Whether this task is inside a write now.
    var isInside: Bool {
        guard let current = Self.current, current.door === self else { return false }
        return state.withLockUnchecked { _ in current.isInside }
    }

    /// Whether a wipe has yet to settle, under way or left unfinished.
    var isShut: Bool { state.withLockUnchecked { $0.phase != .open } }

    #if DEBUG
    /// For a test to know how far a write or a wipe has got.
    var waitingCount: Int { state.withLockUnchecked { $0.waiting.count } }
    var insideCount: Int { state.withLockUnchecked { $0.inside } }
    var isClosing: Bool { state.withLockUnchecked { $0.phase == .closing } }
    #endif

    // MARK: Writing

    /// Runs `body` as one write. With no wipe under way it takes the lock on
    /// the way in and out, and nothing else.
    func write<T>(
        since count: Int, isolation: isolated (any Actor)? = #isolation, _ body: () async throws -> T
    ) async throws -> T {
        let entry = try await entry(since: count, isolation: isolation)
        return try await run(as: entry, isolation: isolation, body)
    }

    /// Runs `body` as part of `entry`, and ends it.
    func run<T>(
        as entry: Entry, isolation: isolated (any Actor)? = #isolation, _ body: () async throws -> T
    ) async rethrows -> T {
        defer { entry.end() }
        return try await Self.$current.withValue(entry, operation: body)
    }

    /// A place inside, once there is one. The caller ends it.
    func entry(since count: Int, isolation: isolated (any Actor)? = #isolation) async throws -> Entry {
        switch enter(since: count) {
        case .enter(let entry): return entry
        case .refused(let why): throw why
        case .wait: break
        }
        return try await withCheckedThrowingContinuation { continuation in
            let resume: @Sendable (Result<Entry, PersonalWriteEnded>) -> Void = {
                continuation.resume(with: $0.mapError { $0 as any Error })
            }
            // The door may have moved since it said to wait.
            let answer = state.withLockUnchecked { state -> Answer in
                let answer = admit(since: count, in: &state)
                if case .wait = answer { state.waiting.append(Waiting(since: count, resume: resume)) }
                return answer
            }
            switch answer {
            case .enter(let entry): resume(.success(entry))
            case .refused(let why): resume(.failure(why))
            case .wait: break
            }
        }
    }

    /// Asks without waiting, for the main thread.
    func enter(since count: Int) -> Answer {
        let parent = Self.current.flatMap { $0.door === self ? $0 : nil }
        return state.withLockUnchecked { state in
            // One step: the write it's part of can't end between being found
            // under way and this joining it.
            if let parent, parent.isInside { return .enter(inside(&state)) }
            return admit(since: count, in: &state)
        }
    }

    /// Asks as a new arrival even inside a write, for what is no part of it.
    func enterAlone(since count: Int) -> Answer {
        state.withLockUnchecked { admit(since: count, in: &$0) }
    }

    /// The write this task is part of, for work it hands on that doesn't
    /// inherit it.
    func handOn() -> Entry? {
        guard let current = Self.current, current.door === self else { return nil }
        return join(current)
    }

    /// For tidying done as something is read, which a wipe makes needless.
    /// Nil where it would have to wait.
    func sweep(since count: Int) -> Entry? {
        guard case .enter(let entry) = enter(since: count) else { return nil }
        return entry
    }

    /// For taking back a file this write put there itself, which no wipe
    /// refuses: refused, the file would stay with nothing left to name it.
    /// Nil where a wipe is unfinished, which there's no waiting for.
    func takingBack() async -> Entry? {
        while true {
            do { return try await entry(since: count) }
            catch PersonalWriteEnded.unfinished { return nil }
            catch {}  // A wipe committed as this waited.
        }
    }

    /// Asks whether what began at `count` may go on. While a wipe is under
    /// way it may, since the wipe can still be undone.
    ///
    /// `holdingGate`: for a write that holds the pass gate and so won't come
    /// through the door. The gate keeps a wipe off, so a door found closing
    /// was left by one that nobody has settled yet.
    func check(since count: Int, holdingGate: Bool = false) throws {
        let ended: PersonalWriteEnded? = state.withLockUnchecked { state in
            if state.count != count { return .wiped }
            switch state.phase {
            case .open: return nil
            case .closing: return holdingGate ? .unfinished : nil
            case .unfinished: return .unfinished
            }
        }
        if let ended { throw ended }
    }

    private func join(_ parent: Entry) -> Entry? {
        state.withLockUnchecked { parent.isInside ? inside(&$0) : nil }
    }

    private func inside(_ state: inout State) -> Entry {
        state.inside += 1
        return Entry(self, count: state.count)
    }

    private func admit(since count: Int, in state: inout State) -> Answer {
        if state.count != count { return .refused(.wiped) }
        switch state.phase {
        case .open: return .enter(inside(&state))
        case .closing: return .wait
        case .unfinished: return .refused(.unfinished)
        }
    }

    private func leave(_ entry: Entry) {
        let drained = state.withLockUnchecked { state -> CheckedContinuation<Bool, Never>? in
            guard entry.isInside else { return nil }
            entry.isInside = false
            state.inside -= 1
            guard state.inside == 0 else { return nil }
            defer { state.drained = nil }
            return state.drained
        }
        drained?.resume(returning: true)
    }

    // MARK: Deletions here

    /// Of writings and their modules, deleted on this device. An editor keeps
    /// it from before it read its writing, and gives it where the row has
    /// gone. One deleted since isn't put back, even into a module made again
    /// under the same ID. Nothing deleted since: another device did it.
    var deletions: Int { state.withLockUnchecked { $0.deletions } }

    /// Call as soon as the deletion has committed, whatever fails after, and
    /// in the turn on `writingChanges` that made it. A save asks in its own
    /// turn, so none comes between the two.
    func deleted(writing id: String) {
        state.withLockUnchecked { state in
            state.deletions += 1
            state.writings[LampExactID(id)] = state.deletions
        }
    }

    func deleted(writingModule id: String) {
        state.withLockUnchecked { state in
            state.deletions += 1
            state.writingModules[LampExactID(id)] = state.deletions
        }
    }

    func wasDeleted(writing id: String, after count: Int) -> Bool {
        state.withLockUnchecked { $0.writings[LampExactID(id)].map { $0 > count } ?? false }
    }

    func wasDeleted(writingModule id: String, after count: Int) -> Bool {
        state.withLockUnchecked { $0.writingModules[LampExactID(id)].map { $0 > count } ?? false }
    }

    // MARK: Wiping

    /// Holds new writes and waits for those inside. Past the patience it
    /// lets everyone on again and throws, before anything was touched.
    func close(patience: Duration = .seconds(30)) async throws {
        let wasUnfinished = state.withLockUnchecked { state in
            defer { if state.phase == .open { state.phase = .closing } }
            return state.phase == .unfinished
        }
        let timer = OSAllocatedUnfairLock(initialState: Task<Void, Never>?.none)
        let isEmpty = await withCheckedContinuation { continuation in
            let waits = state.withLockUnchecked { state in
                if state.inside > 0 { state.drained = continuation }
                return state.inside > 0
            }
            guard waits else { return continuation.resume(returning: true) }
            timer.withLock {
                $0 = Task { [sleep] in
                    await sleep(patience)
                    guard !Task.isCancelled else { return }
                    let late = self.state.withLockUnchecked { state in
                        defer { state.drained = nil }
                        return state.drained
                    }
                    late?.resume(returning: false)
                }
            }
        }
        timer.withLock { $0?.cancel() }
        guard !isEmpty else { return }
        if !wasUnfinished { reopen() }
        throw PersonalWritesBusy(nothingCleared: !wasUnfinished)
    }

    /// The wipe was undone: what waited goes on.
    func reopen() {
        settle { state in state.phase = .open }
    }

    /// The wipe committed: whatever began before it is refused from here on.
    func commit() {
        settle { state in
            state.phase = .open
            state.count += 1
        }
    }

    /// The wipe can't be undone and hasn't finished. Only recovery opens the
    /// door again, however long that takes, so nothing waits for it.
    func leaveUnfinished() {
        settle { state in state.phase = .unfinished }
    }

    private func settle(_ change: @Sendable (inout State) -> Void) {
        let answers = state.withLockUnchecked { state in
            change(&state)
            let waiting = state.waiting
            state.waiting = []
            return waiting.map { ($0, admit(since: $0.since, in: &state)) }
        }
        for (waiting, answer) in answers {
            switch answer {
            case .enter(let entry): waiting.resume(.success(entry))
            case .refused(let why): waiting.resume(.failure(why))
            case .wait: assertionFailure("The door settled shut")
            }
        }
    }
}

extension Notification.Name {
    /// A wipe committed, posted on main in the turn that commits it. The
    /// object is its `ModuleDatabase`. Let go of everything personal in
    /// memory, without saving or asking. The door refuses a save from
    /// anything that didn't.
    static let personalDataWiped = Notification.Name("personalDataWiped")
}

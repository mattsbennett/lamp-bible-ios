import Combine
import Foundation
import LampCore
import UIKit

/// The versions of each writing this device has lately seen: the editor's
/// text as it settles, and each body saved. A mark is anchored in a text and
/// carried exactly from that text; a clear made while the editor holds text
/// not yet saved anchors what is left there, and the save that follows
/// carries from the last saved body. Kept here, a carry can take each mark
/// from its own (`LampWritingReview.carryingToText`), which hashes them off
/// the main actor. One that has gone is still found by its words and
/// context, so this only makes carries exact more often. As on the Mac.
@MainActor
final class WritingReviewTexts {
    static let shared = WritingReviewTexts()

    /// Kept by core, by writing and document (`LampWritingReviewTexts`).
    fileprivate let texts = LampWritingReviewTexts()
    /// What has been remembered here, for a wipe to forget.
    private var places: Set<LampWritingReviewPlace> = []
    private var wiped: AnyCancellable?

    private init() {
        wiped = NotificationCenter.default.publisher(for: .personalDataWiped).sink { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self else { return }
                for place in self.places { self.texts.forget(place) }
                self.places = []
            }
        }
    }

    func remember(_ text: String, for writingID: String, document: String? = nil) {
        let place = LampWritingReviewPlace(writingID: writingID, document: document)
        places.insert(place)
        texts.remember(text, for: place)
    }

    func known(for writingID: String, document: String? = nil) -> [String] {
        texts.known(for: LampWritingReviewPlace(writingID: writingID, document: document))
    }
}

/// Hold the app open for work on the save line, including the wait for a
/// save to commit, and for the session's writes, which take their own hold.
@MainActor
enum WritingReviewMarks {
    static func hold() -> @MainActor () -> Void {
        let background = UIApplication.shared.beginBackgroundTask(withName: "Review marks")
        return {
            if background != .invalid { UIApplication.shared.endBackgroundTask(background) }
        }
    }

    static let work = LampWritingReviewWork(hold: hold)
    static let saves = LampWritingReviewWork.Saves(work: work, texts: WritingReviewTexts.shared.texts)

    nonisolated static func revisionReader(_ store: WritingStore) -> @Sendable (String) async -> Int? {
        { try? await store.storedSecond(id: $0) }
    }

    /// A save's carry, its place in line taken now. The save's write goes on
    /// until the marks are written too.
    static func reserveCarry(
        for writingID: String, in write: PersonalWriteDoor.Entry
    ) -> LampWritingReviewWork.Carry {
        let carry = saves.reserveCarry(for: writingID)
        hold(write)
        return carry
    }

    /// Keeps a write going until the marks asked for so far are written.
    static func hold(_ write: PersonalWriteDoor.Entry) {
        guard let held = write.handOn() else { return }
        work.run { held.end() }
    }

    /// Holds the writing's files until the marks asked for so far are written.
    static func holdFiles(of writingID: String) {
        let files = OpenFiles.Hold(writing: writingID)
        Task {
            await work.drained()
            files.end()
        }
    }

    /// Take the texts known when the save commits. A body brought by sync
    /// since then has a different revision, even if its Markdown is the same.
    static func carry(
        _ carry: LampWritingReviewWork.Carry, for writingID: String,
        from previous: String?, to current: String, savedAs revision: Int,
        in store: LampWritingReviewStore = LibrarySyncPass.reviewStore,
        storedRevision: @escaping @Sendable (String) async -> Int? = revisionReader(.shared),
        onWrite: @escaping @MainActor () -> Void = { WritingReviewMarks.marksChanged() }
    ) {
        guard let previous else { return carry.reservation.giveUp() }
        carry.saved(
            in: store, from: { previous }, to: { current },
            known: WritingReviewTexts.shared.known(for: writingID),
            stillStored: { _ in
                // Core checked before the database read. Sync may have
                // removed the file during it, so check again as on the phone.
                guard await storedRevision(writingID) == revision,
                      let url = try? store.url(writingID: writingID) else { return false }
                return FileManager.default.fileExists(atPath: url.path)
            },
            onWrite: onWrite
        )
        holdFiles(of: writingID)
    }

    /// Marks changed here go to the other devices with the next pass.
    static func marksChanged(_ manager: ModuleSyncManager = .shared) {
        Task { await manager.scheduleLibraryPass() }
    }
}

extension LampWritingReview.Change {
    /// The marks a change's id names (`id(of:)`).
    static func marks(in id: String) -> Set<UUID> {
        Set(id.split(separator: ",").compactMap { UUID(uuidString: String($0)) })
    }
}

/// Restores the page has made and the marks file doesn't say yet, by
/// writing. Each is recorded once a save of its writing commits a text that
/// still holds it (`RestorePlan.stands(from:in:)`): the save made for it, or
/// any after, whichever editor of the writing makes it. Never on a save's
/// word alone: one already in flight took the text before the restore, and
/// a later one may hold another body. Kept apart from the view, so leaving
/// the writing before a save lands doesn't drop one. As on the Mac.
///
/// A restore keeps the place in line it took before the page made it, and
/// is recorded there: ahead of its save's carry, which then carries a mark
/// it makes on unread words it put back. Prose clears run independently,
/// so a clear while the page applies the restore or while it is owed
/// suppresses that mark.
@MainActor
final class WritingRestoreObligations {
    static let shared = WritingRestoreObligations()
    /// How many restores of a writing wait at once: far past any a writer
    /// makes between two saves.
    static let kept = 20

    struct Owed: Sendable {
        let id: UUID
        let plan: LampWritingReview.RestorePlan
        /// The text the restore was planned in, and the page's text after it.
        let base: String
        let restored: String
        let known: [String]
        /// Its place in line, until spent or given up.
        var place: LampWritingReviewWork.Reservation?
        /// A clear since the press answered the unread words it put back.
        var clearedSince: Bool
        /// Its passages not yet recorded, by mark: a save may hold some and
        /// not others, and each is written down as one holds it.
        var pending: Set<UUID>
        /// What this device had ended as it was made: a wipe since took the
        /// writing, and no save of another is to record it.
        let since: Int
    }

    /// Passages of a restore a save holds, to write down.
    private struct Recording: Sendable {
        let restore: Owed
        let marks: Set<UUID>
    }

    private var owed: [String: [Owed]] = [:]
    private var wiped: AnyCancellable?

    private init() {
        wiped = NotificationCenter.default.publisher(for: .personalDataWiped).sink { [weak self] _ in
            MainActor.assumeIsolated { self?.forget() }
        }
    }

    private func forget() {
        for restore in owed.values.joined() { restore.place?.giveUp() }
        owed = [:]
    }

    /// A clear can land while the page is still applying the edit, before
    /// anything is owed. Each editor's press has its own start.
    fileprivate final class Press {
        let writingID: String
        var cleared = false

        init(_ writingID: String) { self.writingID = writingID }
    }

    private var presses: [Press] = []

    fileprivate func pressing(_ writingID: String) -> Press {
        let press = Press(writingID)
        presses.append(press)
        return press
    }

    fileprivate func finished(_ press: Press) {
        presses.removeAll { $0 === press }
    }

    /// Owed from now. The passages of one owed before that this one puts
    /// back too (made again after an undo, say) are this one's now.
    @discardableResult
    func owe(
        _ plan: LampWritingReview.RestorePlan, from base: String, to restored: String,
        carryingFrom known: [String], in place: LampWritingReviewWork.Reservation?, for writingID: String,
        clearedSince: Bool = false, since: Int
    ) -> UUID {
        let marks = Set(plan.marks)
        var pending = owed[writingID, default: []]
        // The same passages restored again are this one's to record, not an
        // older one's too: recorded twice, the marks a restore makes would
        // be made twice. An older one keeps what it alone put back.
        for index in pending.indices { pending[index].pending.subtract(marks) }
        for replaced in pending where replaced.pending.isEmpty { replaced.place?.giveUp() }
        pending.removeAll { $0.pending.isEmpty }
        let restore = Owed(
            id: UUID(), plan: plan, base: base, restored: restored, known: known, place: place,
            clearedSince: clearedSince, pending: marks, since: since
        )
        pending.append(restore)
        for dropped in pending.dropLast(Self.kept) { dropped.place?.giveUp() }
        owed[writingID] = Array(pending.suffix(Self.kept))
        return restore.id
    }

    func isOwed(_ id: UUID, for writingID: String) -> Bool {
        owed[writingID]?.contains { $0.id == id } ?? false
    }

    /// A passage or the whole writing was marked as reviewed.
    func cleared(for writingID: String) {
        for press in presses where press.writingID == writingID { press.cleared = true }
        guard let pending = owed[writingID] else { return }
        owed[writingID] = pending.map { restore in
            var restore = restore
            restore.clearedSince = true
            return restore
        }
    }

    /// Its save didn't commit: its place in line goes, and it waits, owed,
    /// for a later save.
    func release(_ id: UUID, for writingID: String) {
        guard let index = owed[writingID]?.firstIndex(where: { $0.id == id }) else { return }
        owed[writingID]?[index].place?.giveUp()
        owed[writingID]?[index].place = nil
    }

    /// A save of the writing committed `saved`, the writer's text being
    /// `current` (nil where it isn't known): each passage owed that the save holds is
    /// recorded, in its restore's own place in line where it still has one,
    /// else after the save's carry; one the save doesn't hold but the
    /// writing still does, or that the words can't answer for, waits; one in
    /// neither the writer has undone, and is owed no longer
    /// (`RestorePlan.settlement`). Returns once a place is filled, so the
    /// save made for a restore knows when it returns. `write`, the save's,
    /// goes on until what it records is written.
    func settle(
        writingID: String, saved: String, current: String? = nil, owedThen: Set<UUID>? = nil,
        in write: PersonalWriteDoor.Entry
    ) async {
        // One at a time, in the order the saves asked: one finishing its
        // comparison first could drop a restore an earlier save holds.
        // Those owed as this save committed (`owedThen`, where the caller
        // took them with the writer's text), not any made while it waits
        // its turn.
        let eligible = owedThen ?? owedNow(for: writingID)
        let previous = settling
        let files = OpenFiles.Hold(writing: writingID)
        let settlement = Task { [previous] in
            defer { files.end() }
            await previous?.value
            await self.settleNow(writingID: writingID, saved: saved, current: current, eligible: eligible, in: write)
            WritingReviewMarks.holdFiles(of: writingID)
        }
        settling = settlement
        await settlement.value
    }

    private var settling: Task<Void, Never>?

    /// The restores owed for a writing now, for a caller settling later to
    /// take with the writer's text, in the same turn.
    func owedNow(for writingID: String) -> Set<UUID> {
        Set(owed[writingID, default: []].map(\.id))
    }

    private func settleNow(
        writingID: String, saved: String, current: String?, eligible: Set<UUID>, in write: PersonalWriteDoor.Entry
    ) async {
        guard let pending = owed[writingID]?.filter({ eligible.contains($0.id) && $0.since == write.count }),
              !pending.isEmpty else { return }
        defer { WritingReviewMarks.hold(write) }
        let store = LibrarySyncPass.reviewStore
        // Asked off the main actor: the whole writing is compared.
        let decided = await Task.detached(priority: .userInitiated) {
            pending.map { restore -> (id: UUID, asked: Set<UUID>, record: Set<UUID>, waiting: Set<UUID>) in
                let inSaved = restore.plan.standingByMark(from: restore.restored, in: saved)
                // The writer's text unknown: nothing is taken as undone.
                let inCurrent: [UUID: LampWritingReview.RestorePlan.Standing] = current.map {
                    $0 == saved ? inSaved : restore.plan.standingByMark(from: restore.restored, in: $0)
                } ?? [:]
                let settled = LampWritingReview.RestorePlan.settlement(
                    pending: restore.pending, inSaved: inSaved, inCurrent: inCurrent
                )
                return (restore.id, restore.pending, settled.record, settled.waiting)
            }
        }.value
        var inPlace: [(LampWritingReviewWork.Reservation, Recording)] = []
        var atEnd: [Recording] = []
        for decision in decided {
            // Still owed: a settle meanwhile may have recorded it.
            guard let index = owed[writingID]?.firstIndex(where: { $0.id == decision.id }),
                  let restore = owed[writingID]?[index] else { continue }
            let marks = decision.record.intersection(restore.pending)
            if !marks.isEmpty {
                let recording = Recording(restore: restore, marks: marks)
                if let place = restore.place { inPlace.append((place, recording)) } else { atEnd.append(recording) }
                owed[writingID]?[index].place = nil
            }
            // Only what this settle weighed is decided: a passage owed again
            // meanwhile (its record failed) is still owed.
            let waiting = restore.pending.subtracting(decision.asked.subtracting(decision.waiting))
            if waiting.isEmpty {
                // Undone, nothing recorded: the line doesn't wait on it.
                if marks.isEmpty { restore.place?.giveUp() }
                owed[writingID]?.remove(at: index)
            } else {
                owed[writingID]?[index].pending = waiting
            }
        }
        for (place, recording) in inPlace {
            let filled = place.fill {
                await Self.record([recording], writingID: writingID, saved: saved, store: store)
            }
            // Its place gone by meanwhile: recorded at the end of the line.
            if !filled { atEnd.append(recording) }
        }
        guard !atEnd.isEmpty else { return }
        WritingReviewMarks.work.run {
            await Self.record(atEnd, writingID: writingID, saved: saved, store: store)
        }
    }

    /// Writes these passages to the marks file, each restore's in its whole
    /// plan's places (`only:`); any it couldn't write are owed again, for
    /// the next save.
    nonisolated private static func record(
        _ recordings: [Recording], writingID: String, saved: String, store: LampWritingReviewStore
    ) async {
        guard !recordings.isEmpty else { return }
        let written = try? store.updating(writingID: writingID) { review in
            recordings.reduce(review) {
                $0.restoringWording(
                    $1.restore.plan, from: $1.restore.base, to: $1.restore.restored, only: $1.marks,
                    remarkingUnread: !$1.restore.clearedSince, carryingFrom: $1.restore.known
                )
            }
        }
        await MainActor.run {
            guard written != nil else {
                // Owed again: into what's still owed of the same restore, if
                // any of it waits, never a second of the same.
                for recording in recordings {
                    let obligations = WritingRestoreObligations.shared
                    if let index = obligations.owed[writingID]?.firstIndex(where: { $0.id == recording.restore.id }) {
                        obligations.owed[writingID]?[index].pending.formUnion(recording.marks)
                    } else {
                        var restore = recording.restore
                        restore.place = nil
                        restore.pending = recording.marks
                        obligations.owed[writingID, default: []].append(restore)
                    }
                }
                return
            }
            WritingReviewTexts.shared.remember(saved, for: writingID)
            WritingReviewMarks.marksChanged()
        }
    }

}

/// What a writer is told when a restore can't be made, in the Mac's words.
enum WritingRestoreRefusal {
    static let edited = "This passage has been edited since the assistant changed it, so putting its wording back would take your own words with it. Mark it as reviewed instead."
    static let notKept = "Lamp did not keep what this change replaced, so there is nothing to put back. It was made before Lamp kept it, or on a device whose Lamp does not."
    static let caretOutside = "Put the caret in a passage the assistant changed, or select one, and try again."
    static let nothingSelected = "Nothing the assistant changed is inside what you have selected."
    static let moved = "The wording couldn’t be put back on the page as it stands now. Try again, or mark it as reviewed instead."
    static let unsaved = "The original wording is back, but the writing couldn’t be saved, so the assistant hasn’t been told yet. It will be once the writing saves."

    static func text(for outcome: LampWritingReview.RestoreOutcome, selecting range: NSRange) -> String? {
        switch outcome {
        case .plan: nil
        case .notExact: edited
        case .notKept: notKept
        case .nothingTouched: range.length == 0 ? caretOutside : nothingSelected
        }
    }
}

/// One per editor. Core follows and draws the marks. The phone delivers
/// them to the page and records restores through the writing's own save.
@MainActor
final class WritingReviewSession: ObservableObject {
    /// How many passages are still to read, places words were taken out
    /// among them.
    @Published private(set) var count = 0
    /// Whether any of them can be put back as it stood, as last sent.
    @Published private(set) var canRestore = false
    /// Why a restore asked for couldn't be made, nothing having changed.
    @Published var restoreRefusal: String?
    /// A restore was made and couldn't be saved yet, so it isn't recorded:
    /// it will be once a save of the writing holds it.
    @Published var restoreUnsaved = false
    /// How many of the marked ranges sent the page couldn't place (it drew
    /// the rest): a warning beside the count, not a number, since ranges
    /// aren't the count's changes; not sent again, since the same marks
    /// would split the same way. Zero once a set is drawn whole.
    @Published private(set) var unshownMarks = 0

    /// The marks as the page takes them, each time they change: the
    /// writing's Markdown with markers, or nil for none, and what each
    /// marked range would put back. The page keeps them through the
    /// writer's typing itself, so typing sends nothing.
    var onMarksChanged: ((String?, [LampWritingReview.Change?]) -> Void)?
    /// The marks last sent, for an editor that's ready late.
    private(set) var markedMarkdown: String?
    private(set) var markedChanges: [LampWritingReview.Change?] = []
    /// Has the page take in the text a restore worked out, as an edit of its
    /// own, if it still holds the text given second: answers with what it
    /// holds afterwards, or nil where it changed nothing.
    var applyRestore: (@MainActor (_ text: String, _ expected: String) async -> String?)?
    /// Saves the writing now, the restore in it: false where it couldn't be
    /// saved. A save that commits records the restore if it holds it
    /// (`WritingRestoreObligations`).
    var saveRestored: (@MainActor (PersonalWriteDoor.Entry) async -> Bool)?
    /// The open writing's saves, which share a restore's way in: its own save
    /// can have to wait its turn behind them.
    var line: WritingSaveLine?
    /// For one of a writing's files instead (`document`): writes the
    /// restored text over the file and records the restore with it, as one,
    /// since a file is written as it's saved, not through the writing's
    /// save. False where it couldn't be.
    var saveRestoredDocument: (@MainActor (
        _ plan: LampWritingReview.RestorePlan, _ base: String, _ restored: String, _ known: [String]
    ) async -> Bool)?
    /// One restore at a time: two pressed together would go through one
    /// save, and the page refuse the second's text.
    private var restoring = false

    let engine: LampWritingReviewSession
    private let root: URL
    private let work: LampWritingReviewWork
    private let texts: LampWritingReviewTexts
    private let door: PersonalWriteDoor
    /// What this device had ended before the text followed was read, which
    /// its clears and restores give.
    private var since = 0
    private let notices: AnyCancellable
    private var wiped: AnyCancellable?
    private var status: LampWritingReviewSession.ReadStatus = .off

    convenience init(store: WritingStore = .shared) {
        self.init(
            root: store.database.roots.reviewStore.rootURL, work: WritingReviewMarks.work,
            texts: WritingReviewTexts.shared.texts, cleared: WritingRestoreObligations.shared.cleared(for:),
            door: store.database.personalWrites, onWrite: { WritingReviewMarks.marksChanged(store.manager) }
        )
    }

    init(
        root: URL, work: LampWritingReviewWork, texts: LampWritingReviewTexts,
        cleared: @escaping @MainActor (String) -> Void, door: PersonalWriteDoor,
        onWrite: @escaping @MainActor () -> Void,
        hold: @escaping LampWritingReviewSession.Hold = WritingReviewMarks.hold,
        sleep: @escaping LampWritingReviewSession.Sleep = { try await Task.sleep(for: $0) }
    ) {
        self.root = root
        self.work = work
        self.texts = texts
        self.door = door
        engine = LampWritingReviewSession(
            work: work, texts: texts, hold: hold,
            clearing: { place, _ in
                if place.document == nil { cleared(place.writingID) }
                let files = OpenFiles.Hold(writing: place.writingID)
                return { write in
                    Task {
                        _ = await write.value
                        files.end()
                    }
                }
            },
            didWrite: { place in
                onWrite()
                // The Files list reads the document counts again on this.
                if place.document != nil {
                    NotificationCenter.default.post(name: .writingReviewsDidChange, object: nil)
                }
            },
            sleep: sleep
        )
        // Wake the follow's own poll so a notice can't race it with a second read.
        notices = NotificationCenter.default.publisher(for: .writingReviewsDidChange)
            .sink { @Sendable [weak engine] _ in
                if Thread.isMainThread {
                    MainActor.assumeIsolated { engine?.checkNow() }
                } else {
                    Task { @MainActor in engine?.checkNow() }
                }
            }
        engine.onShown = { [weak self] in self?.publish($0) }
        wiped = NotificationCenter.default.publisher(for: .personalDataWiped).sink { [weak self] _ in
            MainActor.assumeIsolated {
                if let self, let place = self.engine.key { texts.forget(place) }
            }
        }
    }

    func follow(
        writingID: String, document: String? = nil, text: String, isShown: Bool, hasMarks: Bool = true, since: Int
    ) async {
        self.since = since
        await engine.follow(
            writingID: writingID, document: document, text: text, libraryRootURL: root, isShown: isShown, hasMarks: hasMarks
        )
    }

    func textChanged(_ text: String) {
        engine.textChanged(text)
    }

    private func publish(_ shown: LampWritingReviewSession.Shown) {
        status = shown.status
        if count != shown.count { count = shown.count }
        guard let delivery = shown.delivery else { return }
        markedMarkdown = delivery.markedMarkdown
        markedChanges = delivery.changes
        let restorable = delivery.changes.contains { $0 != nil }
        if canRestore != restorable { canRestore = restorable }
        if markedMarkdown == nil { marksDrawn() }
        onMarksChanged?(markedMarkdown, markedChanges)
    }

    /// The page drew some of the marks and couldn't place `unshown`.
    func marksPartlyDrawn(unshown: Int) {
        if unshownMarks != unshown { unshownMarks = unshown }
    }

    func marksDrawn() {
        if unshownMarks != 0 { unshownMarks = 0 }
    }

    func marksRejected() {
        // Refused whole: the page's text wasn't this one's, so what it
        // couldn't place before says nothing about the marks resent.
        if unshownMarks != 0 { unshownMarks = 0 }
        engine.marksRejected()
    }

    func refreshMarks() {
        engine.marksStale()
    }

    // MARK: - Clearing

    /// A block's ✓ takes marks off the page at once and needs an answer
    /// even if nothing changed. A selection leaves the page alone.
    @discardableResult
    func clear(
        markedMarkdown marked: String, pageText: String? = nil, answersPage: Bool = false, wholeBlock: Bool = false
    ) -> LampWritingReviewSession.Write? {
        clearing { [engine] in
            engine.clear(markedMarkdown: marked, pageText: pageText, wholeBlock: wholeBlock, answersPage: answersPage)
        }
    }

    @discardableResult
    func clearAll() -> LampWritingReviewSession.Write? {
        clearing { [engine] in engine.clearAll() }
    }

    /// Through the door before the engine takes a place on the line. With a
    /// wipe under way the clear waits for how it ends, and goes with the
    /// marks if it commits.
    private func clearing(
        _ clear: @escaping @MainActor () -> LampWritingReviewSession.Write?
    ) -> LampWritingReviewSession.Write? {
        switch door.enter(since: since) {
        case .enter(let write): return Self.clearing(in: write, clear)
        case .refused:
            // The page took the marks off as it was pressed.
            engine.marksStale()
            return nil
        case .wait:
            let place = engine.key
            Task { [door, since, weak self] in
                guard let write = try? await door.entry(since: since) else { return }
                guard let self, engine.key == place else { return write.end() }
                _ = Self.clearing(in: write, clear)
            }
            return nil
        }
    }

    private static func clearing(
        in write: PersonalWriteDoor.Entry, _ clear: @MainActor () -> LampWritingReviewSession.Write?
    ) -> LampWritingReviewSession.Write? {
        guard let cleared = clear() else {
            write.end()
            return nil
        }
        Task {
            _ = await cleared.value
            write.end()
        }
        return cleared
    }

    // MARK: - Restoring

    private enum Planned {
        case plan(LampWritingReviewSession.PageRestore)
        case refused(String)
    }

    /// A preview names its own marks. A range widened to a whole link by
    /// the page could take the change beside it too.
    @discardableResult
    func restore(changeID: String, pageText: String?) -> Task<Void, Never>? {
        guard !LampWritingReview.Change.marks(in: changeID).isEmpty else { return nil }
        return restore(in: pageText ?? engine.text) { engine in
            guard let restore = await engine.pageRestore(ids: changeID, pageText: pageText) else {
                return .refused(WritingRestoreRefusal.edited)
            }
            return .plan(restore)
        }
    }

    /// A selection asks for every change it touches, or none.
    @discardableResult
    func restore(markedMarkdown marked: String, pageText: String?) -> Task<Void, Never>? {
        let base: String
        let range: NSRange
        if let pageText, let found = LampWritingReview.markedRange(in: marked, of: pageText) {
            base = pageText
            range = found
        } else if let found = LampWritingReview.markedRange(in: marked, of: engine.text) {
            base = engine.text
            range = found
        } else {
            refuseRestore(WritingRestoreRefusal.moved)
            return nil
        }
        return restore(in: base) { engine in
            guard let outcome = await engine.restoring(range, in: base) else {
                return .refused(WritingRestoreRefusal.moved)
            }
            guard case let .plan(plan) = outcome else {
                let asked = LampWritingReviewMarkdown.takingInSyntax(range, of: base)
                return .refused(WritingRestoreRefusal.text(for: outcome, selecting: asked) ?? WritingRestoreRefusal.edited)
            }
            return .plan(.init(base: base, restored: plan.applied(to: base), plan: plan))
        }
    }

    /// The page makes the edit itself, so the writer can undo it and
    /// nothing typed meanwhile is overwritten. Hold the app open through
    /// the save and keep the restore owed if that save fails.
    private func restore(
        in base: String, planning: @escaping @MainActor (LampWritingReviewSession) async -> Planned
    ) -> Task<Void, Never>? {
        guard !restoring, status != .off, let key = engine.key, let applyRestore else { return nil }
        restoring = true
        let press = key.document == nil ? WritingRestoreObligations.shared.pressing(key.writingID) : nil
        engine.holds(base)
        let known = texts.known(for: key)
        let background = UIApplication.shared.beginBackgroundTask(withName: "Restore wording")
        let files = OpenFiles.Hold(writing: key.writingID)
        return Task { [weak self] in
            defer {
                files.end()
                if let press { WritingRestoreObligations.shared.finished(press) }
                self?.restoring = false
                if background != .invalid { UIApplication.shared.endBackgroundTask(background) }
            }
            guard let self, engine.key == key else { return }
            let planned = await planning(engine)
            guard engine.key == key else { return }
            switch planned {
            case .refused(let why): refuseRestore(why)
            case .plan(let restore):
                await makeRestore(restore, for: key, known: known, press: press, applyRestore: applyRestore)
            }
        }
    }

    private func makeRestore(
        _ restore: LampWritingReviewSession.PageRestore, for key: LampWritingReviewPlace, known: [String],
        press: WritingRestoreObligations.Press?,
        applyRestore: @MainActor (String, String) async -> String?
    ) async {
        // Before a place in line, and held until its own save is done, which
        // it's handed to.
        let write: PersonalWriteDoor.Entry
        do { write = try await door.entry(since: since) } catch {
            if error as? PersonalWriteEnded != .wiped, engine.key == key { refuseRestore(error.localizedDescription) }
            return
        }
        defer { write.end() }
        let line = line
        let inLine = line.flatMap { line in write.handOn().map(line.hold) }
        defer { if let inLine { line?.release(inLine) } }
        let writingID = key.writingID
        let base = restore.base
        let plan = restore.plan
        // Reserve before the page edits, ahead of its save's carry and
        // any later clear of the same document.
        let place = work.reserve()
        let save = saveRestoredDocument
        let saveProse = saveRestored
        guard let restored = await applyRestore(restore.restored, base) else {
            place.giveUp()
            if engine.key == key { refuseRestore(WritingRestoreRefusal.moved) }
            return
        }
        // Once the page made the edit it belongs to the original place,
        // even if the editor has since followed another document.
        if engine.key == key { engine.holds(restored) }
        else { texts.remember(restored, for: key) }
        if key.document != nil {
            let saved = await withCheckedContinuation { (continuation: CheckedContinuation<Bool, Never>) in
                let filled = place.fill { [door] in
                    // The line runs on its own, as no part of this write.
                    let done = await door.run(as: write) { await save?(plan, base, restored, known) ?? false }
                    continuation.resume(returning: done)
                }
                if !filled { continuation.resume(returning: false) }
            }
            if !saved, engine.key == key { restoreUnsaved = true }
            return
        }
        // Owed before the save is asked for, so whichever save holds it first
        // records it: recorded in the file it was planned from, though marks
        // are turned off meanwhile, since the edit is made.
        let owed = WritingRestoreObligations.shared.owe(
            plan, from: base, to: restored, carryingFrom: known, in: place, for: writingID,
            clearedSince: press?.cleared ?? false, since: write.count
        )
        let saved = await saveProse?(write) ?? false
        guard WritingRestoreObligations.shared.isOwed(owed, for: writingID) else { return }
        // Not recorded by its own save: the line doesn't wait on it.
        WritingRestoreObligations.shared.release(owed, for: writingID)
        if !saved, engine.key == key { restoreUnsaved = true }
    }

    /// The selection stood in no change, as the page has them.
    func refuseNothingSelected(caret: Bool) {
        refuseRestore(caret ? WritingRestoreRefusal.caretOutside : WritingRestoreRefusal.nothingSelected)
    }

    /// Said to the writer, and the marks sent again, so a change the page
    /// still offered that can't be put back is offered no longer.
    private func refuseRestore(_ why: String) {
        restoreRefusal = why
        engine.marksStale()
    }
}

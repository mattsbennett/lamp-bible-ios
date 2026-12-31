//
//  DevotionalView.swift
//  Lamp Bible
//
//  Created by Claude on 2025-01-15.
//

import LampCore
import LampModuleKit
import SwiftUI

/// A writing's saves, one after another, the write made as the view goes
/// among them. One asked for while another ran used to be dropped, and with
/// it the edits made after the running save took its text: typing on after
/// an autosave began, then leaving or putting the app away, lost the typing.
/// Now it waits its turn.
@MainActor
final class WritingSaveLine {
    private var last: Task<Void, Never>?
    private var pending = 0
    private(set) var snapshots = 0
    /// The newest snapshot stored, and the newest revision a save stored as.
    private(set) var storedSnapshot = 0
    private(set) var storedRevision: Int?

    /// A save is running, or waiting its turn.
    var isBusy: Bool { pending > 0 }

    /// A number for text taken to be saved, in the order taken: a later one
    /// holds whatever an earlier one did.
    func takeSnapshot() -> Int {
        snapshots += 1
        return snapshots
    }

    /// Puts `save` in line, to run once every save before it has finished.
    /// The line is free again as the last `save` ends, before anything
    /// waiting on it resumes. It runs whether or not the view is still there.
    @discardableResult
    func enqueue(_ save: @escaping @MainActor () async -> DevotionalView.WriteOutcome) -> Task<DevotionalView.WriteOutcome, Never> {
        schedule(save)
    }

    /// In line with the saves, as a recovery copies only the files its draft
    /// names by then. `turnedAway` where the door refuses it, and `add` never runs.
    func addMedia(
        turnedAway: @escaping @MainActor () -> Void = {},
        _ add: @escaping @MainActor (PersonalWriteDoor.Entry) async -> Void
    ) {
        switch enterNow() {
        case .enter(let write): addMedia(in: write, add)
        case .refused(let why):
            refused(why)
            turnedAway()
        case .wait:
            // Neither in line nor waited for until it's through the door.
            let files = holdFiles()
            Task {
                defer { files.end() }
                do { addMedia(in: try await enter(), add) } catch {
                    refused(error)
                    turnedAway()
                }
            }
        }
    }

    private func addMedia(
        in write: PersonalWriteDoor.Entry, _ add: @escaping @MainActor (PersonalWriteDoor.Entry) async -> Void
    ) {
        let key = hold(write)
        _ = schedule {
            await add(write)
            self.release(key)
        }
    }

    /// What came of adding something to the page. `unknown` where it was sent
    /// and the page never said: it may be there, or be there later.
    enum Inserted {
        case placed, refused, unknown

        /// What's said over the writing, where no sheet is up to say it. Never
        /// an offer to add what may be there already.
        func notice(sheetIsUp: Bool = false) -> LampToast? {
            switch self {
            case .refused where !sheetIsUp:
                LampToast(
                    title: "Not Added", message: "The writing couldn’t take what you were adding. Please add it again.",
                    systemImage: "exclamationmark.circle.fill", isError: true, seconds: 8
                )
            case .unknown:
                LampToast(
                    title: "Check Your Writing",
                    message: "It’s slow to respond, so what you added may still appear. Look for it before adding it again.",
                    systemImage: "exclamationmark.circle.fill", seconds: 8
                )
            case .placed, .refused: nil
            }
        }
    }

    /// Saves a file and has the page place it in the text, then says whether
    /// the page took it. Nothing is copied for a page that takes none.
    /// Turned away, there's no writing left to add it to. Every save waits
    /// behind this, and a wipe too, so the page has only `seconds` to answer
    /// each time. Where writing isn't set up it's refused at once, and what
    /// was to be added stays with whoever asked.
    func insertMedia(
        store: WritingStore, within seconds: Double = 5, page: @escaping @MainActor () -> TipTapEditorCoordinator?,
        listed media: Binding<[DevotionalMediaReference]?>,
        save: @escaping @MainActor (String, PersonalWriteDoor.Entry) async throws -> DevotionalMediaReference,
        place: @escaping @MainActor (TipTapEditorCoordinator, DevotionalMediaReference, @escaping (Bool) -> Void) -> Void,
        finished: @escaping @MainActor (Inserted) -> Void
    ) {
        do { try store.database.requireClaimed(.devotional) } catch {
            stopIfNotReady(error)
            return finished(.refused)
        }
        addMedia(turnedAway: { finished(.placed) }) { write in
            guard let page = page(), await page.answers(within: seconds) else { return finished(.refused) }
            let ref: DevotionalMediaReference
            do { ref = try await save(UUID().uuidString, write) } catch {
                print("[DevotionalView] Error saving media: \(error)")
                self.stopIfNotReady(error)
                return finished(.refused)
            }
            media.wrappedValue = (media.wrappedValue ?? []) + [ref]
            let placed: Bool? = await TipTapEditorCoordinator.answer(within: seconds) { place(page, ref, $0) }
            if placed == false { media.wrappedValue?.removeAll { $0.id == ref.id } }
            finished(placed.map { $0 ? .placed : .refused } ?? .unknown)
        }
    }

    // MARK: The door

    /// What this device had ended before the writing was read. Every save
    /// gives it, so none lands after a wipe, however long it was in line.
    let since: Int
    private let door: PersonalWriteDoor
    /// Writes that went through the door before joining the line. What's
    /// ahead of one in line joins it: waiting at a door shut meanwhile, it
    /// would hold up the very write the wipe is waiting for.
    private var held: [UUID: PersonalWriteDoor.Entry] = [:]

    /// Keeps `write` inside until released, for what's ahead in line.
    func hold(_ write: PersonalWriteDoor.Entry) -> UUID {
        let key = UUID()
        held[key] = write
        return key
    }

    func release(_ key: UUID) { held.removeValue(forKey: key)?.end() }

    /// A way in for a save whose turn has come.
    func enter() async throws -> PersonalWriteDoor.Entry {
        guard !access.isOver else { throw PersonalWriteEnded.wiped }
        for write in held.values { if let joined = write.handOn() { return joined } }
        return try await door.entry(since: since)
    }

    func enterNow() -> PersonalWriteDoor.Answer {
        guard !access.isOver else { return .refused(.wiped) }
        for write in held.values { if let joined = write.handOn() { return .enter(joined) } }
        return door.enter(since: since)
    }

    /// The door's refusal is no failure: nothing is tried again, kept
    /// beside, or put back.
    @discardableResult
    func refused(_ error: Error) -> DevotionalView.WriteOutcome {
        if stopIfNotReady(error) { return .failed }
        guard let why = error as? PersonalWriteEnded else { return .failed }
        switch why {
        case .wiped: access.end()
        case .unfinished: access.stopUnfinished(holdingText: true)
        }
        return .ended
    }

    /// Stops the editor where writing isn't set up to be saved, which trying
    /// again soon won't change. What was typed is still unsaved.
    @discardableResult
    func stopIfNotReady(_ error: Error) -> Bool {
        guard let why = error as? ModuleDatabase.KindNotReady else { return false }
        access.stop(why)
        return true
    }

    /// Puts the writing back from the text its open view holds. Set while the
    /// view is there: once the row has gone, nothing else has the words.
    /// Given the writing asked for, which the view may no longer show.
    var putBack: (@MainActor (String, PersonalWriteDoor.Entry) async -> DevotionalView.WriteOutcome)?

    /// Asks the view to put the writing back, in its turn and as part of
    /// `write`, for a document saved beside it.
    @discardableResult
    func bringBack(_ writingID: String, in write: PersonalWriteDoor.Entry) async -> DevotionalView.WriteOutcome {
        guard putBack != nil, let inside = write.handOn() else { return .ended }
        return await run {
            await self.door.run(as: inside) { await self.putBack?(writingID, inside) ?? .ended }
        }
    }

    // MARK: Its documents

    /// The ID `writingID` is saved under now. A recovery gives this line's
    /// writing another.
    func home(of writingID: String) -> String { links(from: writingID)?.new ?? writingID }

    /// How a document beside `writingID` goes with it to its new ID. Nil if a
    /// recovery hasn't given it one.
    func links(from writingID: String) -> LampDocumentLinks? {
        documentLinks.flatMap { LampExactID.same(writingID, $0.old) ? $0 : nil }
    }

    /// Set before `recovery`, as soon as the writing is there. A document
    /// saved while others are still being taken along goes straight to it.
    /// The rest waits for `recovery`, which the view follows as it's set.
    /// The same for every document, until `renewLinks`.
    private var documentLinks: LampDocumentLinks?

    /// Not on the main thread: it copies pictures.
    private static func makeLinks(from old: String, to new: String, store: WritingStore) async -> LampDocumentLinks {
        await Task.detached(priority: .userInitiated) {
            LampDocumentLinks(
                from: old, to: new, inLibraryAt: store.database.phone.library.rootURL,
                documents: store.database.roots.documentStore
            )
        }.value
    }

    /// Makes them again, once `links` didn't fit what's at the new writing. A
    /// move may have copied a picture there since, under another name than
    /// they give it. Call it inside a write, so that a wipe waits for it.
    func renewLinks(_ links: LampDocumentLinks, store: WritingStore) async {
        guard documentLinks === links else { return }
        let made = await Self.makeLinks(from: links.old, to: links.new, store: store)
        if documentLinks === links { documentLinks = made }
    }

    /// The writing this line's own view is counted open as.
    var countedAs: LampExactID?

    /// Whether a document taken along leaves nothing behind. Another window
    /// with the writing open still shows the old one, and would say it was
    /// deleted on another device.
    func takesOld(_ links: LampDocumentLinks) -> Bool {
        let old = LampExactID(links.old)
        return DevotionalView.openWritings[old, default: 0] <= (countedAs == old ? 1 : 0)
    }

    /// Those the person has saved or taken there. One missing since was
    /// deleted there.
    private var savedAtHome: Set<String> = []

    func saved(document name: String, beside id: String) {
        if let documentLinks, LampExactID.same(id, documentLinks.new) { savedAtHome.insert(name) }
    }

    func hasSavedAtHome(document name: String) -> Bool { savedAtHome.contains(name) }

    /// The documents being saved beside the writing. If it's recovered
    /// meanwhile they go with it, and the others can't.
    private var savingDocuments: [String: Int] = [:]
    private(set) var leftDocuments: LeftDocuments?

    enum LeftDocuments {
        /// They follow as sync next runs with the old writing closed.
        case follow
        case stay
    }

    /// Those saved while the writing couldn't be put back, or the library
    /// told. A recovery takes them along too.
    private var waitingDocuments: Set<String> = []

    func waits(document name: String) { waitingDocuments.insert(name) }

    func isSaving(document name: String) -> Bool { savingDocuments[name] != nil }

    func began(document name: String) { savingDocuments[name, default: 0] += 1 }

    func ended(document name: String) {
        let left = (savingDocuments[name] ?? 1) - 1
        savingDocuments[name] = left > 0 ? left : nil
    }

    /// A wipe took the writing, and with it what this line remembers of it.
    func end() {
        access.end()
        recovery = nil
        documentLinks = nil
        keptCopy = nil
        keptText = nil
    }

    private func schedule<T: Sendable>(_ save: @escaping @MainActor () async -> T) -> Task<T, Never> {
        let before = last
        pending += 1
        let files = holdFiles()
        let task = Task { @MainActor in
            defer { files.end() }
            _ = await before?.value
            #if DEBUG && targetEnvironment(simulator)
            await StudyUITestLibrary.saves?.pass()
            #endif
            let outcome = await save()
            self.pending -= 1
            return outcome
        }
        last = Task { _ = await task.value }
        return task
    }

    @discardableResult
    func run(_ save: @escaping @MainActor () async -> DevotionalView.WriteOutcome) async -> DevotionalView.WriteOutcome {
        await enqueue(save).value
    }

    /// A snapshot taken on the way out can still name the revision before
    /// an autosave. Choose the base only when the write reaches its turn.
    func base(over opened: Int?) -> Int? {
        [opened, storedRevision].compactMap { $0 }.max()
    }

    /// The view takes its last snapshot before going away. Only when its
    /// turn comes do we know which revision or kept copy it should follow.
    ///
    /// `carry` takes its place in line with the write it's part of: now, or
    /// when its turn comes if a wipe under way keeps it at the door.
    func enqueueLeaving(
        over opened: Int?, text: String,
        carry reserve: @escaping @MainActor (PersonalWriteDoor.Entry) -> LampWritingReviewWork.Carry?,
        write: @escaping @MainActor (Int?, KeptCopy?, Int, LampWritingReviewWork.Carry?) async -> DevotionalView.WriteOutcome
    ) -> Task<DevotionalView.WriteOutcome, Never> {
        let snapshot = takeSnapshot()
        var inside: UUID?
        var early: LampWritingReviewWork.Carry?
        if case .enter(let entry) = enterNow() {
            inside = hold(entry)
            early = reserve(entry)
        }
        return enqueue { [inside, early] in
            defer { if let inside { self.release(inside) } }
            let entry: PersonalWriteDoor.Entry
            do { entry = try await self.enter() } catch {
                early?.reservation.giveUp()
                return self.refused(error)
            }
            return await self.door.run(as: entry) {
                await self.leave(
                    snapshot, over: opened, text: text, carry: inside == nil ? reserve(entry) : early, write: write
                )
            }
        }
    }

    private func leave(
        _ snapshot: Int, over opened: Int?, text: String, carry: LampWritingReviewWork.Carry?,
        write: @MainActor (Int?, KeptCopy?, Int, LampWritingReviewWork.Carry?) async -> DevotionalView.WriteOutcome
    ) async -> DevotionalView.WriteOutcome {
        // Kept as a copy already, this very text.
        let keptCopy: WritingSaveLine.KeptCopy?
        switch keptText(snapshot, text) {
        case .holds:
            carry?.reservation.giveUp()
            return .keptCopy
        case .unknown: keptCopy = nil
        case .after: keptCopy = self.keptCopy
        }
        // A save that took its text later is stored already.
        if isSuperseded(snapshot) {
            carry?.reservation.giveUp()
            return storedRevision.map { .saved($0) } ?? .failed
        }
        let outcome = await write(base(over: opened), keptCopy, snapshot, carry)
        if case .saved(let committed) = outcome { stored(snapshot, as: committed) }
        return outcome
    }

    /// The text alone cannot tell whether details or attachments changed
    /// while a save was in flight.
    struct Edit: Equatable {
        let writing: Devotional
        let markdown: String
        /// What the text is an edit of.
        let opened: Devotional.Opened

        func matches(_ other: Edit) -> Bool {
            LampExactID.same(writing.id, other.writing.id) && markdown.utf8.elementsEqual(other.markdown.utf8)
        }
    }

    // The page can still report keystrokes after the view disappears.
    // Only that final page read can update the text captured for Copy Text.
    @MainActor final class Departure {
        private(set) var edit: Edit

        init(_ edit: Edit) { self.edit = edit }

        func received(_ markdown: String) {
            edit = Edit(writing: edit.writing, markdown: markdown, opened: edit.opened)
        }
    }

    // The first refusal can land after the editor has closed. Keep the
    // last text in its own scene until the writer copies or discards it.
    @MainActor @Observable final class Unstored {
        private(set) var edits: [Edit] = []
        /// Those of a writing that can still be edited, whose closing save
        /// failed. A later save by the same view has the words.
        private struct Failed {
            let edit: Edit
            let line: WritingSaveLine
            /// The last taken as the view went.
            let snapshot: Int
            @MainActor var isSavedSince: Bool { line.storedSnapshot > snapshot }
        }
        private var failed: [Failed] = []

        /// Those whose writing wasn't set up to be saved.
        private var notReady: [(edit: Edit, why: ModuleDatabase.KindNotReady)] = []

        func isFailure(_ edit: Edit) -> Bool { failed.contains { $0.edit.matches(edit) } }

        func notice(for edit: Edit, unfinished: Bool) -> String {
            let title = edit.writing.meta.title
            if let why = notReady.first(where: { $0.edit.matches(edit) })?.why {
                return "Your last changes to “\(title)” couldn’t be saved. \(why.notice(holdingText: true))"
            }
            if isFailure(edit) {
                return "Your last changes to “\(title)” couldn’t be saved. You can still copy your text."
            }
            if unfinished {
                return "Lamp hasn’t finished clearing this device, so your changes to “\(title)” can’t be saved. You can still copy your text."
            }
            return "“\(title)” can no longer be edited in this module. You can still copy your text."
        }

        var next: Edit? {
            edits.first { edit in
                DevotionalView.openWritings[LampExactID(edit.writing.id)] == nil
                    && !failed.contains { $0.edit.matches(edit) && $0.isSavedSince }
            }
        }

        func remove(_ edit: Edit) {
            edits.removeAll { $0.matches(edit) }
            failed.removeAll { $0.edit.matches(edit) }
            notReady.removeAll { $0.edit.matches(edit) }
        }

        /// A wipe took what they were edits of.
        func forget() {
            edits = []
            failed = []
            notReady = []
        }

        private func retain(_ edit: Edit, failed: Failed? = nil, notReady: ModuleDatabase.KindNotReady? = nil) {
            guard failed?.isSavedSince != true, !edits.contains(where: { $0.matches(edit) }) else { return }
            edits.append(edit)
            if let failed { self.failed.append(failed) }
            if let notReady { self.notReady.append((edit, notReady)) }
        }

        /// `closing` is the save made as the view went, whose failure leaves
        /// the words nowhere else.
        @discardableResult
        func retainIfStopped(
            _ line: WritingSaveLine, dirty: Bool, closing: Task<DevotionalView.WriteOutcome, Never>? = nil,
            departure: Departure
        ) -> Task<Void, Never>? {
            guard !line.access.isOver else { return nil }
            if line.access.stopped != nil {
                if dirty { retain(departure.edit, notReady: line.access.notReady) }
                return nil
            }
            guard line.isBusy || closing != nil else { return nil }
            let snapshot = line.snapshots
            return Task {
                let failed = await closing?.value == .failed
                // Before a later save can take in more.
                let edit = departure.edit
                await line.drained()
                guard !line.access.isOver else { return }
                if line.access.stopped != nil {
                    retain(departure.edit, notReady: line.access.notReady)
                } else if failed {
                    retain(edit, failed: .init(edit: edit, line: line, snapshot: snapshot))
                }
            }
        }
    }

    @MainActor @Observable final class Access {
        private(set) var editable: Bool?
        private(set) var failure: String?
        private var reason: String?
        /// Writing isn't set up. Apart from the other reasons to stop, since a
        /// later check can find that it is.
        private(set) var notReady: ModuleDatabase.KindNotReady?
        /// Why nothing typed can be saved, said over words that are only here.
        var stopped: String? { reason ?? notReady?.notice(holdingText: true) }
        /// A wipe took the writing: nothing to save, and nothing to say.
        private(set) var isOver = false
        var isStopped: Bool { stopped != nil || isOver }
        var canType: Bool { !isStopped && editable != false }
        var canEdit: Bool { !isStopped && editable == true }
        /// Whether asking again could find that the writing can be edited.
        var canAskAgain: Bool { reason == nil && !isOver && (failure != nil || notReady != nil) }

        var message: String? {
            stopped ?? failure ?? (editable == false ? "This writing is read-only." : nil)
        }

        func check(_ read: () async throws -> (editable: Bool, name: String?)) async -> String? {
            do {
                let result = try await read()
                guard !Task.isCancelled else { return nil }
                editable = result.editable
                failure = nil
                notReady = nil
                return result.name
            } catch let why as ModuleDatabase.KindNotReady {
                if !Task.isCancelled { stop(why) }
                return nil
            } catch {
                guard !Task.isCancelled else { return nil }
                failure = "Couldn’t check whether this writing can be edited."
                return nil
            }
        }

        func mode(for requested: DevotionalViewMode) -> DevotionalViewMode {
            isStopped && requested == .edit ? .read : requested
        }

        func stop(_ cause: WritingStore.StopReason) {
            let reason = switch cause {
            case .readOnly: "This writing is read-only."
            case .moduleDeleted: "This module was deleted here."
            case .writingDeleted: "This writing was deleted on \(LibrarySyncPass.here)."
            }
            self.reason = Self.notice(reason)
        }

        func stop(_ why: ModuleDatabase.KindNotReady) {
            guard !isOver else { return }
            notReady = why
            failure = nil
        }

        /// Said over words that are only on screen.
        static func notice(_ reason: String) -> String {
            "\(reason) Your changes can’t be saved. Copy your text before leaving."
        }

        func stopUnfinished(holdingText: Bool) {
            // Known to hold text already, whatever is asked later.
            guard reason == nil || holdingText else { return }
            reason = PersonalWriteEnded.notice(holdingText: holdingText)
        }

        func end() {
            isOver = true
            reason = nil
            notReady = nil
            failure = nil
        }
    }

    let access = Access()
    private var discardedEmptyDraft = false
    /// What this device had deleted when the row was last known to be stored:
    /// before the writing was read, or before a copy was taken in or saved.
    /// One deleted here and brought back since is the copy held now.
    private var openedAfter: Int
    var moduleName: String?
    private(set) var recovery: LampWritingRecovery?
    private var recoverySnapshot: Int?
    private static var reserved = Set<LampExactID>()
    private var reservation: LampExactID?
    private let writingID: String?

    /// The writing this line saves, under the ID its next save takes, and
    /// one a recovery is saving it under now.
    var openFiles: OpenFiles.Held {
        let ids = [recovery?.writing.id ?? writingID, reservation?.string, documentLinks?.new]
        return .init(writings: Set(ids.compactMap { $0 }))
    }

    /// For work that can go on after the view closes.
    func holdFiles() -> OpenFiles.Hold {
        OpenFiles.Hold { self.openFiles }
    }

    init(moduleId: String? = nil, writingID: String? = nil, store: WritingStore = .shared, openedAfter: Int, since: Int) {
        self.writingID = writingID
        self.since = since
        self.openedAfter = openedAfter
        door = store.database.personalWrites
    }

    /// The stored copy, read or saved after `deletions`, is the one held now.
    func holdsStoredCopy(after deletions: Int) { openedAfter = max(openedAfter, deletions) }

    func didRecover(_ snapshot: Int) -> Bool { recoverySnapshot == snapshot }

    /// Where the writing opened as `opened` is saved now.
    func current(_ opened: AppNavigator.OpenWriting) -> AppNavigator.OpenWriting {
        recovery.map { .init(id: $0.writing.id, module: WritingCollection.id) } ?? opened
    }

    private func reserve(_ id: String) -> Bool {
        let key = LampExactID(id)
        guard DevotionalView.openWritings[key] == nil, Self.reserved.insert(key).inserted else { return false }
        reservation = key
        return true
    }

    func pageText(_ text: String) -> String {
        recovery?.updatingLinks(in: text) ?? text
    }

    /// The same for a document of the writing, which can use a picture that
    /// the writing's own text doesn't.
    func documentText(_ text: String) -> String { documentLinks?.relinked(text) ?? text }

    /// A snapshot can already be queued when recovery changes the ID.
    func followingRecovery(_ edit: Edit) -> Edit {
        guard let recovery, !LampExactID.same(edit.writing.id, recovery.writing.id) else { return edit }
        var writing = edit.writing
        writing.meta.id = recovery.writing.id
        writing.meta.lastModified = storedRevision
        writing.meta.title = recovery.updatingLinks(in: writing.meta.title)
        writing.meta.subtitle = writing.meta.subtitle.map(recovery.updatingLinks)
        let text = recovery.updatingLinks(in: edit.markdown), opened = edit.opened.updatingLinks(recovery.updatingLinks)
        // The same text was taken once, before its links were updated.
        try? writing.take(text, from: opened)
        writing.media = DevotionalMediaReference.list(fromJSON: recovery.writing.mediaJSON)
        return Edit(writing: writing, markdown: text, opened: opened)
    }

    /// Advance the line's base before another save can take its turn.
    /// `puttingBack` where the row is known to have gone.
    func saveHeld(
        _ edit: Edit, moduleId: String, over base: Int?, snapshot: Int, puttingBack: Bool = false,
        store: WritingStore = .shared,
        liveMedia: (@MainActor () -> [DevotionalMediaReference]?)? = nil,
        beforeStop: @escaping @MainActor () async -> Void = {}
    ) async throws -> ModuleDatabase.HeldWritingSave {
        guard !access.isOver else { throw PersonalWriteEnded.wiped }
        guard access.stopped == nil else { return .notStored }
        let current = followingRecovery(edit)
        let owner = recovery == nil ? moduleId : WritingCollection.id
        let revision = LampExactID.same(current.writing.id, edit.writing.id) ? base : storedRevision
        let deletions = door.deletions
        let result: ModuleDatabase.HeldWritingSave
        do {
            result = puttingBack
                ? try await store.putBack(current.writing, moduleId: owner, over: revision, openedAfter: openedAfter,
                                          since: since, stopped: { reason in
                                              await beforeStop()
                                              self.access.stop(reason)
                                          })
                : try await store.saveHeld(current.writing, moduleId: owner, over: revision, openedAfter: openedAfter, since: since)
        } catch {
            defer {
                if let reservation { Self.reserved.remove(reservation) }
                reservation = nil
            }
            switch error {
            case LampLibraryError.moduleNotFound, LampLibraryError.invalidPersonalContent: break
            default: throw error
            }
            // Core saves the draft under a new ID, with copies of the files
            // it lists.
            var draft = current.writing
            if let liveMedia { draft.media = liveMedia() }
            let recovered = try await store.recover(
                draft, moduleId: owner, over: revision, openedAfter: openedAfter, since: since,
                after: error, stopped: { reason in
                    await beforeStop()
                    self.access.stop(reason)
                },
                reserving: { id in await self.reserve(id) }
            )
            guard let saved = recovered else {
                if !discardedEmptyDraft { recoverySnapshot = snapshot }
                discardedEmptyDraft = true
                return .notStored
            }
            let links = await Self.makeLinks(from: draft.id, to: saved.writing.id, store: store)
            var going = Set(savingDocuments.keys)
            documentLinks = links
            savedAtHome = []
            // One being saved goes as its save ends. One saved at its new
            // home meanwhile has newer words there than this would take, or
            // has been deleted there since.
            for name in waitingDocuments.subtracting(going) {
                if !savedAtHome.contains(name),
                   await !WritingDocuments.takeAlong(name, from: links.old, self, store: store, since: since),
                   !savedAtHome.contains(name), !isSaving(document: name) { continue }
                going.insert(name)
            }
            leftDocuments = await Task.detached { [going] () -> LeftDocuments? in
                let documents = try? store.database.readRoots.documentStore.documents(writingID: links.old)
                guard documents?.contains(where: { !going.contains($0.name) }) == true else { return nil }
                return store.movesDocuments ? .follow : .stay
            }.value
            waitingDocuments = []
            recoverySnapshot = snapshot
            recovery = saved
            keptCopy = nil
            storedRevision = nil
            result = .saved(Int(saved.writing.lastModified!.timeIntervalSince1970))
        }
        switch result {
        case .saved(let second), .putBack(let second):
            stored(snapshot, as: second)
            holdsStoredCopy(after: deletions)
            waitingDocuments = []
            NotificationCenter.default.post(name: .writingPageSaved, object: current.writing.writingPin(moduleID: owner).id)
        // Deleted here, and it stays so. The words are the person's to copy.
        case .notStored:
            await beforeStop()
            access.stop(.writingDeleted)
        case .newer: break
        }
        return result
    }

    /// Wait for queued edits, including any added while waiting. A save
    /// starting during the read invalidates it even if it also finished.
    func load(id: String, moduleId: String, store: WritingStore = .shared) async -> Devotional? {
        while true {
            await drained()
            let before = last
            let stored = await Task.detached(priority: .userInitiated) {
                let read = try? await store.writing(id: id, in: moduleId)?.toDevotional()
                await store.afterRefreshRead(read)
                return read
            }.value
            if before == last { return stored }
        }
    }

    /// Snapshot `snapshot` is stored, as `revision`.
    func stored(_ snapshot: Int, as revision: Int) {
        storedSnapshot = max(storedSnapshot, snapshot)
        storedRevision = max(storedRevision ?? revision, revision)
    }

    /// A later snapshot is stored already, holding all of this one: writing
    /// this one would put older text back over it.
    func isSuperseded(_ snapshot: Int) -> Bool { storedSnapshot > snapshot }

    /// Once no save is running or waiting.
    func drained() async {
        while isBusy, let task = last { _ = await task.value }
    }

    /// The copy the edits here were last kept as, beside a newer version.
    struct KeptCopy: Equatable, Sendable {
        let id: String
        /// The second it was stored as.
        let second: Int
        let title: String
    }

    /// Where the edits here went last, while they are still the edits it
    /// holds: typing on while it was kept, or leaving with more unsaved,
    /// keeps them again over it, not as one more copy. Forgotten once the
    /// newer version is taken in, as later edits are of that.
    private(set) var keptCopy: KeptCopy?
    /// The newest snapshot taken before a kept copy's text, and that text.
    private var keptSnapshot = 0
    private var keptText: String?

    /// The edits were kept as `copy`, with `text`, taken as snapshot
    /// `snapshot` was.
    func kept(_ copy: KeptCopy, through snapshot: Int, text: String) {
        keptCopy = copy
        if snapshot >= keptSnapshot {
            keptSnapshot = snapshot
            keptText = text
        }
    }

    /// What a save of `text`, taken as snapshot `snapshot`, is to do about
    /// the kept copy. Taken after it: keep over it as ever. Taken before,
    /// or while its editor was read: the copy holds it already if it's the
    /// same text. If not, which is newer can't be told (an editor's reply
    /// can come after typing it doesn't hold), so neither is written over
    /// the other: it's kept as a copy of its own.
    enum KeptText { case after, holds, unknown }

    func keptText(_ snapshot: Int, _ text: String) -> KeptText {
        guard snapshot <= keptSnapshot else { return .after }
        return text == keptText ? .holds : .unknown
    }

    func forgetKeptCopy() { keptCopy = nil }
}

/// Where the keyboard is, in the coordinates SwiftUI's global frames use: its
/// notifications give the screen's, and the two differ in an iPad window that
/// doesn't fill the screen.
enum KeyboardFrame {
    @MainActor
    static func inWindow(_ note: Notification) -> CGRect? {
        guard let frame = note.userInfo?[UIResponder.keyboardFrameEndUserInfoKey] as? CGRect else { return nil }
        // Only a keyboard docked at the screen's foot covers what's under it:
        // a floating one is moved out of the way by hand, and makes no room.
        guard frame.height > 0, frame.maxY >= UIScreen.main.bounds.maxY - 1 else { return .zero }
        // The keyboard belongs to the key window, whose text has the caret.
        guard let window = UIApplication.shared.connectedScenes
            .compactMap({ $0 as? UIWindowScene })
            .flatMap(\.windows)
            .first(where: \.isKeyWindow) else { return frame }
        return window.convert(frame, from: window.screen.coordinateSpace)
    }
}

// MARK: - View Modes

enum DevotionalViewMode: String, CaseIterable {
    case present
    case read
    case edit
}

enum WritingHeader: Equatable {
    case screen, sheet, endPresentation

    init(mode: DevotionalViewMode, inSheet: Bool) {
        self = mode == .present ? .endPresentation : (inSheet ? .sheet : .screen)
    }
}

enum DevotionalEditMode: String, CaseIterable {
    case visual
    case markdown

    var displayName: String {
        switch self {
        case .visual: return "Visual"
        case .markdown: return "Markdown"
        }
    }
}

// MARK: - Full Screen Image Item

struct FullScreenImageItem: Identifiable {
    let id = UUID()
    let image: UIImage
    let caption: DevotionalAnnotatedText?
}

// MARK: - Main View

/// A writing opened from a link in another.
struct LinkedWriting: Identifiable {
    var id: String { devotional.meta.id }
    let devotional: Devotional
    let moduleId: String
    var open: AppNavigator.OpenWriting { .init(id: id, module: moduleId) }
    /// Opened with its assistant's chat over it, from a turn's notification.
    var opensAssistant = false
    /// Which chat that is, where it was chosen in a list.
    var chosen = AgentRemoteChosenChat()
    /// Taken before the writing was read, for the view that shows it to end
    /// once it holds the files itself.
    var files: OpenFiles.Hold?
    /// What this device had deleted, and ended, before it was read. Its
    /// saves give both.
    let openedAfter: Int
    let since: Int

    /// The writing of this id, read off the main thread; nil if it's gone.
    /// A link may name it in another case than it's kept in here.
    static func load(
        id: String, opensAssistant: Bool = false, store: WritingStore = .shared
    ) async -> LinkedWriting? {
        let files = OpenFiles.Hold(writings: [id, id.uppercased(), id.lowercased()])
        let since = store.database.personalWrites.count, openedAfter = store.database.personalWrites.deletions
        guard let entry = try? await store.held(spelled: id),
              let devotional = entry.toDevotional() else { return nil }
        return LinkedWriting(devotional: devotional, moduleId: entry.moduleId, opensAssistant: opensAssistant, files: files,
                             openedAfter: openedAfter, since: since)
    }

    /// The writing one of the Mac's chats is about, with that chat to open
    /// over it; nil if this device hasn't got it. One whose id differs, if
    /// only by case, is another writing.
    static func load(
        chatOf id: String, isInstalled: Bool, on mac: String?, store: WritingStore = .shared
    ) async throws -> LinkedWriting? {
        let files = OpenFiles.Hold(writing: id)
        let since = store.database.personalWrites.count, openedAfter = store.database.personalWrites.deletions
        guard let entry = try await store.writing(id: id, isInstalled: isInstalled) else { return nil }
        guard let devotional = entry.toDevotional() else { throw CocoaError(.fileReadCorruptFile) }
        return LinkedWriting(devotional: devotional, moduleId: entry.moduleId, opensAssistant: true,
                             chosen: .init(mac: mac, isInstalled: isInstalled), files: files, openedAfter: openedAfter, since: since)
    }

    /// The writing a link in another names; nil where that is the one it is
    /// in. Another module can hold a writing of the same ID.
    @MainActor
    static func load(
        id: String, from writing: @MainActor () -> AppNavigator.OpenWriting, store: WritingStore = .shared
    ) async -> LinkedWriting? {
        guard let linked = await load(id: id, store: store), linked.open != writing() else { return nil }
        return linked
    }
}

/// A linked writing in a sheet, with the navigation bar its controls live in.
struct LinkedWritingSheet: View {
    let linked: LinkedWriting
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationStack {
            // No `onBack`: the view calls it whenever it disappears, which a
            // full-screen picture or deck opened from it makes it do, and
            // that would close the sheet under them.
            DevotionalView(
                linked: linked,
                closeHost: { dismiss() }
            )
        }
        .onReceive(NotificationCenter.default.publisher(for: .personalDataWiped)) { _ in dismiss() }
    }
}

struct KeyScripturesRow: View {
    let labels: [String]

    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: 6) {
            Image(systemName: "book")
            WrappingHStack(alignment: .leading, horizontalSpacing: 12, verticalSpacing: 4) {
                ForEach(labels.indices, id: \.self) { index in
                    Text(labels[index])
                        .lineLimit(1)
                        .minimumScaleFactor(0.5)
                }
            }
        }
        .font(.caption)
        .foregroundStyle(.secondary)
    }
}

struct DevotionalView: View {
    @Environment(\.dismiss) private var dismiss
    @Environment(\.scenePhase) private var scenePhase

    // Configuration
    private let store: WritingStore
    let initialDevotional: Devotional
    private let openedAs: AppNavigator.OpenWriting
    @State private var moduleId: String
    @State private var countedID: LampExactID?
    var onBack: (() -> Void)?
    /// What the assistant is reached by; nil is this device's own.
    var assistantClient: AgentRemoteClient?
    let initialMode: DevotionalViewMode
    @Environment(AppNavigator.self) private var navigator: AppNavigator?
    @State private var pinTask: Task<Void, Never>?
    /// Said when a save put this writing back after another device deleted it.
    @State private var putBackToast: LampToast?

    // State
    @State private var devotional: Devotional
    @State private var requestedMode: DevotionalViewMode
    private var mode: DevotionalViewMode {
        get { saveLine.access.mode(for: requestedMode) }
        nonmutating set { requestedMode = newValue }
    }
    @State private var editMode: DevotionalEditMode = .visual
    @State private var markdownContent: String = ""
    @State private var opened: Devotional.Opened
    private var liveEdit: WritingSaveLine.Edit { .init(writing: devotional, markdown: markdownContent, opened: opened) }
    @State private var showingMetadataEditor: Bool = false
    /// Asking the writing assistant about this writing, with the words chosen
    /// in it when asked.
    @State private var askingAssistant: AssistantOpening?
    /// The last time the assistant was asked for, until it opens or whoever
    /// asked has gone elsewhere.
    @State private var assistantRequest: UUID?
    /// The work of the last time the assistant was asked for, which the next
    /// waits behind.
    @State private var assistantTask: Task<Void, Never>?
    /// Where the assistant's sheet is, for the navigator to see whether it is up.
    @State private var assistantMark = AppNavigator.Mark()
    /// The text was just replaced by a newer stored copy, not edited here:
    /// nothing to save.
    @State private var takingInStoredCopy = false
    /// The stored revision this copy was loaded or last saved as. A save
    /// finding the stored writing newer than this keeps both rather than
    /// writing over the other device's (or the assistant's) change.
    @State private var baseLastModified: Int?
    /// The text as last saved, to tell what the editor shows from it.
    @State private var persistedMarkdown: String?
    /// The write an immediate save started, to wait for before what follows
    /// it depends on it.
    @State private var inFlightWrite: Task<WriteOutcome, Never>?

    /// How an immediate save's write ended.
    enum WriteOutcome: Equatable, Sendable {
        /// Stored as this revision.
        case saved(Int)
        /// A newer copy was stored meanwhile: the edits were kept beside it.
        case keptCopy
        /// Deleted on this device while it was open: nothing written, and
        /// nothing to try again.
        case deletedHere
        /// Refused at the door: a wipe took the writing, or hasn't finished.
        /// Nothing to try again either.
        case ended
        case failed
    }
    /// Counts the stored copies put in the editor's place: a read of the page
    /// begun before one is of the text it replaced, and is dropped.
    @State private var documentGeneration = 0
    /// The page's text as editing began. The page writes some Markdown its
    /// own way (a fourth-level heading, a comment), so only text unlike this
    /// is typing; nil until it's read, when none is taken for typing.
    @State private var editBaseline: String?
    /// What the view held as editing began. Nil once the page has reported
    /// an edit.
    @State private var heldAtEditStart: String?
    /// Counts the times edits were kept as a copy, so what was waiting on a
    /// save knows the writing's own copy didn't take them.
    @State private var keptCopies = 0
    /// Said once edits were kept as a copy beside a newer version.
    @State private var keptEditsNotice: String?
    /// Leaving editing for an action that needs the last keystroke saved first.
    @State private var preparingSavedPage = false
    /// The writing's module takes changes: one that came in a module
    /// doesn't, so the assistant isn't offered for it.
    private var writingIsEditable: Bool { saveLine.access.canEdit }
    private var canType: Bool { saveLine.access.canType }
    @Environment(WritingSaveLine.Unstored.self) private var unstored: WritingSaveLine.Unstored?
    private struct AccessRequest: Equatable {
        let module: LampExactID
        let attempt: Int
    }
    @State private var accessAttempt = 0
    @ObservedObject private var aiFeatures = AIFeatures.shared
    /// What the assistant changed that the writer hasn't read yet, where
    /// they keep marks (`AIFeatures.marksReviews`).
    @StateObject private var reviewSession: WritingReviewSession
    @State private var hasUnsavedChanges: Bool = false
    @State private var fontSize: CGFloat = 18

    // Present mode font size
    @State private var presentFontMultiplier: CGFloat = 2.0

    // Auto-save - use longer debounce and simpler mechanism
    @State private var saveTask: Task<Void, Never>?
    @State private var sharing: Task<Void, Never>?
    @State private var lastSaveTime: Date = Date.distantPast

    // Save/Sync status
    @State private var saveState: DevotionalSaveState = .idle
    /// The last save failed, and none has worked since.
    @State private var saveFailed = false
    @State private var syncStatus: ModuleSyncStatus = .synced
    @State private var syncPollingTask: Task<Void, Never>?
    @State private var showingSyncStatusPopover: Bool = false
    /// No sync service is set up: the writing is simply kept on this device,
    /// which is a choice, not a failure.
    @State private var syncIsOff: Bool = false

    // Preview sheet navigation (for scripture/strongs references)
    @State private var previewState: PreviewSheetState? = nil
    /// Reads where a commentary link in the writing goes, off main.
    @State private var commentaryLinks = CommentaryLinkOpener()
    /// The link sheet a commentary link opened: its note, or front matter.
    @State private var commentaryLinkPage: CommentaryLinkPage? = nil
    /// A commentary link's front-matter section the volume lacks.
    @State private var commentaryPlaceAlert: BookPlaceAlert? = nil
    @State private var allDevotionalItems: [PreviewItem] = []

    // Link editor state
    @State private var showingLinkEditor: Bool = false
    @State private var linkEditorSelectedText: String = ""
    // Footnote editor state
    @State private var showingFootnoteEditor: Bool = false

    // Scripture quote state
    @State private var showingScriptureQuoteSheet: Bool = false
    @State private var showingQuotePopover: Bool = false

    /// The insert the page has yet to answer, while its sheet is up.
    @State private var insertion: UUID?
    @State private var insertRefused = false
    @State private var unplacedPicture: UIImage?
    /// A recording chosen from Files, whose picker has closed by then.
    @State private var unplacedRecording: URL?
    /// How many chosen from Files are on their way to the page.
    @State private var recordingsBeingAdded = 0

    // Media insertion state
    @State private var showingImagePicker: Bool = false
    @State private var showingAudioRecorder: Bool = false
    @State private var showingAudioFilePicker: Bool = false
    @State private var fullScreenImageItem: FullScreenImageItem? = nil

    // Slide decks made from this writing on a Mac
    @State private var linkedDecks: [PresentationDeckEntry] = []
    /// The writing's other files, its outline and notes, kept beside it:
    /// whether there are any says whether the files button is shown.
    @State private var documentCount = 0
    @State private var documentReads = 0
    @State private var showingFiles = false
    @State private var openDeck: PresentationDeckEntry?

    // Table insertion state
    @State private var showingTableInsert: Bool = false
    @State private var tableRows: Int = 3
    @State private var tableCols: Int = 3
    @State private var tableHeaderRow: Bool = true

    // Audio player for editor audio block taps
    @StateObject private var editorAudioPlayer = AudioPlayer()

    enum DevotionalSaveState {
        case idle
        case saving
        case saved
        case error
    }

    /// Closes the sheet the writing is in, where it is in one.
    var closeHost: (() -> Void)? = nil
    /// The hold the writing was read under.
    private var openingFiles: OpenFiles.Hold?

    init(linked: LinkedWriting, closeHost: (() -> Void)? = nil) {
        self.init(devotional: linked.devotional, moduleId: linked.moduleId,
                  closeHost: closeHost, openedAfter: linked.openedAfter, since: linked.since)
        openingFiles = linked.files
    }

    init(devotional: Devotional, moduleId: String, initialMode: DevotionalViewMode = .read, onBack: (() -> Void)? = nil, closeHost: (() -> Void)? = nil, store: WritingStore = .shared, line: WritingSaveLine? = nil, openedAfter: Int, since: Int) {
        self.store = store
        _reviewSession = StateObject(wrappedValue: WritingReviewSession(store: store))
        self.closeHost = closeHost
        self.initialDevotional = devotional
        openedAs = .init(id: devotional.meta.id, module: moduleId)
        _moduleId = State(initialValue: moduleId)
        _saveLine = State(initialValue: line ?? WritingSaveLine(moduleId: moduleId, writingID: devotional.id, store: store, openedAfter: openedAfter, since: since))
        self.onBack = onBack
        self.initialMode = initialMode
        _devotional = State(initialValue: devotional)
        _requestedMode = State(initialValue: initialMode)
        let opened = Devotional.Opened(devotional)
        _opened = State(initialValue: opened)
        _markdownContent = State(initialValue: opened.text)
        _baseLastModified = State(initialValue: devotional.meta.lastModified)
        _persistedMarkdown = State(initialValue: opened.text)
    }


    /// The page the writing sits on: the reader's white, and in dark the
    /// writing page's charcoal (#161618) rather than the reader's near black,
    /// which is harsh under a long stretch of one's own prose. The editor's
    /// page takes it too (`pageBackground`), so the page and what shows past
    /// its ends as it's pulled further are the one colour; they were the
    /// editor's #161618 over the panel's #1E1E20.
    static let pageUIColor = UIColor { traits in
        traits.userInterfaceStyle == .dark
            ? UIColor(red: 0x16 / 255, green: 0x16 / 255, blue: 0x18 / 255, alpha: 1)
            : UIColor.lampReaderBackground.resolvedColor(with: traits)
    }
    static let pageColor = Color(uiColor: pageUIColor)

    /// The text has the caret. The formatting tools show only then, over the
    /// keyboard, as a writing app's do; the page above stays clear.
    @State private var editorFocused = false
    @State private var pageHeight = PageHeight()
    @State private var focusLossTask: Task<Void, Never>?

    private var showsFormattingBar: Bool { isTyping && editMode == .visual }

    private var isTyping: Bool { mode == .edit && editorFocused }

    private func stopTyping() {
        focusLossTask?.cancel()
        editorFocused = false
    }

    /// The title is drawn at the top of the page in reading and in visual
    /// editing; markdown editing shows the raw text alone.
    private var showsDocumentHeader: Bool {
        mode == .read || (mode == .edit && editMode == .visual)
    }

    /// Nothing is said of a save on its way, or waiting its turn.
    private var saysNotSaved: Bool { saveFailed && hasUnsavedChanges && !saveLine.access.isStopped }

    private var accessNotice: String? {
        if saysNotSaved { return "Your last changes aren’t saved yet." }
        if let why = saveLine.access.notReady, saveLine.access.canAskAgain {
            return why.notice(holdingText: hasUnsavedChanges)
        }
        return saveLine.access.message
    }

    @ViewBuilder private var accessMessage: some View {
        if let message = accessNotice {
            HStack {
                Text(message)
                    .fixedSize(horizontal: false, vertical: true)
                if saysNotSaved {
                    Button("Try Again") { Task { await saveNow() } }
                        .fixedSize()
                } else if saveLine.access.canAskAgain {
                    if hasUnsavedChanges, saveLine.access.notReady != nil {
                        Button("Copy Text") { UIPasteboard.general.string = markdownContent }
                            .fixedSize()
                    }
                    Button("Retry") { accessAttempt += 1 }
                        .fixedSize()
                }
            }
            .font(.footnote)
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.horizontal)
            .padding(.vertical, 8)
        }
    }

    private func checkEditorAccess() async {
        if store.database.personalWrites.isUnfinished {
            saveLine.access.stopUnfinished(holdingText: false)
        }
        let wasNotReady = saveLine.access.notReady != nil
        if let name = await saveLine.access.check({
            try await store.editorAccess(moduleId: moduleId)
        }) { saveLine.moduleName = name }
        // What was typed before it could be saved.
        if wasNotReady, hasUnsavedChanges, !saveLine.access.isStopped { await saveNow() }
    }

    private var linkedPage: some View {
        tiptapWebView
            .background {
                LinkedSheetHost(
                    editor: .init(
                        opened: openedAs,
                        current: { [saveLine, openedAs] in saveLine.current(openedAs) },
                        assistant: assistantMark
                    ),
                    // SwiftUI can drop the alert that asks about one refused,
                    // so that isn't marked as saving: the wait is told of.
                    isUnsaved: recordingsBeingAdded > 0 || unplacedRecording != nil,
                    isSaving: recordingsBeingAdded > 0
                )
            }
            .onChange(of: navigator?.returned) { _, request in comeBack(request) }
    }

    private var editorWithBars: some View {
        VStack(spacing: 0) {
            accessMessage
            linkedPage
        }
        .onChange(of: saveState) { _, state in
            // Trying again leaves it said until that ends.
            if state != .saving { saveFailed = state == .error }
        }
        .safeAreaInset(edge: .bottom, spacing: 0) {
            if showsFormattingBar {
                richTextFormattingToolbar
                    .padding(.bottom, pageHeight.toolsLift)
                    .transition(.move(edge: .bottom).combined(with: .opacity))
            } else if isTyping {
                // Markdown has no tools, and its text ends above the controls.
                Color.clear.frame(height: pageHeight.toolsLift).allowsHitTesting(false)
            }
        }
        .animation(.easeOut(duration: 0.2), value: showsFormattingBar)
        .frame(minHeight: 0, maxHeight: .infinity, alignment: .top)
        .background(Self.pageColor.ignoresSafeArea())
        .lampToast($putBackToast)
        .holdsOpenFiles(after: openingFiles) { [saveLine] in saveLine.openFiles }
        .onReceive(NotificationCenter.default.publisher(for: .writingPutBack)) { note in
            guard let title = note.userInfo?["title"] as? String,
                  let id = note.userInfo?["id"] as? String,
                  LampExactID(id) == LampExactID(devotional.meta.id) else { return }
            putBackToast = note.userInfo?["notice"] as? LampToast ?? Self.putBackNotice(title)
        }
        .onAppear {
            saveLine.putBack = { id, write in await putBack(id, in: write) }
            countOpen(LampExactID(devotional.id))
            unstored?.remove(liveEdit)
        }
        .onDisappear {
            pinTask?.cancel()
            sharing?.cancel()
            assistantRequest = nil
        }
        .onReceive(NotificationCenter.default.publisher(for: .personalDataWiped)) { _ in letGo() }
        .lampScreenBar { writingHeader }
        .onGeometryChange(for: CGFloat.self, of: \.size.height) { pageHeight.aboveKeyboard = $0 }
        .onReceive(NotificationCenter.default.publisher(for: UIResponder.keyboardWillChangeFrameNotification)) { note in
            guard let frame = note.userInfo?[UIResponder.keyboardFrameEndUserInfoKey] as? CGRect else { return }
            // The screen is the notification's: an iPad can have a second.
            pageHeight.keyboardIsShort = PageHeight.isShort(frame, on: (note.object as? UIScreen ?? .main).bounds)
        }
        .onReceive(NotificationCenter.default.publisher(for: UIResponder.keyboardWillHideNotification)) { _ in
            pageHeight.keyboardIsShort = false
        }
        // An editor put away while it has the caret doesn't say it lost it.
        .onChange(of: mode) { stopTyping() }
        .onChange(of: editMode) { stopTyping() }
        .overlay { bottomBar }
    }

    /// Apart from the bars, which with these are too much for one expression.
    private var editorWithSheets: some View {
        editorWithBars
        .alert(
            "Can’t Restore Original Wording",
            isPresented: Binding(
                get: { reviewSession.restoreRefusal != nil },
                set: { if !$0 { reviewSession.restoreRefusal = nil } }
            )
        ) {
            Button("OK", role: .cancel) {}
        } message: {
            Text(reviewSession.restoreRefusal ?? "")
        }
        .alert("Restore Not Recorded Yet", isPresented: $reviewSession.restoreUnsaved) {
            Button("OK", role: .cancel) {}
        } message: {
            Text(WritingRestoreRefusal.unsaved)
        }
        .alert(
            "Edits Kept as a Copy",
            isPresented: Binding(get: { keptEditsNotice != nil }, set: { if !$0 { keptEditsNotice = nil } })
        ) {
            Button("OK", role: .cancel) {}
        } message: {
            Text(keptEditsNotice ?? "")
        }
        .lampSheet(isPresented: $showingMetadataEditor) {
            MetadataEditorSheet(devotional: $devotional) {
                scheduleAutoSave()
            }
        }
        .lampSheet(item: $askingAssistant, onDismiss: {
            Task { await takeInNewerStoredCopy() }
        }) { opening in
            AskAssistantSheet(writing: opening.writing, client: assistantClient ?? .shared, store: store)
                .background { Marker(mark: assistantMark) }
        }
        // A sync, however it ran, can bring a newer copy of this writing: the
        // assistant's change, or another device's.
        .onReceive(NotificationCenter.default.publisher(for: .writingsDidChange)) { _ in
            Task { await takeInNewerStoredCopy() }
        }
        .onReceive(NotificationCenter.default.publisher(for: .libraryModulesDidChange)) { notification in
            guard LibraryModulesChange.types(in: notification).contains(.devotional) else { return }
            // Pictures can arrive without a newer writing revision, even
            // while editing. Refresh their URLs without replacing typed text.
            tiptapCoordinator?.setMediaMap(buildMediaMap())
            Task { await takeInNewerStoredCopy() }
        }
        .task(id: devotional.meta.id) {
            #if DEBUG
            if UserDefaults.standard.bool(forKey: "OtherFilesDemo") {
                let id = devotional.meta.id
                let marks = UserDefaults.standard.bool(forKey: "ReviewMarksDemo")
                await Task.detached { Self.seedOtherFilesDemo(id: id, marks: marks) }.value
            }
            #endif
            await reloadDocuments()
        }
        .onReceive(NotificationCenter.default.publisher(for: .writingDocumentsDidChange)) { _ in
            Task { await reloadDocuments() }
        }
        // Read again once closed: a file added or deleted there with sync
        // off says so to nothing else.
        .lampSheet(isPresented: $showingFiles, onDismiss: { Task { await reloadDocuments() } }) {
            WritingFilesSheet(
                writingID: devotional.meta.id,
                writingTitle: devotional.meta.title,
                canEdit: writingIsEditable,
                showsMarks: marksReviewable,
                fontSize: fontSize,
                store: store,
                line: saveLine,
                since: saveLine.since
            )
            .presentationDetents([.medium, .large])
        }
        .lampSheet(item: $commentaryLinkPage) { page in
            LinkedReferenceSheet { reader in
                CommentaryLinkSheet(
                    root: page,
                    translationID: reader,
                    // As the preview's arrow: naming no translation, it
                    // opens the reader in its own.
                    onNavigateToVerse: { Self.openReader(at: $0, translationID: nil, in: navigator) }
                )
            }
            .opensLinksOver()
        }
        .bookPlaceAlert($commentaryPlaceAlert)
        .lampSheet(item: $previewState) { state in
            let itemTranslationId = state.currentItem.translationId
            LinkedReferenceSheet { reader in
                PreviewSheet(
                    state: $previewState,
                    translationId: itemTranslationId ?? reader,
                    onNavigateToVerse: {
                        Self.openReader(at: $0, translationID: itemTranslationId, in: navigator)
                    },
                    // A writing's references, and a commentary's it links to,
                    // are in the English scheme unless they name a translation.
                    namedByLamp: true
                )
            }
            .opensLinksOver()
        }
        .lampSheet(isPresented: $showingLinkEditor) {
            LinkEditorSheet(
                selectedText: linkEditorSelectedText,
                onSave: { linkType in
                    insertLink(linkType)
                },
                onCancel: {
                    showingLinkEditor = false
                }
            )
            .staysForLinks()
        }
        .lampSheet(isPresented: $showingFootnoteEditor, onDismiss: { insertion = nil }) {
            FootnoteEditorSheet(
                onSave: { content in
                    insertFootnote(content)
                },
                onCancel: {
                    showingFootnoteEditor = false
                }
            )
            .notAddedAlert($insertRefused)
            .staysForLinks(isSaving: insertion != nil)
        }
        .lampSheet(isPresented: $showingScriptureQuoteSheet, onDismiss: { insertion = nil }) {
            ScriptureQuoteSheet(
                onInsert: { citation, quotation in
                    insertScriptureQuote(citation: citation, quotation: quotation)
                },
                onCancel: {
                    showingScriptureQuoteSheet = false
                }
            )
            .notAddedAlert($insertRefused)
            .staysForLinks(isSaving: insertion != nil)
        }
        .lampSheet(isPresented: $showingImagePicker, onDismiss: {
            insertion = nil
            unplacedPicture = nil
        }) {
            ImagePickerSheet(
                isPresented: $showingImagePicker, onImageSelected: insertImageBlock,
                adding: insertion != nil ? .underWay : unplacedPicture.map { .refused($0) } ?? .nothing
            )
            .staysForLinks(isSaving: insertion != nil)
        }
        .lampSheet(isPresented: $showingAudioRecorder, onDismiss: { insertion = nil }) {
            AudioRecorderSheet(isPresented: $showingAudioRecorder, isAdding: insertion != nil) { audioURL in
                guard let turn = beginInsert() else { return }
                insertAudioBlock(from: audioURL) { finishInsert(turn, $0, closing: $showingAudioRecorder) }
            }
            .notAddedAlert($insertRefused)
            .staysForLinks(isSaving: insertion != nil)
        }
        .alert(
            "Recording Not Added",
            isPresented: Binding(get: { unplacedRecording != nil }, set: { if !$0 { unplacedRecording = nil } }),
            presenting: unplacedRecording
        ) { url in
            Button("Try Again") { importRecording(url) }
            Button("Cancel", role: .cancel) {}
        } message: { _ in
            Text("The writing couldn’t take the recording just now.")
        }
        .lampSheet(isPresented: $showingTableInsert) {
            TableInsertSheet(
                rows: $tableRows,
                cols: $tableCols,
                headerRow: $tableHeaderRow,
                onInsert: {
                    tiptapCoordinator?.insertTable(rows: tableRows, cols: tableCols, withHeaderRow: tableHeaderRow)
                    showingTableInsert = false
                },
                onCancel: {
                    showingTableInsert = false
                }
            )
            .presentationDetents([.height(300)])
            .staysForLinks()
        }
        .fileImporter(
            isPresented: $showingAudioFilePicker,
            allowedContentTypes: [.audio, .mpeg4Audio, .mp3, .wav],
            allowsMultipleSelection: false
        ) { result in
            handleAudioFileImport(result)
        }
    }

    var body: some View {
        let showMarks = Self.showsReviewMarks(mode: mode, marksReviewable: marksReviewable)
        editorWithSheets
        .lampCover(item: $openDeck) { entry in
            DeckViewerView(entry: entry)
        }
        .task(id: devotional.meta.id) { await reloadLinkedDecks() }
        #if DEBUG
        // Seeded once per writing opened, not each time Edit draws the marks
        // again, which would bring back ones cleared.
        .task(id: devotional.meta.id) {
            if marksReviewable, UserDefaults.standard.bool(forKey: "ReviewMarksDemo") { seedReviewMarksDemo() }
        }
        #endif
        // Reading and editing share the same marks as the writer switches modes.
        .task(id: ReviewFollowing(writingID: devotional.meta.id, isShown: showMarks)) {
            await reviewSession.follow(writingID: devotional.meta.id, text: markdownContent, isShown: showMarks, since: saveLine.since)
        }
        .onChange(of: markdownContent) { _, text in reviewSession.textChanged(text) }
        .task {
            let multiplier = await Task.detached { UserDatabase.shared.getSettings().devotionalPresentFontMultiplier }.value
            guard !Task.isCancelled else { return }
            presentFontMultiplier = CGFloat(multiplier)
        }
        .task(id: AccessRequest(module: LampExactID(moduleId), attempt: accessAttempt)) {
            await checkEditorAccess()
        }
        .onReceive(NotificationCenter.default.publisher(for: .presentationDecksDidChange)) { _ in
            Task { await reloadLinkedDecks() }
        }
        .lampCover(item: $fullScreenImageItem) { item in
            FullScreenImageView(
                image: item.image,
                caption: item.caption,
                isPresented: Binding(
                    get: { fullScreenImageItem != nil },
                    set: { if !$0 { fullScreenImageItem = nil } }
                )
            )
            .opensLinksOver()
        }
        .onDisappear {
            syncPollingTask?.cancel()
            // A full-screen cover leaves the editor open.
            if fullScreenImageItem != nil || openDeck != nil { return }
            saveTask?.cancel()
            let departure = WritingSaveLine.Departure(liveEdit)
            let closing = hasUnsavedChanges ? saveNowSync(departure) : nil
            saveUnreported(departure)
            saveLine.putBack = nil
            countOpen(nil)
            unstored?.retainIfStopped(saveLine, dirty: hasUnsavedChanges, closing: closing, departure: departure)
            onBack?()
        }
        .onChange(of: scenePhase) { _, phase in
            switch phase {
            case .inactive where mode == .edit:
                // What was typed in the last moment, which the editor has
                // not yet reported, is taken while the page can still answer.
                tiptapCoordinator?.getContent { markdown in
                    if let markdown, markdown != markdownContent, isTyped(markdown) {
                        markdownContent = saveLine.pageText(markdown)
                        // Lamp can be in the background before the change is seen.
                        hasUnsavedChanges = true
                    }
                }
            case .background where hasUnsavedChanges || mode == .edit:
                // Saved as the app leaves the foreground, not after the
                // pause: one closed from the switcher while suspended never
                // comes back to make the save.
                saveTask?.cancel()
                saveTask = nil
                UIApplication.shared.finishing("SaveWriting") {
                    await takeUnreported()
                    if hasUnsavedChanges { await saveNow() }
                }
            default:
                break
            }
        }
        // The page writes what was typed in Markdown its own way again, without
        // what it can't show, so visual editing begins from there. Its answer
        // comes after its last report from Markdown, and before any since.
        // Ahead of the mode's own change, which can come with this one and
        // reads the page as editing ends.
        .onChange(of: editMode) {
            guard editMode == .visual, let coordinator = tiptapCoordinator else { return }
            coordinator.switchToRichText()
            let generation = documentGeneration
            coordinator.getContent { text in
                guard generation == documentGeneration else { return }
                editBaseline = text
                heldAtEditStart = markdownContent
            }
        }
        .onChange(of: mode) { oldMode, newMode in
            // When leaving edit mode, ensure content is saved
            if oldMode == .edit && newMode != .edit {
                // Stop sync polling
                syncPollingTask?.cancel()
                syncPollingTask = nil

                // Pinning and asking the assistant each wait for the save themselves.
                guard !preparingSavedPage else { return }
                // The page is read first, for typing the editor hadn't
                // reported yet; then what it shows is saved, and waited for
                // (a save finding a newer copy keeps the edits beside it);
                // then a newer copy that came while editing is shown.
                // Only the visual editor's: leaving Markdown editing has
                // already turned the page back to rich text, whose Markdown
                // isn't what was typed (a fourth-level heading, a comment).
                // What was typed there is reported before the page answers.
                let visual = editMode == .visual
                // The view can close before the page answers.
                let files = saveLine.holdFiles(), page = tiptapCoordinator?.webView
                Task {
                    defer { files.end() }
                    if let coordinator = tiptapCoordinator {
                        let generation = documentGeneration
                        let live = await withCheckedContinuation { continuation in
                            coordinator.getContent { continuation.resume(returning: $0) }
                        }
                        if visual, let live, live != markdownContent, isTyped(live), mode != .edit, generation == documentGeneration {
                            takingInStoredCopy = true
                            markdownContent = saveLine.pageText(live)
                            hasUnsavedChanges = true
                        }
                    }
                    withExtendedLifetime(page) {}
                    guard mode != .edit else { return }
                    // Saved now, so an autosave still queued has nothing to do.
                    saveTask?.cancel()
                    saveTask = nil
                    let saving = hasUnsavedChanges ? Task { await saveNow() } : nil
                    _ = await saving?.value
                    // Closed meanwhile: a view that's gone can't show words
                    // that couldn't be saved.
                    if countedID == nil {
                        unstored?.retainIfStopped(
                            saveLine, dirty: hasUnsavedChanges, closing: saving, departure: .init(liveEdit)
                        )
                    }
                    _ = await inFlightWrite?.value
                    await takeInNewerStoredCopy()
                }
            }

            // When entering edit mode, start sync status polling
            if newMode == .edit && oldMode != .edit {
                beginEditing(on: tiptapCoordinator)
                Task {
                    await checkSyncStatus()
                }
                syncPollingTask = startSyncStatusPolling()
            }
        }
        .onAppear {
            // If starting in edit mode, begin sync status polling
            if mode == .edit {
                Task {
                    await checkSyncStatus()
                }
                syncPollingTask = startSyncStatusPolling()
            }

            // Parse all tappable items for preview navigation
            allDevotionalItems = parseDevotionalItems(from: devotional)
        }
        .onChange(of: devotional) { _, newDevotional in
            // Re-parse items when devotional changes
            allDevotionalItems = parseDevotionalItems(from: newDevotional)
        }
    }

    // MARK: - Unified Layout Components

    private var presentFontSize: CGFloat {
        fontSize * presentFontMultiplier
    }

    private var effectiveFontSize: CGFloat {
        mode == .present ? presentFontSize : fontSize
    }

    @State private var tiptapCoordinator: TipTapEditorCoordinator?

    /// "2026-11-06" as a reader would write it.
    private var displayDate: String? {
        guard let raw = devotional.meta.date else { return nil }
        let parser = ISO8601DateFormatter()
        parser.formatOptions = [.withFullDate]
        parser.timeZone = TimeZone.current
        guard let date = parser.date(from: raw) else { return raw }
        return date.formatted(date: .long, time: .omitted)
    }

    /// The top of the page: what kind of writing and when, its title, what it
    /// is on. Drawn by the host over the editor's top padding, so it scrolls
    /// with the text. While writing, a tap on it opens the details to edit.
    @ViewBuilder
    private var readModeHeader: some View {
        VStack(alignment: .leading, spacing: 8) {
            let category = devotional.meta.categoryName
            if category != nil || displayDate != nil {
                HStack(spacing: 6) {
                    if let category {
                        Text(category.uppercased())
                    }
                    if category != nil, displayDate != nil {
                        Text("·")
                    }
                    if let date = displayDate {
                        Text(date.uppercased())
                    }
                }
                .font(.caption.weight(.semibold))
                .tracking(0.6)
                .foregroundStyle(LampTheme.caption)
                .lineLimit(1)
            }

            Text(devotional.meta.title)
                .font(.system(.largeTitle, design: .serif).weight(.bold))
                .fixedSize(horizontal: false, vertical: true)

            if let subtitle = devotional.meta.subtitle, !subtitle.isEmpty {
                Text(subtitle)
                    .font(.system(.title3, design: .serif))
                    .foregroundStyle(LampTheme.readerText.opacity(0.72))
            }

            if let author = devotional.meta.author, !author.isEmpty {
                Label(author, systemImage: "person")
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
            }

            // Tags
            if let tags = devotional.meta.tags, !tags.isEmpty {
                DevotionalFlowLayout(spacing: 6) {
                    ForEach(tags, id: \.self) { tag in
                        Text(tag)
                            .font(.caption.weight(.medium))
                            .padding(.horizontal, 9)
                            .padding(.vertical, 4)
                            .background(Color(.tertiarySystemFill), in: Capsule())
                            .foregroundStyle(.secondary)
                    }
                }
                .padding(.top, 2)
            }

            // Key scriptures
            if let labels = devotional.meta.keyScriptures?.compactMap(\.label), !labels.isEmpty {
                KeyScripturesRow(labels: labels)
            }

            Divider()
                .padding(.top, 10)
        }
        .padding(.top, 8)
        .frame(maxWidth: .infinity, alignment: .leading)
        .contentShape(Rectangle())
        .onTapGesture {
            if mode == .edit && canType { showingMetadataEditor = true }
        }
        .accessibilityAddTraits(mode == .edit && canType ? .isButton : [])
        .accessibilityHint(mode == .edit && canType ? "Edits the title and details" : "")
    }

    /// The writing's files, the way to its outline and notes: shown in every
    /// mode once it has any, and while it can be written, to add one.
    private var showsFilesButton: Bool {
        documentCount > 0 || (writingIsEditable && mode != .present)
    }

    private var filesButton: some View {
        Button { showingFiles = true } label: {
            Image(systemName: "doc.on.doc").modifier(BottomControl())
        }
        .accessibilityLabel("Files")
        .accessibilityValue(documentCount == 0 ? "No other files" : "\(documentCount) other files")
    }

    private func reloadDocuments() async {
        let id = devotional.meta.id
        documentReads += 1
        let read = documentReads
        // Count every file and remember its text before sync can replace it.
        let count = await WritingDocuments.load(writingID: id, store: store).count
        guard !Task.isCancelled, read == documentReads, id == devotional.meta.id else { return }
        documentCount = count
    }

    private var tiptapWebView: some View {
        // Measured out here: inside, the page has no safe area left.
        GeometryReader { outside in
            page(topInset: pageIgnoredEdges.contains(.top) ? outside.safeAreaInsets.top : 0)
        }
    }

    private func page(topInset: CGFloat) -> some View {
        GeometryReader { geometry in
            TipTapEditorView(
                markdownContent: Binding(get: { markdownContent }, set: { text in
                    // An edit taken back before it was reported leaves the
                    // page as editing began, in its own Markdown. The page can
                    // report before the view has heard how it began.
                    guard editBaseline == nil || isTyped(text) else { return }
                    heldAtEditStart = nil
                    let updated = saveLine.pageText(text)
                    // The last report can come once editing has ended.
                    if updated != markdownContent { hasUnsavedChanges = true }
                    markdownContent = updated
                    if updated != text {
                        tiptapCoordinator?.load(updated, ifHolding: [text]) { _ in }
                    }
                }),
                fontSize: effectiveFontSize,
                editMode: editMode,
                viewMode: mode,
                mediaRefs: devotional.media,
                devotionalId: devotional.meta.id,
                moduleId: moduleId,
                header: readModeHeader,
                showsHeader: showsDocumentHeader,
                topInset: topInset,
                bottomInset: pageHeight.pageBottom,
                pageBackground: Self.pageUIColor,
                onCoordinatorReady: { coordinator in
                    tiptapCoordinator = coordinator
                    // Editing began before the page could say how it writes
                    // the text, or goes on in a page loaded in another's
                    // place. Asked in the turn that gave the page its text,
                    // so ahead of any typing sent to it.
                    if mode == .edit { beginEditing(on: coordinator) }
                    connectReviewMarks(to: coordinator)
                    // A newer copy that came while the editor was loading.
                    Task { await takeInNewerStoredCopy() }

                    coordinator.onImageTapped = { mediaId in
                        handleImageTapByMediaId(mediaId)
                    }

                    coordinator.onAudioBlockTapped = { mediaId in
                        handleAudioBlockTap(mediaId)
                    }

                    coordinator.onLinkTapped = { urlString in
                        guard let url = URL(string: urlString) else { return }
                        handleLinkTap(url: url)
                    }

                    coordinator.onFootnoteTapped = { id in
                        coordinator.scrollToFootnote(id)
                    }

                    // Focus comes and goes for a moment as the page changes
                    // under an edit; only a loss that lasts hides the tools.
                    coordinator.onFocusChanged = { focused in
                        DispatchQueue.main.async {
                            focusLossTask?.cancel()
                            if focused {
                                if !editorFocused { editorFocused = true }
                            } else {
                                focusLossTask = Task { @MainActor in
                                    try? await Task.sleep(for: .milliseconds(350))
                                    guard !Task.isCancelled else { return }
                                    editorFocused = false
                                }
                            }
                        }
                    }

                    // Set present padding if starting in present mode
                    if mode == .present {
                        let padding = geometry.size.height - presentFontSize - 96
                        coordinator.setPresentPadding(bottom: max(0, padding))
                    }
                }
            )
            .onChange(of: markdownContent) { _, _ in
                let tookInStoredCopy = takingInStoredCopy
                takingInStoredCopy = false
                // Typing reported in the same update comes as one change with
                // the stored copy, and is still to be saved.
                if mode == .edit, !tookInStoredCopy || hasUnsavedChanges { scheduleAutoSave() }
            }
            .onChange(of: mode) { oldMode, newMode in
                if newMode == .present {
                    let padding = geometry.size.height - presentFontSize - 96
                    tiptapCoordinator?.setPresentPadding(bottom: max(0, padding))
                }
            }
            .onChange(of: presentFontMultiplier) { _, _ in
                if mode == .present {
                    let padding = geometry.size.height - presentFontSize - 96
                    tiptapCoordinator?.setPresentPadding(bottom: max(0, padding))
                }
            }
        }
        // Under the bars at both ends while reading; above the tools and
        // controls while typing, so the caret is never kept beneath them.
        .ignoresSafeArea(.container, edges: pageIgnoredEdges)
    }

    private var pageIgnoredEdges: Edge.Set {
        var edges: Edge.Set = isTyping ? [] : [.bottom]
        if accessNotice == nil { edges.insert(.top) }
        return edges
    }

    // MARK: - Content Sync

    @discardableResult
    private func syncBlocksFromMarkdown() -> Bool {
        do {
            try devotional.take(markdownContent, from: opened)
            return true
        } catch {
            saveState = .error
            return false
        }
    }

    /// Sync markdown from visual editor - TipTap handles this via contentChanged messages,
    /// so this is a no-op (content is already synced via the binding).
    private func syncMarkdownFromVisualEditor() {
        // No-op: TipTap editor syncs markdown content automatically via the binding
    }

    /// The formatting tools as one calm bar of eight, grouped by kind: text
    /// style, emphasis, lists, quotation, links, and everything inserted.
    /// It fits the phone's width; at the largest text sizes it scrolls.
    private var richTextFormattingToolbar: some View {
        ViewThatFits(in: .horizontal) {
            formattingBar
            ScrollView(.horizontal, showsIndicators: false) {
                formattingBar
            }
        }
        .padding(.horizontal, 12)
        .padding(.top, 6)
        .padding(.bottom, 6)
    }

    private var formattingBar: some View {
        HStack(spacing: 2) {
            Menu {
                Button("Paragraph") { tiptapCoordinator?.applyStyle(.paragraph) }
                Button("Heading 1") { tiptapCoordinator?.applyStyle(.heading1) }
                Button("Heading 2") { tiptapCoordinator?.applyStyle(.heading2) }
                Button("Heading 3") { tiptapCoordinator?.applyStyle(.heading3) }
                Divider()
                // Here rather than beside bold and italic, which keeps the
                // bar to the phone's width.
                Button(action: { tiptapCoordinator?.applyStyle(.underline) }) {
                    Label("Underline", systemImage: "underline")
                }
                Button(action: { tiptapCoordinator?.applyStyle(.strikethrough) }) {
                    Label("Strikethrough", systemImage: "strikethrough")
                }
                Divider()
                Button(action: { tiptapCoordinator?.applyStyle(.indent) }) {
                    Label("Increase Indent", systemImage: "increase.indent")
                }
                Button(action: { tiptapCoordinator?.applyStyle(.outdent) }) {
                    Label("Decrease Indent", systemImage: "decrease.indent")
                }
            } label: {
                formattingButton(icon: "textformat", label: nil)
            }
            .accessibilityLabel("Text Style")

            formattingDivider

            Button(action: { tiptapCoordinator?.applyStyle(.bold) }) {
                formattingButton(icon: "bold", label: nil)
            }
            .accessibilityLabel("Bold")

            Button(action: { tiptapCoordinator?.applyStyle(.italic) }) {
                formattingButton(icon: "italic", label: nil)
            }
            .accessibilityLabel("Italic")

            formattingDivider

            Button(action: { tiptapCoordinator?.applyStyle(.bullet) }) {
                formattingButton(icon: "list.bullet", label: nil)
            }
            .accessibilityLabel("Bulleted List")

            Button(action: { tiptapCoordinator?.applyStyle(.numberedList) }) {
                formattingButton(icon: "list.number", label: nil)
            }
            .accessibilityLabel("Numbered List")

            formattingDivider

            // Quote (menu with Regular/Scripture options)
            Menu {
                Button(action: {
                    tiptapCoordinator?.applyStyle(.quote)
                }) {
                    Label("Regular Quote", systemImage: "text.quote")
                }

                Button(action: {
                    showingScriptureQuoteSheet = true
                }) {
                    Label("Scripture Quote", systemImage: "book.closed")
                }
            } label: {
                formattingButton(icon: "text.quote", label: nil)
            }
            .accessibilityLabel("Quote")

            Menu {
                Button(action: { openLinkEditor() }) {
                    Label("Add Link…", systemImage: "link")
                }
                Button(action: { tiptapCoordinator?.removeLink() }) {
                    Label("Remove Link", systemImage: "link.badge.minus")
                }
            } label: {
                formattingButton(icon: "link", label: nil)
            }
            .accessibilityLabel("Link")

            // Everything placed in the text rather than applied to it
            Menu {
                Button(action: { openFootnoteEditor() }) {
                    Label("Footnote…", systemImage: "note.text")
                }
                Button(action: { tiptapCoordinator?.insertHorizontalRule() }) {
                    Label("Divider", systemImage: "minus")
                }
                Button(action: { showingTableInsert = true }) {
                    Label("Table…", systemImage: "tablecells")
                }
                Divider()
                Button(action: {
                    tiptapCoordinator?.resignFirstResponder()
                    showingImagePicker = true
                }) {
                    Label("Add Image", systemImage: "photo")
                }

                Button(action: {
                    tiptapCoordinator?.resignFirstResponder()
                    showingAudioRecorder = true
                }) {
                    Label("Record Audio", systemImage: "mic")
                }

                Button(action: {
                    tiptapCoordinator?.resignFirstResponder()
                    showingAudioFilePicker = true
                }) {
                    Label("Import Audio", systemImage: "waveform")
                }
            } label: {
                formattingButton(icon: "plus.circle", label: nil)
            }
            .accessibilityLabel("Insert")
        }
        .padding(.horizontal, 6)
        .padding(.vertical, 4)
        // The tools in the text's own colour: a row of accent-coloured
        // glyphs would outshout the writing beneath them.
        .tint(Color.primary)
        .formattingBarSurface()
    }

    private var formattingDivider: some View {
        Rectangle()
            .fill(Color.primary.opacity(0.12))
            .frame(width: 1, height: 20)
            .padding(.horizontal, 4)
    }

    /// A wipe took this writing. Its host closes the view; until then it
    /// holds nothing, and what it has in line is refused.
    private func letGo() {
        saveLine.end()
        saveTask?.cancel()
        saveTask = nil
        saveState = .idle
        documentGeneration += 1
        editBaseline = nil
        persistedMarkdown = nil
        takingInStoredCopy = !markdownContent.isEmpty
        markdownContent = ""
        devotional = Devotional(meta: .init(id: devotional.meta.id, title: ""), content: .blocks([]))
        opened = .init(devotional)
        hasUnsavedChanges = false
        askingAssistant = nil
        assistantRequest = nil
        showingFiles = false
        showingMetadataEditor = false
    }

    private func replace(with stored: Devotional) {
        opened = .init(stored)
        let markdown = opened.text
        // What's typed from here is an edit of this version, not of the one
        // the kept copy holds edits of.
        saveLine.forgetKeptCopy()
        devotional = stored
        documentGeneration += 1
        baseLastModified = stored.meta.lastModified
        persistedMarkdown = markdown
        guard markdown != markdownContent else { return }
        // The editor resolves images as it draws them: the media the copy
        // brings has to be known to it first.
        var mediaMap: [String: EditorPicture] = [:]
        for ref in stored.media ?? [] {
            if let url = try? store.mediaURL(for: ref, writingId: stored.meta.id, moduleId: moduleId) {
                mediaMap[ref.id] = EditorPicture(url, mimeType: ref.mimeType)
            }
        }
        tiptapCoordinator?.setMediaMap(mediaMap)
        takingInStoredCopy = true
        markdownContent = markdown
        tiptapCoordinator?.load(markdown)
    }

    /// Takes in the writing as stored when it's newer than what's shown: the
    /// assistant's change, or another device's, brought by sync. Without this
    /// the next edit here would start from, and save, the older copy.
    /// `regardless` once the edits here were kept as a copy: the stored
    /// version is shown whatever this copy is dated, since an immediate save
    /// dates it before knowing whether it wrote.
    private func takeInNewerStoredCopy(regardless: Bool = false) async {
        // Keep the page stable while taking its last edits for a pin or the assistant.
        guard regardless || !preparingSavedPage, !saveLine.access.isOver else { return }
        let generation = documentGeneration, deletions = store.database.personalWrites.deletions
        let stored = await saveLine.load(id: devotional.meta.id, moduleId: moduleId, store: store)
        // Read or presented only, with nothing here waiting to be saved: while
        // editing, typing the editor hasn't reported yet can't be ruled out,
        // and asking the assistant leaves editing first (askAssistant).
        // Not before the editor is there to take it: it would load the copy it
        // began with, and this one would be passed over as already shown.
        // The page's last edits are waited for, and nothing after that: one
        // still on its way would be saved over this version as an edit of it.
        // A page not yet told that editing is over is left to what follows
        // editing, which takes the stored copy in itself.
        guard let stored, let page = tiptapCoordinator, await page.hasReportedItsEdits(), !saveLine.access.isOver,
              // Another version shown since this was read can be newer.
              (regardless && generation == documentGeneration) || (stored.meta.lastModified ?? 0) > (devotional.meta.lastModified ?? 0),
              mode != .edit, !hasUnsavedChanges, !isSaving, saveTask == nil, regardless || !preparingSavedPage,
              page === tiptapCoordinator else { return }
        saveLine.holdsStoredCopy(after: deletions)
        replace(with: stored)
    }

    private func pinBesideReader(in navigator: AppNavigator) {
        guard !preparingSavedPage else { return }
        pinTask?.cancel()
        pinTask = Task {
            guard await prepareSavedPage(includeSelection: false) != nil, !Task.isCancelled else { return }
            PhoneStudyPane.shared.pinBesideReader(devotional.writingPin(moduleID: moduleId), in: navigator)
        }
    }

    /// Finish the editor's pending changes before another view reads the saved writing.
    private func prepareSavedPage(includeSelection: Bool) async -> (chosen: String, saving: Bool)? {
        guard !preparingSavedPage else { return nil }
        let editing = mode == .edit
        preparingSavedPage = true
        defer { preparingSavedPage = false }
        // A save already under way finishes first, so what's read from
        // the editor next isn't marked saved by it.
        for _ in 0..<100 where isSaving {
            try? await Task.sleep(for: .milliseconds(50))
        }
        var live: String?
        var chosen = ""
        let generation = documentGeneration
        if let coordinator = tiptapCoordinator {
            if includeSelection {
                chosen = await withCheckedContinuation { continuation in
                    coordinator.getChosenWords { continuation.resume(returning: $0) }
                }
            }
            if editing {
                live = await Self.readPage(coordinator, leaving: { withAnimation { mode = .read } }, visual: editMode == .visual)
            }
        }
        saveTask?.cancel()
        saveTask = nil
        // Every write already started finishes first: an immediate save's
        // detached one, and one in progress.
        if await inFlightWrite?.value == .keptCopy { return nil }
        for _ in 0..<100 where isSaving {
            try? await Task.sleep(for: .milliseconds(50))
        }
        // A stored copy put in the editor's place meanwhile: what was
        // read is the text it replaced, and nothing is asked.
        guard generation == documentGeneration else { return nil }
        // Save edits already reported and typing
        // read from the page while editing that wasn't yet. Nothing else
        // is: the page's own Markdown for an unedited writing can differ
        // from what's stored (a fourth-level heading, a comment) and
        // would lose it.
        var saving = hasUnsavedChanges
        if let live, live != markdownContent, isTyped(live) {
            takingInStoredCopy = true
            markdownContent = saveLine.pageText(live)
            saving = true
        }
        if saving {
            let shown = markdownContent
            let copiesBefore = keptCopies
            hasUnsavedChanges = true
            await saveNow()
            guard keptCopies == copiesBefore else { return nil }
            guard !hasUnsavedChanges, saveState != .error, persistedMarkdown == shown else { return nil }
        }
        if editing && mode == .edit { withAnimation { mode = .read } }
        return (chosen, saving)
    }

    /// One time the assistant is opened. Where the system refused the sheet,
    /// the next is a new one to it.
    private struct AssistantOpening: Identifiable {
        let id = UUID()
        let writing: AgentRemoteWriting
    }

    private func askAssistant(for chat: AgentRemoteChosenChat = .init()) {
        // One on its way goes on, and opens it.
        guard assistantRequest == nil else { return }
        let request = UUID(), pin = pinTask, earlier = assistantTask
        assistantRequest = request
        assistantTask = Task { @MainActor in
            defer { if assistantRequest == request { assistantRequest = nil } }
            // The page is got ready for one thing at a time: a pin, or a time
            // since given up, finishes first.
            await pin?.value
            await earlier?.value
            guard assistantRequest == request,
                  let (chosen, saving) = await prepareSavedPage(includeSelection: true) else { return }
            var asked = AgentRemoteWriting(id: devotional.meta.id, moduleID: moduleId, title: devotional.meta.title)
            let words = chosen.trimmingCharacters(in: .whitespacesAndNewlines)
            asked.selection = words.isEmpty ? nil : words
            asked.chosen = chat
            // The Mac works on its own copy: a sync pass sends what's saved,
            // and each message carries the writing's revision as stored, so
            // the Mac can check it has caught up (AgentRemoteWritingStamp).
            // Only when there's something to send: a save, now or earlier,
            // that hasn't gone up. One just made hasn't, so the sheet opens
            // without checking, and checks while it waits.
            asked.savedHere = saving
            asked.syncFirst = saving ? true : await asked.isWaitingToGoUp()
            // What the person opened over the writing meanwhile stays in front.
            guard assistantRequest == request, aiFeatures.isEnabled, !saveLine.access.isOver,
                  navigator?.isUncovered(saveLine.current(openedAs)) ?? true else { return }
            askingAssistant = AssistantOpening(writing: asked)
        }
    }

    private func openLinkEditor() {
        guard let coordinator = tiptapCoordinator else { return }

        coordinator.getSelectedText { selectedText in
            DispatchQueue.main.async {
                self.linkEditorSelectedText = selectedText
                self.showingLinkEditor = true
            }
        }
    }

    private func insertLink(_ linkType: LinkEditorSheet.LinkType) {
        showingLinkEditor = false

        guard let coordinator = tiptapCoordinator else { return }

        let url: String
        switch linkType {
        case .url(let urlString):
            url = urlString
        case .scripture(let verseId, let endVerseId):
            url = formatScriptureURL(verseId: verseId, endVerseId: endVerseId)
        case .strongs(let key):
            url = "lampbible://strongs/\(key)"
        }

        coordinator.insertLink(url: url)
        hasUnsavedChanges = true
        scheduleAutoSave()
    }

    private func openFootnoteEditor() {
        showingFootnoteEditor = true
    }

    /// Nil while the page has yet to answer about another.
    private func beginInsert() -> UUID? {
        guard insertion == nil else { return nil }
        insertion = UUID()
        return insertion
    }

    /// The sheet stays up, with what was entered, until the page has it.
    private func finishInsert(_ turn: UUID, _ outcome: WritingSaveLine.Inserted, closing sheet: Binding<Bool>) {
        if outcome != .refused { scheduleAutoSave() }
        // Closed by the person meanwhile, and perhaps opened again.
        let isUp = insertion == turn
        if let notice = outcome.notice(sheetIsUp: isUp) { putBackToast = notice }
        guard isUp else { return }
        insertion = nil
        if outcome == .refused { insertRefused = true } else { sheet.wrappedValue = false }
    }

    private func insertFootnote(_ content: String) {
        guard !content.isEmpty, let turn = beginInsert() else { return }
        guard let coordinator = tiptapCoordinator else {
            return finishInsert(turn, .refused, closing: $showingFootnoteEditor)
        }
        coordinator.insertFootnote(content, avoiding: devotional.takenFootnoteNumbers(in: markdownContent)) {
            finishInsert(turn, $0 ? .placed : .refused, closing: $showingFootnoteEditor)
        }
    }

    private func insertScriptureQuote(citation: String, quotation: String) {
        guard let turn = beginInsert() else { return }
        guard let coordinator = tiptapCoordinator else {
            return finishInsert(turn, .refused, closing: $showingScriptureQuoteSheet)
        }
        coordinator.insertScriptureQuote(citation: citation, quotation: quotation) {
            finishInsert(turn, $0 ? .placed : .refused, closing: $showingScriptureQuoteSheet)
        }
    }

    // MARK: - Media Insertion

    private func insertMedia(
        _ save: @escaping @MainActor (String, PersonalWriteDoor.Entry) async throws -> DevotionalMediaReference,
        place: @escaping @MainActor (TipTapEditorCoordinator, DevotionalMediaReference, @escaping (Bool) -> Void) -> Void,
        finished: @escaping @MainActor (WritingSaveLine.Inserted) -> Void
    ) {
        saveLine.insertMedia(
            store: store, page: { tiptapCoordinator }, listed: $devotional.media, save: save, place: place
        ) { outcome in
            // So the editor can resolve the new file.
            if outcome != .refused { tiptapCoordinator?.setMediaMap(buildMediaMap()) }
            finished(outcome)
        }
    }

    private func insertImageBlock(_ image: UIImage) {
        guard let turn = beginInsert() else { return }
        unplacedPicture = nil
        insertMedia { id, write in
            try store.saveImage(image, id: id, writingId: devotional.meta.id, moduleId: moduleId, in: write)
        } place: { page, ref, placed in
            let url = try? store.mediaURL(for: ref, writingId: devotional.meta.id, moduleId: moduleId)
            let picture = url.map { EditorPicture($0, mimeType: ref.mimeType) }
            page.insertImage(mediaId: ref.id, caption: "", picture: picture, placed: placed)
        } finished: { outcome in
            guard outcome == .refused, insertion == turn else {
                return finishInsert(turn, outcome, closing: $showingImagePicker)
            }
            // Said in the sheet itself, which offers it again.
            insertion = nil
            unplacedPicture = image
        }
    }

    @concurrent nonisolated private static func saveRecording(
        from url: URL, id: String, writingId: String, moduleId: String, store: WritingStore, in write: PersonalWriteDoor.Entry
    ) async throws -> DevotionalMediaReference {
        try await store.saveAudio(from: url, id: id, writingId: writingId, moduleId: moduleId, in: write)
            .withMetadata()
    }

    private func insertAudioBlock(from audioURL: URL, finished: @escaping @MainActor (WritingSaveLine.Inserted) -> Void) {
        insertMedia { id, write in
            try await Self.saveRecording(
                from: audioURL, id: id, writingId: devotional.meta.id, moduleId: moduleId, store: store, in: write
            )
        } place: { page, ref, placed in
            page.insertAudioBlock(mediaId: ref.id, caption: "Audio", placed: placed)
        } finished: { finished($0) }
    }

    private func importRecording(_ url: URL) {
        recordingsBeingAdded += 1
        insertAudioBlock(from: url) { outcome in
            switch outcome {
            case .placed:
                scheduleAutoSave()
                recordingsBeingAdded -= 1
            case .refused:
                Task {
                    await pickerHasGone()
                    unplacedRecording = url
                    recordingsBeingAdded -= 1
                }
            case .unknown:
                scheduleAutoSave()
                recordingsBeingAdded -= 1
                putBackToast = outcome.notice()
            }
        }
    }

    /// The choice comes while its picker is still closing, and an alert asked
    /// for before that has gone is never shown.
    private func pickerHasGone() async {
        func isClosing(_ controller: UIViewController?) -> Bool {
            guard let controller else { return false }
            return controller is UIDocumentPickerViewController || controller.isBeingDismissed
                || isClosing(controller.presentedViewController)
        }
        while isClosing(tiptapCoordinator?.webView?.window?.rootViewController) {
            try? await Task.sleep(for: .milliseconds(50))
        }
    }

    private func handleAudioFileImport(_ result: Result<[URL], Error>) {
        switch result {
        case .success(let urls):
            guard let url = urls.first else { return }

            // Need to access security-scoped resource
            guard url.startAccessingSecurityScopedResource() else { return }

            // Copy to temp directory so we can process it
            let tempURL = FileManager.default.temporaryDirectory
                .appendingPathComponent(UUID().uuidString)
                .appendingPathExtension(url.pathExtension)

            do {
                try FileManager.default.copyItem(at: url, to: tempURL)
                url.stopAccessingSecurityScopedResource()
                importRecording(tempURL)
            } catch {
                print("[DevotionalView] Audio import error: \(error)")
                url.stopAccessingSecurityScopedResource()
            }

        case .failure(let error):
            print("[DevotionalView] Audio file picker error: \(error)")
        }
    }

    private func formattingButton(icon: String, label: String?) -> some View {
        HStack(spacing: 2) {
            Image(systemName: icon)
                .font(.system(size: 17, weight: .medium))
            if let label = label {
                Text(label)
                    .font(.system(size: 14, weight: .semibold))
            }
        }
        .foregroundStyle(.primary)
        .frame(width: label != nil ? 48 : 38, height: 36)
        .contentShape(Rectangle())
    }

    private func toggleEditMode() {
        if editMode == .visual {
            editMode = .markdown
        } else {
            editMode = .visual
        }
        // TipTapEditorView handles mode switching internally via editMode binding
    }

    // MARK: - Toolbar

    @ViewBuilder private var writingHeader: some View {
        let header = WritingHeader(mode: mode, inSheet: closeHost != nil)
        if header == .endPresentation {
            LampScreenHeader(compact: true) {
                HStack(spacing: 0) {
                    Button { withAnimation { mode = .read } } label: {
                        Image(systemName: "xmark")
                            .frame(width: LampHeaderGeometry.compactHeight, height: LampHeaderGeometry.compactHeight)
                            .contentShape(Rectangle())
                    }
                    .accessibilityLabel("End Presentation")
                    Divider().frame(height: 20)
                    Menu {
                        if showsFilesButton {
                            Button("Files", systemImage: "doc.on.doc") { showingFiles = true }
                        }
                        Button("Smaller", systemImage: "textformat.size.smaller") {
                            setPresentFontMultiplier(presentFontMultiplier - 0.25)
                        }
                        .disabled(presentFontMultiplier <= 1)
                        Button("Larger", systemImage: "textformat.size.larger") {
                            setPresentFontMultiplier(presentFontMultiplier + 0.25)
                        }
                        .disabled(presentFontMultiplier >= 4)
                    } label: {
                        Image(systemName: "ellipsis")
                            .frame(width: LampHeaderGeometry.compactHeight, height: LampHeaderGeometry.compactHeight)
                            .contentShape(Rectangle())
                    }
                    .menuIndicator(.hidden)
                    .accessibilityLabel("More")
                }
            } actions: { EmptyView() }
        } else {
            standardWritingHeader(close: header == .sheet ? closeHost : nil)
        }
    }

    private func standardWritingHeader(close: (() -> Void)?) -> some View {
        LampScreenHeader(close: close) {
            LampHeaderTitle(devotional.meta.title.isEmpty ? "Writing" : devotional.meta.title)
        } actions: {
            // Sync status, while writing, when there is a sync to report on.
            // Sync that is off by choice is said in the menu, not flagged here.
            if mode == .edit && !syncIsOff {
                Button {
                    showingSyncStatusPopover = true
                } label: {
                    switch syncStatus {
                    case .synced:
                        Image(systemName: "checkmark.icloud")
                            .foregroundStyle(.green)
                    case .syncing:
                        Image(systemName: "arrow.triangle.2.circlepath.icloud")
                            .foregroundStyle(.secondary)
                    case .notSynced:
                        Image(systemName: "exclamationmark.icloud")
                            .foregroundStyle(.orange)
                    case .notAvailable:
                        Image(systemName: "xmark.icloud")
                            .foregroundStyle(.red)
                    }
                }
                .frame(width: 44, height: 44)
                .modifier(HeaderGlass(shape: Circle()))
                .accessibilityLabel(syncAccessibilityLabel)
                .popover(isPresented: $showingSyncStatusPopover) {
                    syncStatusPopoverContent
                }
            }

            LampHeaderMore {
                if mode == .read {
                    Button("Smaller", systemImage: "textformat.size.smaller") { fontSize = max(12, fontSize - 2) }
                    Button("Larger", systemImage: "textformat.size.larger") { fontSize = min(32, fontSize + 2) }
                }
                if !linkedDecks.isEmpty { slidesButton }
                Button("Share Writing File", systemImage: "doc", action: shareDevotional)
                ShareLink("Share as Markdown", item: markdownContent)
                if let navigator {
                    Divider()
                    WritingPinButton(item: devotional.writingPin(moduleID: moduleId)) {
                        pinBesideReader(in: navigator)
                    }
                    .disabled(preparingSavedPage)
                }
            }
        }
    }

    /// Lamp's own bar, not a system toolbar. Editing rights, files and review
    /// marks are known only once the page is opening, and a system bar given
    /// more items during a push leaves the old ones where they stood.
    @ViewBuilder
    private var bottomBar: some View {
        if mode != .present {
            GeometryReader { geometry in
                bottomControls
                    .onGeometryChange(for: CGFloat.self, of: \.size.height) { pageHeight.controls = $0 }
                    .padding(.horizontal, 28)
                    .padding(.bottom, pageHeight.lift)
                    .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .bottom)
                    .onChange(of: geometry.size.height, initial: true) { pageHeight.whole = geometry.size.height }
                    .onChange(of: geometry.safeAreaInsets.bottom, initial: true) {
                        pageHeight.safeBottom = geometry.safeAreaInsets.bottom
                    }
            }
            // The keyboard covers the bar, as it covers a system toolbar.
            .ignoresSafeArea(.keyboard)
        }
    }

    /// What the bottom bar and the keyboard take of the page. The formatting
    /// tools stand on whichever is taller.
    struct PageHeight: Equatable {
        var whole: CGFloat = 0
        var aboveKeyboard: CGFloat = 0
        var safeBottom: CGFloat = 0
        /// The bar's controls as laid out: they grow with the text size.
        var controls: CGFloat = 0
        /// A hardware keyboard leaves only a bar.
        var keyboardIsShort = false
        private var keyboard: CGFloat { max(0, whole - aboveKeyboard) }
        /// The controls stand on a short bar, which takes every touch across
        /// the screen, however narrow it's drawn. A whole keyboard covers them.
        var lift: CGFloat {
            keyboardIsShort && (1..<120).contains(keyboard) ? keyboard + 8 : BottomControl.lift(safeBottom)
        }
        /// Told by its height: an iPad can report the bar somewhere above the
        /// place it's drawn in. One on its way out is below the screen.
        static func isShort(_ keyboard: CGRect, on screen: CGRect) -> Bool {
            (1..<120).contains(keyboard.height) && keyboard.minY < screen.maxY - 1
        }
        private var bar: CGFloat { controls + lift }
        var toolsLift: CGFloat { max(0, bar + 10 - keyboard) }
        /// What the page, which runs to the screen's foot, ends clear of.
        var pageBottom: CGFloat { controls == 0 ? 0 : safeBottom + bar + 16 }
    }

    private var bottomControls: some View {
        HStack(spacing: 10) {
            if aiFeatures.isEnabled && writingIsEditable {
                Button { askAssistant() } label: {
                    Image(systemName: "bubble.left.and.text.bubble.right").modifier(BottomControl())
                }
                .accessibilityLabel("Ask the Assistant")
                .modifier(HeaderGlass(shape: Capsule()))
            }
            if Self.showsReviewMarks(mode: mode, marksReviewable: marksReviewable) && reviewSession.count > 0 {
                reviewControl.modifier(HeaderGlass(shape: Capsule()))
            }
            Spacer(minLength: 0)
            HStack(spacing: 0) {
                if showsFilesButton { filesButton }
                modeMenu
            }
            .modifier(HeaderGlass(shape: Capsule()))
        }
        // Beyond this the four of them don't fit an iPhone's width.
        .dynamicTypeSize(...DynamicTypeSize.accessibility2)
        .buttonStyle(.plain)
        .accessibilityElement(children: .contain)
    }

    struct BottomControl: ViewModifier {
        static let size: CGFloat = 48
        /// The bar dips into the home indicator's margin, as the system's does.
        static func lift(_ safeBottom: CGFloat) -> CGFloat { safeBottom > 0 ? -6 : 10 }

        func body(content: Content) -> some View {
            content
                .font(.body.weight(.semibold))
                .imageScale(.large)
                .frame(minWidth: Self.size, minHeight: Self.size)
                .contentShape(Rectangle())
        }
    }

    private var modeMenu: some View {
        Menu {
            Button(action: { withAnimation { mode = .present } }) {
                Label("Present", systemImage: "rectangle.expand.vertical")
            }
            Button(action: { withAnimation { mode = .read } }) {
                Label("Read", systemImage: "book")
            }
            if canType {
                Divider()
                Button(action: { switchToMarkdownEdit() }) {
                    Label("Markdown Edit", systemImage: "chevron.left.forwardslash.chevron.right")
                }
                Button(action: { switchToVisualEdit() }) {
                    Label("Visual Edit", systemImage: "pencil")
                }
                Divider()
                Button(action: { showingMetadataEditor = true }) {
                    Label("Edit Metadata", systemImage: "info")
                }
            }
            if mode == .edit && syncIsOff {
                Divider()
                Section("Sync is off. This writing is saved on this device.") {}
            }
        } label: {
            Image(systemName: modeIcon).modifier(BottomControl())
        }
        .accessibilityLabel("Mode: \(modeLabel)")
    }

    /// The page's Markdown, or nothing from a page that doesn't answer in
    /// `seconds`: leaving doesn't wait on it for ever.
    static func readPage(_ coordinator: TipTapEditorCoordinator, within seconds: Double) async -> String? {
        await TipTapEditorCoordinator.answer(within: seconds) { coordinator.getContent(completion: $0) } ?? nil
    }

    /// The current mode's own icon, as its item in the mode menu shows it.
    private var modeIcon: String {
        switch mode {
        case .present: return "rectangle.expand.vertical"
        case .read: return "book"
        case .edit:
            return editMode == .visual ? "pencil" : "chevron.left.forwardslash.chevron.right"
        }
    }

    private var modeLabel: String {
        switch mode {
        case .present: return "Present"
        case .read: return "Read"
        case .edit: return editMode == .visual ? "Visual Edit" : "Markdown Edit"
        }
    }

    private var syncAccessibilityLabel: String {
        switch syncStatus {
        case .synced: "Synced"
        case .syncing: "Syncing"
        case .notSynced: "Waiting to sync"
        case .notAvailable: syncIsOff ? "Sync is off" : "Sync unavailable"
        }
    }

    /// Opens the deck made from this writing, or offers the choice when there
    /// is more than one.
    @ViewBuilder
    private var slidesButton: some View {
        if linkedDecks.count == 1, let entry = linkedDecks.first {
            Button { openDeck = entry } label: {
                Label("Slides", systemImage: "rectangle.on.rectangle")
            }
            .accessibilityLabel("Slides")
        } else {
            Menu {
                ForEach(linkedDecks) { entry in
                    Button(entry.title) { openDeck = entry }
                }
            } label: {
                Label("Slides", systemImage: "rectangle.on.rectangle")
            }
            .accessibilityLabel("Slides")
        }
    }

    private func reloadLinkedDecks() async {
        let writingID = devotional.meta.id
        let entries = await Task.detached(priority: .userInitiated) {
            PresentationDeckStorage.shared.entries(forWriting: writingID)
        }.value
        linkedDecks = entries
        if let openDeck, !entries.contains(where: { $0.id == openDeck.id }) {
            self.openDeck = nil
        }
    }

    /// Presenting's text size, kept for the next time.
    private func setPresentFontMultiplier(_ multiplier: CGFloat) {
        presentFontMultiplier = min(max(multiplier, 1.0), 4.0)
        try? UserDatabase.shared.updateSettings {
            $0.devotionalPresentFontMultiplier = Float(presentFontMultiplier)
        }
    }

    private func switchToVisualEdit() {
        withAnimation {
            mode = .edit
            editMode = .visual
        }
    }

    private func switchToMarkdownEdit() {
        withAnimation {
            mode = .edit
            editMode = .markdown
        }
    }

    // MARK: - Auto-save

    @State private var saveLine: WritingSaveLine
    @State private var owesPutBack = false
    /// A save is running or waiting its turn.
    private var isSaving: Bool { saveLine.isBusy }

    /// Shares the writing as a file, with the words now on the page. Those
    /// last saved or reported can hold a passage taken out since. Ends with
    /// the view: a page slow to answer mustn't share over what's shown next.
    private func shareDevotional() {
        sharing?.cancel()
        sharing = Task { @MainActor in
            let words = await wordsOnPage()
            guard !Task.isCancelled else { return }
            guard let words else {
                putBackToast = LampToast(
                    title: "Not Shared", message: "The writing is slow to respond. Please try again in a moment.",
                    systemImage: "exclamationmark.circle.fill", isError: true, seconds: 8
                )
                return
            }
            var shared = devotional
            do { try shared.take(words, from: opened) } catch {
                saveState = .error
                return
            }
            shared.leaveOutMedia(notLinkedIn: words)
            DevotionalSharingManager.shared.share(shared, moduleId: moduleId, store: store)
        }
    }

    /// The text as the page has it, or nil where the page doesn't say. It's
    /// asked again if another text was loaded meanwhile.
    private func wordsOnPage() async -> String? {
        let limit = ContinuousClock.now + .seconds(5)
        repeat {
            guard let page = tiptapCoordinator else { return markdownContent }
            let generation = documentGeneration
            var live: String?
            if mode == .edit {
                live = await Self.readPage(page, within: 5)
                guard live != nil else { return nil }
            } else if await !page.hasReportedItsEdits(within: 5) {
                // Not told yet that editing is over, or not answering.
                try? await Task.sleep(for: .milliseconds(50))
                continue
            }
            guard generation == documentGeneration, page === tiptapCoordinator else { continue }
            guard let live, live != markdownContent, isTyped(live) else { return markdownContent }
            return saveLine.pageText(live)
        } while ContinuousClock.now < limit && !Task.isCancelled
        return nil
    }

    #if DEBUG && targetEnvironment(simulator)
    /// Set by a test that must see another save do the saving.
    static var autosaveIsHeld = false
    #endif

    private func scheduleAutoSave() {
        hasUnsavedChanges = true
        #if DEBUG && targetEnvironment(simulator)
        if Self.autosaveIsHeld { return }
        #endif

        guard !saveLine.access.isStopped else { return }
        // Don't schedule a new save if one is already pending
        if saveTask != nil {
            return
        }

        // A picture can finish copying after the view closes. Until this
        // saves the writing, nothing stored names it.
        let files = saveLine.holdFiles()
        saveTask = Task { @MainActor in
            defer { files.end() }
            // Wait 3 seconds before saving
            try? await Task.sleep(nanoseconds: 3_000_000_000)

            guard !Task.isCancelled else {
                saveTask = nil
                return
            }

            // Ensure minimum time between saves (5 seconds)
            let timeSinceLastSave = Date().timeIntervalSince(lastSaveTime)
            if timeSinceLastSave < 5.0 {
                let additionalWait = UInt64((5.0 - timeSinceLastSave) * 1_000_000_000)
                try? await Task.sleep(nanoseconds: additionalWait)
            }

            guard !Task.isCancelled else {
                saveTask = nil
                return
            }

            // Let edits made while the database writes schedule their own
            // autosave. The line owns the running save from here.
            saveTask = nil
            await saveNow()
        }
    }

    @MainActor
    @discardableResult
    private func saveNow() async -> WriteOutcome {
        saveState = .saving
        let outcome = await saveLine.run { await performSave() }
        // How sync stands, once the save is in: a slow server doesn't hold
        // up the save after it.
        if case .saved = outcome { await checkSyncStatus() }
        return outcome
    }

    // A refusal changes the computed mode immediately. Once the page is
    // back in rich text its Markdown may no longer match what was typed.
    private func readMarkdownBeforeStop() async {
        guard mode == .edit, editMode == .markdown, let page = tiptapCoordinator else { return }
        let generation = documentGeneration
        guard let live = await Self.readPage(page, within: 1),
              generation == documentGeneration, page === tiptapCoordinator,
              mode == .edit, editMode == .markdown, live != markdownContent else { return }
        markdownContent = saveLine.pageText(live)
        hasUnsavedChanges = true
    }

    /// One save, in its turn on the line.
    @MainActor
    private func performSave() async -> WriteOutcome {
        guard !saveLine.access.isStopped else {
            saveState = .idle
            return .ended
        }
        // Saved already by the save before it in line.
        guard hasUnsavedChanges else {
            if saveState == .saving { saveState = .idle }
            return baseLastModified.map { .saved($0) } ?? .failed
        }

        let write: PersonalWriteDoor.Entry
        do {
            try store.database.requireClaimed(.devotional)
            write = try await saveLine.enter()
        } catch {
            if error is ModuleDatabase.KindNotReady || error as? PersonalWriteEnded == .unfinished {
                await readMarkdownBeforeStop()
            }
            saveState = .idle
            return saveLine.refused(error)
        }
        return await store.database.personalWrites.run(as: write) {
            guard await stillOwesPutBack() else { return await performSave(in: write) }
            let outcome = await performSave(in: write, puttingBack: true)
            owesPutBack = outcome == .failed
            return outcome
        }
    }

    /// A put-back failed, and the row is still gone. Only a put-back asks
    /// core whether the writing may return.
    private func stillOwesPutBack() async -> Bool {
        guard owesPutBack else { return false }
        if let _ = try? await store.storedSecond(id: devotional.meta.id) { owesPutBack = false }
        return owesPutBack
    }

    /// A document was saved beside this writing after another device deleted
    /// it, and the row has gone. The text here may be the only copy left, so
    /// it goes back even with nothing typed. How that ends is settled as any
    /// save's is.
    private func putBack(_ id: String, in write: PersonalWriteDoor.Entry) async -> WriteOutcome {
        // A recovery moved this view on to a copy with an ID of its own.
        guard !saveLine.access.isStopped, LampExactID.same(id, devotional.meta.id) else { return .ended }
        // Back already: a save ahead of this one in line put it there.
        if let second = try? await store.storedSecond(id: devotional.meta.id) { return .saved(second) }
        // Typing the page has yet to report is part of what's saved.
        let page = await takeUnreported()
        let outcome = await performSave(in: write, puttingBack: true)
        // Stored nowhere now, so it's still to save, typed in again or not.
        owesPutBack = outcome == .failed
        if owesPutBack { scheduleAutoSave() }
        // So may be what a page that didn't answer holds.
        if page == .unread { hasUnsavedChanges = true }
        return outcome
    }

    private enum PageRead { case unread, nothingNew, typed }

    /// Takes in what was typed in the page's last moment: it reports typing
    /// only after a pause, so nothing unsaved here says nothing of the page.
    @discardableResult
    private func takeUnreported(within seconds: Double = 1) async -> PageRead {
        guard mode == .edit, let page = tiptapCoordinator, !saveLine.access.isStopped else { return .nothingNew }
        let generation = documentGeneration
        guard let live = await Self.readPage(page, within: seconds) else { return .unread }
        guard generation == documentGeneration, page === tiptapCoordinator, mode == .edit,
              live != markdownContent, isTyped(live) else { return .nothingNew }
        markdownContent = saveLine.pageText(live)
        hasUnsavedChanges = true
        return .typed
    }

    /// Reads the page a last time as the view goes, whatever was saved
    /// before, and saves what that adds. After the saves in line, which can
    /// take some of it themselves. Nobody waits for this, so a slow page has
    /// longer to answer.
    private func saveUnreported(_ departure: WritingSaveLine.Departure) {
        guard mode == .edit, !saveLine.access.isStopped, let page = tiptapCoordinator?.webView else { return }
        let files = saveLine.holdFiles()
        Task {
            defer { files.end() }
            await saveLine.drained()
            await takeUnreported(within: 5)
            // It would have gone with the view.
            withExtendedLifetime(page) {}
            // Read just now, or reported while this waited.
            guard hasUnsavedChanges, markdownContent != departure.edit.markdown else { return }
            let earlier = departure.edit
            departure.received(markdownContent)
            let closing = saveNowSync(departure)
            await unstored?.retainIfStopped(saveLine, dirty: true, closing: closing, departure: departure)?.value
            // This one has all of it, saved or kept.
            unstored?.remove(earlier)
        }
    }

    @MainActor
    private func performSave(in write: PersonalWriteDoor.Entry, puttingBack: Bool = false) async -> WriteOutcome {
        // The write as the view goes is in this line too, so it's stored
        // already if it was asked for first; what it stored is judged from.
        let base = saveLine.base(over: baseLastModified)
        // A newer copy stored since this one was loaded (another device's,
        // or the assistant's, brought by sync) is never written over: the
        // edits here are kept as a copy of their own beside it. Asked before
        // the text is taken, so nothing reported meanwhile is left out of
        // what's saved.
        let storedIsNewer = await Self.storedIsNewer(id: devotional.meta.id, than: base, in: store)

        // If in visual edit mode, sync from visual editor first
        if mode == .edit && editMode == .visual {
            syncMarkdownFromVisualEditor()
        }

        guard syncBlocksFromMarkdown() else { return .failed }
        let edit = liveEdit
        let snapshot = saveLine.takeSnapshot()

        if storedIsNewer {
            // Not kept, if the copy couldn't be written: still to save.
            return await keepBesideNewer() ? .keptCopy : .failed
        }

        do {
            // Debug: Log media array before save
            print("[DevotionalView] Saving devotional '\(devotional.meta.title)' with \(devotional.media?.count ?? 0) media items")
            if let media = devotional.media {
                for ref in media {
                    print("[DevotionalView]   - Media: \(ref.id) -> \(ref.filename)")
                }
            }

            // Reserve the carry before waiting on the database so a turn's
            // draft taken in meanwhile is marked after the carry. Prose
            // clears run outside this line.
            let previous = persistedMarkdown
            let writingID = devotional.meta.id
            let carry = marksReviewable ? WritingReviewMarks.reserveCarry(for: writingID, in: write) : nil
            let written: ModuleDatabase.HeldWritingSave
            do {
                written = try await saveLine.saveHeld(edit, moduleId: moduleId, over: base, snapshot: snapshot,
                                                       puttingBack: puttingBack, store: store, liveMedia: { devotional.media },
                                                       beforeStop: readMarkdownBeforeStop)
            } catch {
                carry?.reservation.giveUp()
                throw error
            }
            if saveLine.didRecover(snapshot) {
                carry?.reservation.giveUp()
                return followRecovery(of: edit)
            }
            let committed: Int
            switch written {
            case .saved(let second):
                committed = second
            case .putBack(let second):
                committed = second
                Self.sayPutBack(devotional)
            case .newer:
                // Newer by the time it was written: kept beside it instead.
                carry?.reservation.giveUp()
                return await keepBesideNewer() ? .keptCopy : .failed
            case .notStored:
                // Deleted on this device while it was open: it stays deleted.
                // Stopped, what was typed is kept to copy.
                carry?.reservation.giveUp()
                if !saveLine.access.isStopped { hasUnsavedChanges = false }
                saveState = .idle
                return .deletedHere
            }
            if let carry {
                WritingReviewMarks.carry(carry, for: writingID, from: previous, to: edit.markdown, savedAs: committed)
            }
            // Compare before updating the revision on the live writing.
            if edit == liveEdit { hasUnsavedChanges = false }
            devotional.meta.lastModified = max(devotional.meta.lastModified ?? committed, committed)
            baseLastModified = max(baseLastModified ?? committed, committed)
            persistedMarkdown = edit.markdown
            lastSaveTime = Date()
            saveState = .saved
            print("[DevotionalView] Saved devotional: \(devotional.meta.title)")

            // Clear saved indicator after 3 seconds
            Task { @MainActor in
                try? await Task.sleep(for: .seconds(3))
                if saveState == .saved {
                    saveState = .idle
                }
            }

            // A restore owed for the writing is recorded if this text holds it.
            await WritingRestoreObligations.shared.settle(
                writingID: devotional.meta.id, saved: edit.markdown, current: markdownContent, in: write
            )
            return .saved(committed)
        } catch {
            print("[DevotionalView] Failed to save: \(error)")
            if error is ModuleDatabase.KindNotReady {
                await readMarkdownBeforeStop()
                saveState = .idle
                return saveLine.refused(error)
            }
            saveState = .error
            // Don't crash - just log the error
            // User can try again or the next auto-save will retry
            return .failed
        }
    }

    /// The writing as stored is newer than the copy here (another device's,
    /// or the assistant's, brought by sync): the edits here are kept as a
    /// writing of their own beside it, never written over it. False where
    /// they weren't kept, and are still to save.
    private func keepBesideNewer() async -> Bool {
        // Nothing here unsaved (an autosave left queued after the edits
        // were saved): there's nothing to keep, and the newer version is
        // shown once it can be.
        guard hasUnsavedChanges else {
            saveState = .idle
            Task { @MainActor in await takeInNewerStoredCopy() }
            return true
        }
        // Editing stops first and the editor is read once more, so
        // nothing typed while the copy is saved is left out of it.
        if mode == .edit {
            let live: String?
            let generation = documentGeneration
            if let coordinator = tiptapCoordinator {
                live = await Self.readPage(coordinator, leaving: { withAnimation { mode = .read } }, visual: editMode == .visual)
            } else {
                live = nil
                withAnimation { mode = .read }
            }
            if let live, live != markdownContent, isTyped(live), generation == documentGeneration {
                takingInStoredCopy = true
                markdownContent = saveLine.pageText(live)
            }
        }
        let kept = liveEdit
        // Taken after the editor's last read: a save the view queued as it
        // went, while that read was under way, took older text than this.
        let through = saveLine.takeSnapshot()
        guard let copy = await Self.keepAsCopy(
            kept, moduleId: moduleId, over: saveLine.keptCopy, store: store, since: saveLine.since
        ) else {
            // Not kept: the edits stay here, unsaved, for the next try.
            do {
                try store.database.requireClaimed(.devotional)
                saveState = .error
            } catch {
                saveState = .idle
                saveLine.refused(error)
            }
            return false
        }
        saveLine.kept(copy, through: through, text: kept.markdown)
        keptEdits(as: copy.title, holding: kept)
        return true
    }

    /// Nil where nothing can be saved any more.
    private func saveNowSync(_ departure: WritingSaveLine.Departure) -> Task<WriteOutcome, Never>? {
        guard !saveLine.access.isStopped else { return nil }
        // If in visual edit mode, sync from visual editor first
        if mode == .edit && editMode == .visual {
            syncMarkdownFromVisualEditor()
        }

        guard syncBlocksFromMarkdown() else { return Task { .failed } }

        let base = baseLastModified
        // Dated for good when its turn comes, after what's before it in
        // line; this, meanwhile, for what the view compares while it lasts.
        devotional.meta.lastModified = Int(Date().timeIntervalSince1970)
        lastSaveTime = Date()
        let previous = persistedMarkdown
        persistedMarkdown = markdownContent
        // In line before the write, as a save's carry always is.
        let marked = marksReviewable ? devotional.meta.id : nil

        // Kept, so what depends on it (asking the assistant) can wait for it.
        let captured = liveEdit
        let page = mode == .edit ? tiptapCoordinator : nil
        let modId = moduleId
        // In line after a save under way (an autosave's), rather than not
        // at all: it holds what was typed since that save took its text. The
        // editor can move to a recovered ID, then take in more pictures, while
        // this waits, so it's read again as its turn comes.
        let line = saveLine
        let live: @MainActor () async -> WritingSaveLine.Edit? = {
            if let page, page === tiptapCoordinator,
               let text = await Self.readPage(page, within: 1), isTyped(text) {
                let finalText = line.pageText(text)
                departure.received(finalText)
                markdownContent = finalText
            }
            guard syncBlocksFromMarkdown() else { return nil }
            return liveEdit
        }
        let write = line.enqueueLeaving(over: base, text: captured.markdown, carry: { write in
            marked.map { WritingReviewMarks.reserveCarry(for: $0, in: write) }
        }) { base, keptCopy, snapshot, carry in
            guard let edit = await live() else {
                carry?.reservation.giveUp()
                hasUnsavedChanges = true
                return .failed
            }
            guard !line.access.isStopped else {
                carry?.reservation.giveUp()
                hasUnsavedChanges = true
                return .failed
            }
            let moved = !LampExactID.same(edit.writing.id, captured.writing.id)
            if moved { carry?.reservation.giveUp() }
            let puttingBack = await stillOwesPutBack()
            return await Self.writeAsTheViewGoes(
                edit, moduleId: moved ? WritingCollection.id : modId,
                base: moved ? line.storedRevision : base, line: line, store: store, snapshot: snapshot, puttingBack: puttingBack,
                liveMedia: { devotional.media }, recovered: { followRecovery(of: edit) },
                keptCopy: keptCopy, previous: previous, carry: moved ? nil : carry,
                stored: { committed in
                    saveFailed = false
                    persistedMarkdown = edit.markdown
                    baseLastModified = max(baseLastModified ?? committed, committed)
                    devotional.meta.lastModified = max(devotional.meta.lastModified ?? committed, committed)
                },
                failed: {
                    hasUnsavedChanges = true
                    saveState = .error
                },
                kept: { copy in
                    line.kept(copy, through: snapshot, text: edit.markdown)
                    keptEdits(as: copy.title, holding: edit)
                }
            )
        }
        inFlightWrite = write
        hasUnsavedChanges = false
        return write
    }

    private func countOpen(_ next: LampExactID?) {
        if let id = countedID {
            let remaining = (Self.openWritings[id] ?? 1) - 1
            Self.openWritings[id] = remaining > 0 ? remaining : nil
        }
        countedID = next
        saveLine.countedAs = next
        if let next { Self.openWritings[next, default: 0] += 1 }
    }

    private func followRecovery(of edit: WritingSaveLine.Edit) -> WriteOutcome {
        let name = saveLine.moduleName ?? "The writing module"
        defer {
            Self.sayRecovery(saveLine.recovery, moduleName: name, id: devotional.id, leftDocuments: saveLine.leftDocuments)
        }
        let live = liveEdit
        if live == edit { hasUnsavedChanges = false }
        guard saveLine.recovery != nil, let second = saveLine.storedRevision else {
            saveState = .idle
            return .deletedHere
        }
        let current = saveLine.followingRecovery(live)
        moduleId = WritingCollection.id
        devotional = current.writing
        opened = current.opened
        if countedID != nil { countOpen(LampExactID(devotional.id)) }
        documentGeneration += 1
        baseLastModified = second
        persistedMarkdown = saveLine.recovery?.updatingLinks(in: edit.markdown)
        tiptapCoordinator?.setMediaMap(buildMediaMap())
        if current.markdown != markdownContent {
            takingInStoredCopy = true
            markdownContent = current.markdown
            // TipTap reports typing after a delay. Only replace the page
            // we actually rewrote. A later report goes through pageText.
            tiptapCoordinator?.load(current.markdown, ifHolding: [live.markdown]) { _ in }
        }
        saveState = .saved
        return .saved(second)
    }

    static func sayRecovery(
        _ recovery: LampWritingRecovery?, moduleName: String, id: String, leftDocuments: WritingSaveLine.LeftDocuments? = nil
    ) {
        var message: String
        if let recovery {
            let title = recovery.writing.title
            switch recovery.destination {
            case .rescuedCopy:
                message = "\(moduleName) was deleted. Your edits were saved in the rescued copy of “\(title)” in My Writing."
            case .newItem:
                message = "\(moduleName) was deleted, so “\(title)” was saved in My Writing as a new item."
            case .besideRescuedCopy:
                message = "\(moduleName) was deleted. Your edits to “\(title)” were saved as a new item beside the rescued copy in My Writing."
            }
            if recovery.droppedPictures { message += " Its pictures and recordings could not be kept." }
            switch leftDocuments {
            case .follow: message += " Its other files follow at the next sync."
            case .stay: message += " Its other files could not come with it."
            case nil: break
            }
        } else {
            message = "\(moduleName) was deleted, so the empty draft was discarded."
        }
        let notice = LampToast(title: "My Writing", message: message, seconds: 8)
        NotificationCenter.default.post(name: .writingPutBack, object: nil,
                                        userInfo: ["id": id, "title": notice.title, "notice": notice])
    }

    /// The notice that a save put back a writing deleted on another device
    /// while it was open here.
    static func putBackNotice(_ title: String) -> LampToast {
        LampToast(
            title: "“\(title)” Is Back",
            message: "It was deleted on another device while it was open here. Your edits brought it back.",
            systemImage: "arrow.uturn.backward.circle.fill",
            seconds: 6
        )
    }

    /// Writings open in a writing view now, counted, so the app says a
    /// writing was put back only where no writing view of it is showing,
    /// which says so itself: from under a sheet it wouldn't be seen.
    @MainActor @Observable fileprivate final class OpenEditors {
        var counts: [LampExactID: Int] = [:]
    }
    private static let editors = OpenEditors()
    @MainActor static var openWritings: [LampExactID: Int] {
        get { editors.counts }
        set { editors.counts = newValue }
    }

    /// Says that a save put back a writing deleted on another device while
    /// it was open here: in its writing view, or the app's, once that's gone.
    @MainActor
    static func sayPutBack(_ writing: Devotional) {
        NotificationCenter.default.post(
            name: .writingPutBack, object: nil, userInfo: ["id": writing.meta.id, "title": writing.meta.title]
        )
    }

    /// The write made as the view goes, off the main thread, so it finishes
    /// whether or not the view is still there. A newer copy stored meanwhile
    /// is kept, and these edits saved beside it.
    nonisolated private static func writeAsTheViewGoes(
        _ edit: WritingSaveLine.Edit, moduleId modId: String, base: Int?,
        line: WritingSaveLine, store: WritingStore, snapshot: Int, puttingBack: Bool, liveMedia: @escaping @MainActor () -> [DevotionalMediaReference]?,
        recovered: @escaping @MainActor () -> WriteOutcome,
        keptCopy: WritingSaveLine.KeptCopy?,
        previous: String?, carry: LampWritingReviewWork.Carry?,
        stored: @escaping @MainActor (Int) -> Void,
        failed: @escaping @MainActor () -> Void,
        kept: @escaping @MainActor (WritingSaveLine.KeptCopy) -> Void
    ) async -> WriteOutcome {
        let devToSave = edit.writing, keptMarkdown = edit.markdown
        // Not inherited by what outlives the view.
        let door = store.database.personalWrites
        guard let write = door.handOn() else { return .ended }
        return await Task.detached { await door.run(as: write) {
            // Stored unless what's stored is newer, checked as it's written;
            // only then is it what the next save is judged against.
            if await !Self.storedIsNewer(id: devToSave.meta.id, than: base, in: store) {
                do {
                    let written = try await line.saveHeld(
                        edit, moduleId: modId, over: base,
                        snapshot: snapshot, puttingBack: puttingBack, store: store, liveMedia: liveMedia
                    )
                    if await line.didRecover(snapshot) {
                        carry?.reservation.giveUp()
                        return await recovered()
                    }
                    if case .notStored = written {
                        // Deleted on this device after it was left: it stays
                        // deleted.
                        carry?.reservation.giveUp()
                        return .deletedHere
                    }
                    let committed: Int? = switch written {
                    case .saved(let second): second
                    case .putBack(let second): second
                    case .newer, .notStored: nil
                    }
                    if case .putBack = written { await MainActor.run { sayPutBack(devToSave) } }
                    if let committed {
                        await MainActor.run {
                            stored(committed)
                            if let carry {
                                WritingReviewMarks.carry(
                                    carry, for: devToSave.meta.id, from: previous, to: keptMarkdown, savedAs: committed
                                )
                            }
                            // The writer's text unknown: this view is going,
                            // and another may hold a restore it never saw.
                            // Nothing is taken as undone.
                            let owedThen = WritingRestoreObligations.shared.owedNow(for: devToSave.meta.id)
                            guard let settling = write.handOn() else { return }
                            Task {
                                defer { settling.end() }
                                await WritingRestoreObligations.shared.settle(
                                    writingID: devToSave.meta.id, saved: keptMarkdown, owedThen: owedThen, in: settling
                                )
                            }
                        }
                        return .saved(committed)
                    }
                } catch {
                    carry?.reservation.giveUp()
                    print("[DevotionalView] Failed to save on disappear: \(error)")
                    await MainActor.run {
                        failed()
                        line.stopIfNotReady(error)
                    }
                    return .failed
                }
            }
            // Newer: these edits are kept beside it. Not this writing's
            // text, so its marks stay as they are.
            carry?.reservation.giveUp()
            guard let copy = await Self.keepAsCopy(edit, moduleId: modId, over: keptCopy, store: store, since: line.since) else {
                // Not kept: still unsaved here, for the next try.
                await MainActor.run {
                    failed()
                    do { try store.database.requireClaimed(.devotional) } catch { line.stopIfNotReady(error) }
                }
                return .failed
            }
            await MainActor.run { kept(copy) }
            return .keptCopy
        } }.value
    }

    /// The edits here went into a copy of their own, beside a newer version
    /// stored meanwhile: said, and the newer version shown in their place,
    /// editing left so no later save writes over it.
    ///
    /// `kept` is the writing and text the copy holds. Changed again since
    /// (editing taken up, or its details changed, while the copy saved),
    /// what's here stays, unsaved: the next save finds the newer version
    /// too, and keeps all of it as well.
    private func keptEdits(as title: String, holding kept: WritingSaveLine.Edit) {
        saveFailed = false
        keptEditsNotice = "This writing changed on another device or by the assistant while you edited it. Your edits were kept as “\(title)”."
        keptCopies += 1
        let unchanged = mode != .edit && kept == liveEdit
        if unchanged {
            hasUnsavedChanges = false
            saveTask?.cancel()
            saveTask = nil
            saveState = .idle
        } else {
            // What's shown isn't the writing's stored text, which is the
            // newer version: unsaved until a save keeps it too.
            persistedMarkdown = nil
            hasUnsavedChanges = true
        }
        Task { @MainActor in
            // Handled here either way, so later asks and saves don't take it
            // for a conflict still to come.
            // Once every save in line is done: one still waiting would turn
            // the refresh away, and the stale original would stay shown.
            let write = inFlightWrite
            await saveLine.drained()
            if inFlightWrite == write { inFlightWrite = nil }
            if unchanged { await takeInNewerStoredCopy(regardless: true) }
        }
    }

    /// What the page and the view hold as editing begins, for `isTyped`.
    private func beginEditing(on page: TipTapEditorCoordinator?) {
        editBaseline = nil
        heldAtEditStart = markdownContent
        let generation = documentGeneration
        page?.getContent { text in
            if generation == documentGeneration, mode == .edit { editBaseline = text }
        }
    }

    /// Whether text read from the page holds typing, not only the page's own
    /// way of writing the Markdown it was given: it's unlike the page as
    /// editing began, or the page has reported edits since (an undo back to
    /// the start is typing too).
    private func isTyped(_ live: String) -> Bool {
        // The body, not the details: a title changed alone leaves the page as
        // it began, whose Markdown isn't the stored text's to replace.
        if markdownContent != heldAtEditStart { return true }
        guard let editBaseline else { return false }
        return live != editBaseline
    }

    // MARK: - Review marks

    /// Whether the assistant's changes to this writing are kept marked (the
    /// writer asked for it, AI is on, and the writing is one the assistant
    /// may change): the marks carried through its saves, and its files'
    /// shown, whatever mode it's in.
    private var marksReviewable: Bool {
        #if DEBUG
        if UserDefaults.standard.bool(forKey: "ReviewMarksDemo") { return aiFeatures.isEnabled && writingIsEditable }
        #endif
        return aiFeatures.marksReviews && writingIsEditable
    }

    private var editing: Bool { mode == .edit }

    static func showsReviewMarks(mode: DevotionalViewMode, marksReviewable: Bool) -> Bool {
        marksReviewable && mode != .present
    }

    #if DEBUG
    /// Files for the simulator's Files sheet with `-OtherFilesDemo YES`.
    nonisolated private static func seedOtherFilesDemo(id: String, marks: Bool) {
        let store = LibrarySyncPass.documentStore
        guard (try? store.documents(writingID: id))?.isEmpty != false else { return }
        let outline = """
            # Outline

            1. The shepherd **knows** his sheep
               - by name (v. 3)
               - and leads them out
            2. The sheep *know* his voice
            3. Other sheep, one flock

            > I am the good shepherd. (John 10:11)

            ## Images

            | Image | Verse | Meaning |
            |:--|:--|:--|
            | Door | 10:7 | The only way in to the fold, and so to *life* |
            | Shepherd | 10:11 | One who lays down his life for the sheep, as a hired hand will not |

            ```
            John 10:11  ego eimi ho poimen ho kalos
            ```
            """
        func seed(_ name: String, _ text: String, signed: Bool = false) {
            _ = try? store.write(
                LampWritingDocumentText.encode(text, keepingSignature: signed), writingID: id, name: name, replacing: nil
            )
        }
        seed("outline.md", outline)
        seed("sources.txt", "John 10:1-18\nPsalm 23\nEzekiel 34")
        let copy = LampWritingWorkspaceLayout.keptCopyName(of: "outline.md", device: "iPhone", at: Date())
        seed(copy, "# Outline\n\n1. The shepherd knows his own")
        let signed = "The shepherd calls his sheep by name.\n\nThey know his voice and follow him."
        seed("signed.md", signed, signed: true)
        // The same Latin-1 sample for both readers.
        if let latin1 = "Café notes\n\nRésumé of John 10:1-18".data(using: .isoLatin1) {
            for name in ["legacy.txt", "legacy.md"] {
                _ = try? store.write(latin1, writingID: id, name: name, replacing: nil)
            }
        }
        guard marks else { return }
        let signedReview = LampWritingReview(writingID: id, document: "signed.md")
            .markingAssistantChange(from: signed.replacingOccurrences(of: "calls", with: "knows"), to: signed)
        _ = try? LibrarySyncPass.reviewStore.save(signedReview)
        // The outline as the assistant changed it.
        let before = outline
            .replacingOccurrences(of: "2. The sheep *know* his voice", with: "2. The sheep hear his voice")
            .replacingOccurrences(of: "The only way in to the fold, and so to *life*", with: "The way in")
            .replacingOccurrences(of: "## Images", with: "## Images\n\nThree pictures in one discourse.")
        var marked = LampWritingReview(writingID: id, document: "outline.md").markingAssistantChange(from: before, to: outline)
        marked.document = "outline.md"
        _ = try? LibrarySyncPass.reviewStore.save(marked)
    }

    /// For looking at the marks in the simulator, which has no Mac to make
    /// them: launch with `-ReviewMarksDemo YES`, and the second sentence of
    /// the writing's first long paragraph, or its last paragraph, reads as
    /// the assistant's.
    private func seedReviewMarksDemo() {
        let store = LibrarySyncPass.reviewStore
        let id = devotional.meta.id
        guard (try? store.review(writingID: id))?.isEmpty != false else { return }
        let text = markdownContent
        let paragraphs = text.components(separatedBy: "\n\n")
        let old: String
        if let paragraph = paragraphs.first(where: { $0.count > 80 && !$0.hasPrefix("#") }),
           let stop = paragraph.range(of: ". ") {
            old = text.replacingOccurrences(of: paragraph, with: String(paragraph[..<stop.lowerBound]) + ".")
        } else {
            // A short writing: its last paragraph is the assistant's.
            old = paragraphs.dropLast().joined(separator: "\n\n")
        }
        guard old != text else { return }
        try? store.save(LampWritingReview(writingID: id).markingAssistantChange(from: old, to: text))
    }
    #endif

    private struct ReviewFollowing: Equatable {
        let writingID: String
        let isShown: Bool
    }

    /// The page shows the session's marks and sends its clears and restores
    /// back, and takes in the text a restore works out.
    private func connectReviewMarks(to coordinator: TipTapEditorCoordinator) {
        coordinator.setReviewMarks(reviewSession.markedMarkdown, changes: reviewSession.markedChanges)
        reviewSession.onMarksChanged = { [weak coordinator] marked, changes in
            coordinator?.setReviewMarks(marked, changes: changes)
        }
        coordinator.connectReviewActions(editing: { editing }, clear: { [weak reviewSession] marked, pageText in
            reviewSession?.clear(markedMarkdown: marked, pageText: pageText, answersPage: true, wholeBlock: true)
        }, restore: { [weak reviewSession] changeID, pageText in
            reviewSession?.restore(changeID: changeID, pageText: pageText)
        })
        reviewSession.applyRestore = { [weak coordinator] text, expected in
            guard let coordinator else { return nil }
            // A newer copy stored since this one was loaded would take the
            // save as a copy of its own beside it: the restore would never
            // reach this writing.
            guard await !Self.storedIsNewer(id: devotional.meta.id, than: baseLastModified, in: store) else { return nil }
            guard editing else { return nil }
            let generation = documentGeneration
            let restored = await withCheckedContinuation { continuation in
                coordinator.restoreWording(text, expecting: expected) { continuation.resume(returning: $0) }
            }
            // A newer copy put in place meanwhile (a turn's draft) isn't
            // written over by the text the restore was made in.
            guard documentGeneration == generation, let restored else { return nil }
            // Taken now, not when the page next reports its edits, so the
            // save made for it holds it.
            markdownContent = restored
            return restored
        }
        reviewSession.line = saveLine
        reviewSession.saveRestored = { _ in
            // Its own save, after any in flight, which took the text before
            // the restore. One that fails is tried again a few times; one
            // kept as a copy beside a newer writing isn't, and one whose
            // writing was deleted here wasn't recorded at all.
            for attempt in 0..<3 {
                if attempt > 0 { try? await Task.sleep(for: .seconds(1)) }
                while isSaving { try? await Task.sleep(for: .milliseconds(50)) }
                hasUnsavedChanges = true
                switch await saveNow() {
                case .saved, .keptCopy: return true
                case .deletedHere, .ended: return false
                case .failed: continue
                }
            }
            return false
        }
        coordinator.onReviewMarksRejected = { [weak reviewSession] in
            reviewSession?.marksRejected()
        }
        coordinator.onReviewMarksPartlyDrawn = { [weak reviewSession] unshown in
            reviewSession?.marksPartlyDrawn(unshown: unshown)
        }
        coordinator.onReviewMarksDrawn = { [weak reviewSession] in
            reviewSession?.marksDrawn()
        }
        coordinator.onReviewMarksStale = { [weak reviewSession] in
            reviewSession?.refreshMarks()
        }
    }

    private var unshownReviewMessage: String {
        editing
            ? "Some changes can’t be shown here. Mark All as Reviewed clears them too."
            : "Some changes can’t be shown here. They’re still counted."
    }

    /// Step through changes in either mode. Only editing can clear or restore them.
    private var reviewControl: some View {
        Menu {
            if mode == .edit && editMode == .markdown {
                Section("Changes are marked in Visual") {
                    Button(action: { switchToVisualEdit() }) {
                        Label("Visual Edit", systemImage: "pencil")
                    }
                }
            } else {
                if reviewSession.unshownMarks > 0 {
                    Section {
                        Text(unshownReviewMessage)
                    }
                }
                // Each selects the change it lands on, for the two below it.
                Section {
                    Button(action: { tiptapCoordinator?.goToReviewMark(forward: true) }) {
                        Label("Next Change", systemImage: "chevron.down")
                    }
                    Button(action: { tiptapCoordinator?.goToReviewMark(forward: false) }) {
                        Label("Previous Change", systemImage: "chevron.up")
                    }
                }
                if editing {
                    Button(action: markSelectionAsReviewed) {
                        Label("Mark Selection as Reviewed", systemImage: "text.badge.checkmark")
                    }
                    if reviewSession.canRestore {
                        Button(action: restoreSelection) {
                            Label("Restore Original Wording", systemImage: "arrow.uturn.backward")
                        }
                    }
                }
            }
            if editing {
                Button(action: { markAllAsReviewed() }) {
                    Label("Mark All as Reviewed", systemImage: "checkmark.circle")
                }
            }
        } label: {
            // The count beside the mark: a bar's label shows its icon alone.
            // A warning in its place where some couldn't be marked.
            ReviewCount(count: reviewSession.count, someUnshown: reviewSession.unshownMarks > 0)
        }
        .accessibilityLabel(
            (reviewSession.count == 1 ? "1 to Review" : "\(reviewSession.count) to Review")
                + (reviewSession.unshownMarks > 0 ? ", some can’t be shown here" : "")
        )
        .accessibilityHint("Passages the assistant changed that you haven’t read yet")
    }

    /// In the largest text only the count, or the warning, has room beside
    /// the bar's other controls.
    struct ReviewCount: View {
        let count: Int
        let someUnshown: Bool

        var body: some View {
            ViewThatFits(in: .horizontal) {
                HStack(spacing: 4) {
                    icon
                    number
                }
                .padding(.horizontal, 12)
                .modifier(BottomControl())
                Group { if someUnshown { icon } else { number } }
                    .padding(.horizontal, 12)
                    .modifier(BottomControl())
            }
        }

        private var icon: some View {
            Image(systemName: someUnshown ? "exclamationmark.triangle" : "checkmark.circle")
        }

        private var number: some View {
            Text(count, format: .number).monospacedDigit().lineLimit(1)
        }
    }

    private func markAllAsReviewed() {
        guard editing else { return }
        reviewSession.clearAll()
    }

    private func markSelectionAsReviewed() {
        tiptapCoordinator?.reviewMarkdownForSelection { marked, pageText in
            guard editing, let marked else { return }
            reviewSession.clear(markedMarkdown: marked, pageText: pageText)
        }
    }

    /// Puts back every change the selection touches, or none: by their ids,
    /// as the page has them, so a link round the selection doesn't widen it
    /// to a change beside it, and the record decides each, those the page
    /// stopped offering too. Touching none, it's said so, never asked about
    /// by the selection's range, which a link round it would widen to a
    /// change beside it. Where it touches a passage sent with no id, the
    /// range is asked about, for the record to say which no it is: that
    /// passage, touched either way, refuses the whole.
    private func restoreSelection() {
        tiptapCoordinator?.reviewChangesForSelection { ids, unnamed, caret, marked, pageText in
            guard editing else { return }
            if unnamed, let marked {
                reviewSession.restore(markedMarkdown: marked, pageText: pageText)
            } else if !ids.isEmpty {
                reviewSession.restore(changeID: ids, pageText: pageText)
            } else {
                reviewSession.refuseNothingSelected(caret: caret)
            }
        }
    }

    /// The page's text as editing ends, typing its debounced report hasn't
    /// brought yet included. Editing stops first, so nothing more is typed
    /// after; but Markdown editing is read before it stops, since stopping
    /// turns the page back to rich text, whose Markdown isn't what was
    /// typed (a fourth-level heading, a comment).
    @MainActor
    static func readPage(_ coordinator: TipTapEditorCoordinator, leaving: () -> Void, visual: Bool) async -> String? {
        func read() async -> String? {
            await withCheckedContinuation { continuation in
                coordinator.getContent { continuation.resume(returning: $0) }
            }
        }
        if visual {
            leaving()
            return await read()
        }
        let live = await read()
        leaving()
        return live
    }

    /// Whether the writing as stored is newer than `base`, the revision this
    /// copy began from. Read from the row itself: decoding a writing with no
    /// date gives it the time it was read, which would look newer every time.
    nonisolated static func storedIsNewer(id: String, than base: Int?, in store: WritingStore = .shared) async -> Bool {
        guard let stored = try? await store.storedSecond(id: id) else { return false }
        return stored > (base ?? 0)
    }

    /// Saves an edit as a writing of its own, "(your edits)", with its media,
    /// beside a newer version of it. Its text is taken in here: more can have
    /// been typed since the save that met the newer version took it. Over
    /// `earlier`, the copy these edits were kept as already, while it is as
    /// stored then: edited elsewhere since, or deleted, it's left, and a new
    /// copy is made, as on the Mac. Returns the copy, or nil when it couldn't
    /// be saved.
    ///
    /// `publishing` false leaves the collection unpublished, for a test.
    nonisolated static func keepAsCopy(
        _ edit: WritingSaveLine.Edit, moduleId: String, over earlier: WritingSaveLine.KeptCopy? = nil,
        publishing: Bool = true, store: WritingStore = .shared, since: Int
    ) async -> WritingSaveLine.KeptCopy? {
        let door = store.database.personalWrites
        var devotional = edit.writing
        guard (try? store.database.requireClaimed(.devotional)) != nil,
              (try? devotional.take(edit.markdown, from: edit.opened)) != nil,
              let write = try? await door.entry(since: since) else { return nil }
        return await door.run(as: write) { [devotional] in
            if let earlier, let copy = await keep(
                devotional, moduleId: moduleId, as: earlier.id, over: earlier.second, publishing: publishing,
                store: store, in: write
            ) {
                return copy
            }
            return await keep(
                devotional, moduleId: moduleId, as: UUID().uuidString, over: nil, publishing: publishing,
                store: store, in: write
            )
        }
    }

    /// One write of a kept copy, under `id`: a new writing, or, given the
    /// second it was stored as, over that copy only.
    nonisolated private static func keep(
        _ devotional: Devotional, moduleId: String, as id: String, over second: Int?, publishing: Bool,
        store: WritingStore, in write: PersonalWriteDoor.Entry
    ) async -> WritingSaveLine.KeptCopy? {
        var copy = devotional
        copy.giveCopyIdentity(id)
        copy.meta.title = devotional.meta.title + " (your edits)"
        // Its files go in before its row does.
        let open = OpenFiles.Hold(writing: id)
        defer { open.end() }
        guard let from = try? store.sourceFolder(for: devotional, moduleId: moduleId, in: write),
              let to = try? store.mediaFolder(writingId: id, moduleId: moduleId) else { return nil }
        let files = FileManager.default
        // Over a copy changed or gone since, nothing goes in its folder, which
        // sync publishes whatever its writing names. Checked again as it's
        // written; this keeps the window for a pass in between to a moment.
        if let second, (try? await store.storedSecond(id: id)) != second {
            return nil
        }
        let made = !files.fileExists(atPath: to.path)
        var added: [URL] = []
        /// What this write put there, taken away again when it doesn't go
        /// in: sync publishes a writing's folder whatever its writing names.
        func takeBack() {
            if made { try? files.removeItem(at: to) } else { for file in added { try? files.removeItem(at: file) } }
        }
        do {
            // Its pictures and recordings go with it, or it isn't kept: a copy
            // whose media resolve to nothing isn't the edits. Over a copy,
            // the ones added since; those already there are the same files,
            // since a picture's name holds its bytes.
            if files.fileExists(atPath: from.path) {
                try files.createDirectory(at: to, withIntermediateDirectories: true)
                for name in try files.contentsOfDirectory(atPath: from.path)
                where !files.fileExists(atPath: to.appendingPathComponent(name).path) {
                    try files.copyItem(at: from.appendingPathComponent(name), to: to.appendingPathComponent(name))
                    added.append(to.appendingPathComponent(name))
                }
            }
            let stored: Int?
            if let second {
                stored = try await store.saveKeptCopy(
                    copy, moduleId: moduleId, over: second, publishing: publishing, since: write.count
                )
            } else {
                stored = try await store.saveNew(
                    copy, moduleId: moduleId, publishing: publishing, since: write.count
                )
            }
            guard let stored else {
                takeBack()
                return nil
            }
            let pin = copy.writingPin(moduleID: moduleId).id
            await MainActor.run { NotificationCenter.default.post(name: .writingPageSaved, object: pin) }
            return WritingSaveLine.KeptCopy(id: id, second: stored, title: copy.meta.title)
        } catch {
            print("[DevotionalView] Failed to keep edits as a copy: \(error)")
            takeBack()
            return nil
        }
    }

    // MARK: - Preview Navigation

    /// Handle scripture tap by showing preview sheet with prev/next navigation
    private func handleScriptureTap(sv: Int, ev: Int?, translationId: String? = nil) {
        // Find matching item in allDevotionalItems for prev/next navigation
        if let matchingItem = allDevotionalItems.first(where: {
            if case .verse(let itemSv, let itemEv, _, _) = $0.type {
                return itemSv == sv && itemEv == ev
            }
            return false
        }) {
            // If translationId was passed directly, update the item with it
            let itemToUse: PreviewItem
            if let directTranslation = translationId, matchingItem.translationId == nil {
                // Create new item with the translation from the tap
                itemToUse = PreviewItem.verse(index: matchingItem.index, verseId: sv, endVerseId: ev, displayText: matchingItem.displayText, translationId: directTranslation)
            } else {
                itemToUse = matchingItem
            }
            // Use all verse items for prev/next navigation
            let verseItems = allDevotionalItems.filter {
                if case .verse = $0.type { return true }
                return false
            }
            previewState = PreviewSheetState(currentItem: itemToUse, allItems: verseItems.isEmpty ? [itemToUse] : verseItems)
        } else {
            // Fallback: create single item with translation if provided
            let displayText = formatVerseRangeReference(sv, endVerseId: ev)
            let item = PreviewItem.verse(index: 0, verseId: sv, endVerseId: ev, displayText: displayText, translationId: translationId)
            previewState = PreviewSheetState(currentItem: item, allItems: [item])
        }
    }

    /// Handle strongs tap by showing preview sheet with prev/next navigation
    private func handleStrongsTap(key: String) {
        // Find matching item in allDevotionalItems for prev/next navigation
        if let matchingItem = allDevotionalItems.first(where: {
            if case .strongs(let itemKey, _) = $0.type {
                return itemKey == key
            }
            return false
        }) {
            // Use all strongs items for prev/next navigation
            let strongsItems = allDevotionalItems.filter {
                if case .strongs = $0.type { return true }
                return false
            }
            previewState = PreviewSheetState(currentItem: matchingItem, allItems: strongsItems.isEmpty ? [matchingItem] : strongsItems)
        } else {
            // Fallback: create single item
            let item = PreviewItem.strongs(index: 0, key: key, displayText: key)
            previewState = PreviewSheetState(currentItem: item, allItems: [item])
        }
    }

    /// Handle link tap by parsing lampbible:// URLs and showing preview sheet
    private func handleLinkTap(url: URL) {
        // A commentary's place: its note in the link sheet, read off main.
        if case .commentaryPlace(let link) = ModuleTextLink(url) {
            openCommentaryPlace(link)
            return
        }
        // Parse the URL to determine type
        guard let lampbibleUrl = LampbibleURL.parse(url) else {
            // Unknown format - try to open as external URL
            UIApplication.shared.open(url)
            return
        }

        switch lampbibleUrl {
        case .verse(let verseId, let endVerseId, let translationId):
            handleScriptureTap(sv: verseId, ev: endVerseId, translationId: translationId)
        case .reading(let verseId, let endVerseId, _):
            handleScriptureTap(sv: verseId, ev: endVerseId, translationId: nil)
        case .strongs(let key):
            handleStrongsTap(key: key)
        case .writing(let id):
            openLinkedWriting(id: id)
        case .external(let externalUrl):
            UIApplication.shared.open(externalUrl)
        }
    }

    /// Opens a verse where the writing is shown, whichever window was used
    /// last. The sheet the writing is in closes as the reader opens, and
    /// stays while that has to wait. In the reader's own translation where
    /// the one named isn't here.
    @discardableResult
    static func openReader(
        at verse: Int, translationID: String?, in navigator: AppNavigator?
    ) -> Task<Void, Never> {
        Task {
            let held = await Task.detached { translationID.flatMap { DeepLinkManager.linkedTranslation($0, in: .shared) } }.value
            navigator?.open(ContentView.reader(verseID: verse, translationID: held, planMode: false))
        }
    }

    /// A commentary place a writing links to: its note, or a section of front
    /// matter, in the link sheet; a section not there said to be missing;
    /// its passage, where the commentary has no unit there or isn't
    /// installed, in the writing's preview, in Lamp's numbering.
    private func openCommentaryPlace(_ link: LampApplicationLink) {
        commentaryLinks.open(link, fontSize: Double(LampToolText.current.size)) { opening in
            if let page = opening.page {
                commentaryLinkPage = page
            } else if let alert = opening.alert {
                commentaryPlaceAlert = alert
            } else if case .passage(let reference, let endReference) = opening {
                handleScriptureTap(sv: reference, ev: endReference, translationId: nil)
            }
        }
    }

    /// Opens the writing a link names, read off the main thread; a link to
    /// one no longer here does nothing. The navigator goes back to one
    /// that's open already, and holds the sheet of one that isn't.
    private func openLinkedWriting(id: String) {
        navigator?.openWriting { [saveLine, openedAs] in
            await LinkedWriting.load(id: id, from: { saveLine.current(openedAs) })
        }
    }

    /// A link came back to this writing: what it shows over itself closes.
    /// A form being filled in stays, with what's in it. Its assistant is asked
    /// for by a request of its own, once nothing is over the writing.
    private func comeBack(_ request: AppNavigator.Return?) {
        guard let request, request.writing == saveLine.current(openedAs) else { return }
        if request.asksAssistant {
            if aiFeatures.isEnabled { askAssistant(for: request.chosen) }
            return
        }
        commentaryLinkPage = nil
        previewState = nil
        showingFiles = false
        showingMetadataEditor = false
        fullScreenImageItem = nil
        openDeck = nil
        askingAssistant = nil
        assistantRequest = nil
    }

    /// Handle image tap to show full screen viewer
    private func handleImageTap(mediaRef: DevotionalMediaReference, imageURL: URL?) {
        guard let url = imageURL,
              let image = UIImage(contentsOfFile: url.path) else {
            return
        }

        // Find the caption from the block that references this media
        var caption: DevotionalAnnotatedText? = nil
        for block in devotional.contentBlocks {
            if block.type == .image, block.mediaId == mediaRef.id {
                caption = block.caption
                break
            }
        }

        fullScreenImageItem = FullScreenImageItem(image: image, caption: caption)
    }

    /// Handle image tap from TipTap editor (by mediaId)
    private func handleImageTapByMediaId(_ mediaId: String) {
        guard let mediaRef = devotional.media?.first(where: { $0.id == mediaId }) else { return }
        let url = try? store.mediaURL(
            for: mediaRef, writingId: devotional.meta.id, moduleId: moduleId
        )
        handleImageTap(mediaRef: mediaRef, imageURL: url)
    }

    /// Handle audio block tap from TipTap editor
    private func handleAudioBlockTap(_ mediaId: String) {
        guard let mediaRef = devotional.media?.first(where: { $0.id == mediaId }) else { return }
        if let url = try? store.mediaURL(
            for: mediaRef, writingId: devotional.meta.id, moduleId: moduleId
        ) {
            editorAudioPlayer.load(url: url)
            editorAudioPlayer.togglePlayback()
        }
    }

    /// Build a media map for the TipTap editor { mediaId: fileURL }
    private func buildMediaMap() -> [String: EditorPicture] {
        guard let refs = devotional.media else { return [:] }
        var map: [String: EditorPicture] = [:]
        for ref in refs {
            if let url = try? store.mediaURL(
                for: ref, writingId: devotional.meta.id, moduleId: moduleId
            ) {
                map[ref.id] = EditorPicture(url, mimeType: ref.mimeType)
            }
        }
        return map
    }

    /// Format verse range for display text
    private func formatVerseRangeReference(_ sv: Int, endVerseId: Int?) -> String {
        let bookId = sv / 1000000
        let chapter = (sv % 1000000) / 1000
        let verse = sv % 1000

        let bookName = (try? BundledModuleDatabase.shared.getBook(id: bookId))?.name ?? "?"

        // Across chapters or books too: John 2:23–3:21, not John 2:23-21.
        if let ev = endVerseId, ev != sv {
            let endBook = ev / 1_000_000
            var names = [bookId: bookName]
            if endBook != bookId, let name = (try? BundledModuleDatabase.shared.getBook(id: endBook))?.name {
                names[endBook] = name
            }
            return LampBibleReferenceFormatter.describeRange(from: sv, to: ev, bookNames: names)
        }
        return "\(bookName) \(chapter):\(verse)"
    }

    /// Format scripture URL in human-readable format: lampbible://gen1:1 or lampbible://gen1:1-5
    private func formatScriptureURL(verseId: Int, endVerseId: Int?) -> String {
        let bookId = verseId / 1000000
        let chapter = (verseId % 1000000) / 1000
        let verse = verseId % 1000

        // Get OSIS ID for the book (e.g., "Gen", "Exo")
        let osisId = (try? BundledModuleDatabase.shared.getBook(id: bookId))?.osisId.lowercased() ?? "gen"

        if let ev = endVerseId {
            let endVerse = ev % 1000
            if endVerse != verse {
                return "lampbible://\(osisId)\(chapter):\(verse)-\(endVerse)"
            }
        }
        return "lampbible://\(osisId)\(chapter):\(verse)"
    }

    /// Parse all tappable items from devotional content for prev/next navigation
    private func parseDevotionalItems(from devotional: Devotional) -> [PreviewItem] {
        var items: [PreviewItem] = []
        var index = 0

        // Parse summary if present
        if let summary = devotional.summary {
            switch summary {
            case .plain:
                break // No annotations in plain text
            case .annotated(let annotated):
                parseDevotionalAnnotatedText(annotated, into: &items, index: &index)
            }
        }

        // Parse content blocks
        for block in devotional.content.allBlocks {
            if let content = block.content {
                parseDevotionalAnnotatedText(content, into: &items, index: &index)
            }
            // Parse list items
            if let listItems = block.items {
                parseDevotionalListItems(listItems, into: &items, index: &index)
            }
        }

        // Parse footnotes if present
        if let footnotes = devotional.footnotes {
            for footnote in footnotes {
                switch footnote.content {
                case .plain:
                    break
                case .annotated(let annotated):
                    parseDevotionalAnnotatedText(annotated, into: &items, index: &index)
                }
            }
        }

        return items
    }

    /// Parse annotations from a DevotionalAnnotatedText and add to items array
    private func parseDevotionalAnnotatedText(_ annotatedText: DevotionalAnnotatedText, into items: inout [PreviewItem], index: inout Int) {
        let text = annotatedText.text

        // If we have annotations, use them
        if let annotations = annotatedText.annotations, !annotations.isEmpty {
            let scalars = text.unicodeScalars

            for annotation in annotations {
                // Get display text from annotation range
                guard annotation.start >= 0, annotation.end > annotation.start,
                      annotation.start < scalars.count, annotation.end <= scalars.count else { continue }

                let startIdx = scalars.index(scalars.startIndex, offsetBy: annotation.start)
                let endIdx = scalars.index(scalars.startIndex, offsetBy: annotation.end)
                let startStringIdx = startIdx.samePosition(in: text) ?? text.startIndex
                let endStringIdx = endIdx.samePosition(in: text) ?? text.endIndex
                let displayText = String(text[startStringIdx..<endStringIdx])

                switch annotation.type {
                case .scripture:
                    if let sv = annotation.data?.sv {
                        let ev = annotation.data?.ev
                        // Check annotation data first, then text after annotation, then display text itself
                        let translationId = annotation.data?.translationId
                            ?? extractTranslationAfterAnnotation(text: text, annotationEnd: annotation.end)
                            ?? extractTranslationFromText(displayText)
                        items.append(PreviewItem.verse(index: index, verseId: sv, endVerseId: ev, displayText: displayText, translationId: translationId))
                        index += 1
                    }
                case .strongs:
                    if let key = annotation.data?.strongs {
                        items.append(PreviewItem.strongs(index: index, key: key, displayText: displayText))
                        index += 1
                    }
                default:
                    break
                }
            }
        } else {
            // No annotations - parse plain text for verse references
            let parser = VerseReferenceParser.shared
            let refs = parser.parse(text)
            for ref in refs {
                let verseId = ref.bookId * 1000000 + ref.chapter * 1000 + ref.startVerse
                let endVerseId = ref.endVerse.map { ref.bookId * 1000000 + ref.chapter * 1000 + $0 }
                // Check for translation after the reference in the original text
                let translationId = extractTranslationAfterReference(text: text, refRange: ref.range)
                items.append(PreviewItem.verse(index: index, verseId: verseId, endVerseId: endVerseId, displayText: ref.displayText, translationId: translationId))
                index += 1
            }
        }
    }

    /// Extract translation ID from display text like "Genesis 1:1 NIV" or "(John 3:16 ESV)"
    private func extractTranslationFromText(_ text: String) -> String? {
        // Get the last word after trimming
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        let components = trimmed.split(separator: " ")
        guard components.count >= 2 else { return nil }

        // Strip punctuation (parentheses, periods, commas, etc.) from the last word
        let lastWord = String(components.last!)
            .trimmingCharacters(in: CharacterSet.alphanumerics.inverted)
            .uppercased()
        return isKnownTranslation(lastWord)
    }

    /// Extract translation ID that appears after an annotation end position
    private func extractTranslationAfterAnnotation(text: String, annotationEnd: Int) -> String? {
        let scalars = text.unicodeScalars
        guard annotationEnd < scalars.count else { return nil }

        let endIdx = scalars.index(scalars.startIndex, offsetBy: annotationEnd)
        guard let endStringIdx = endIdx.samePosition(in: text) else { return nil }

        let afterAnnotation = String(text[endStringIdx...])
        let trimmed = afterAnnotation.trimmingCharacters(in: .whitespacesAndNewlines)

        // Get the first word after the annotation by splitting on whitespace/newlines
        let firstWord = trimmed.split(whereSeparator: { $0.isWhitespace || $0.isNewline }).first.map { String($0) }
        guard let word = firstWord else { return nil }

        // Strip punctuation and check
        let cleaned = word.trimmingCharacters(in: CharacterSet.alphanumerics.inverted).uppercased()
        return isKnownTranslation(cleaned)
    }

    /// Extract translation ID that appears after a verse reference in text
    private func extractTranslationAfterReference(text: String, refRange: Range<String.Index>) -> String? {
        // Look for text after the reference
        let afterRef = String(text[refRange.upperBound...])
        let trimmed = afterRef.trimmingCharacters(in: .whitespacesAndNewlines)

        // Get the first word after the reference by splitting on whitespace/newlines
        let firstWord = trimmed.split(whereSeparator: { $0.isWhitespace || $0.isNewline }).first.map { String($0) }
        guard let word = firstWord else { return nil }

        // Remove any trailing punctuation
        let cleaned = word.trimmingCharacters(in: CharacterSet.alphanumerics.inverted).uppercased()
        return isKnownTranslation(cleaned)
    }

    /// Check if a string is a known translation ID, returns the normalized ID if found
    private func isKnownTranslation(_ id: String) -> String? {
        // Common Bible translation abbreviations
        let knownTranslations: Set<String> = [
            "NIV", "ESV", "KJV", "NKJV", "NLT", "NASB", "NASB95", "NASB20",
            "CSB", "HCSB", "RSV", "NRSV", "ASV", "AMP", "MSG", "NET", "NCV",
            "CEV", "GNT", "GNB", "TEV", "TLB", "PHILLIPS", "WEB", "YLT",
            "DARBY", "DRB", "ERV", "EXB", "GW", "ICB", "ISV", "JUB", "LEB",
            "MEV", "MOUNCE", "NABRE", "NIRV", "NIVUK", "OJB", "RGT", "TPT",
            "VOICE", "WE", "WYC", "BSB", "LSB", "NRSVUE"
        ]

        // Check exact match first
        if knownTranslations.contains(id) {
            return id
        }

        // Check if it's a plural form (e.g., "KJVs", "BSBs")
        if id.hasSuffix("S"), id.count > 1 {
            let singular = String(id.dropLast())
            if knownTranslations.contains(singular) {
                return singular
            }
        }

        return nil
    }

    /// Parse list items recursively for annotations
    private func parseDevotionalListItems(_ listItems: [DevotionalListItem], into items: inout [PreviewItem], index: inout Int) {
        for item in listItems {
            parseDevotionalAnnotatedText(item.content, into: &items, index: &index)
            if let children = item.children {
                parseDevotionalListItems(children, into: &items, index: &index)
            }
        }
    }

    // MARK: - Sync Status

    /// The module's file can be on the server without this writing's words:
    /// kept back by the last pass, or saved since it, before this launch or
    /// after. `source` names the server.
    static func syncStatus(
        of id: String, in moduleId: String, stored: ModuleSyncStatus, source: String?,
        store: WritingStore = .shared, defaults: UserDefaults = .standard
    ) async -> ModuleSyncStatus {
        guard stored == .synced else { return stored }
        if await store.isWaiting(writingId: id, moduleId: moduleId) { return .notSynced }
        guard let source, await LibrarySyncPass.hasUnsentSave(
            ofWriting: id, inModule: moduleId, source: source, database: store.database, defaults: defaults
        ) else { return stored }
        return .notSynced
    }

    @MainActor
    private func checkSyncStatus() async {
        let fileName = "\(moduleId).lamp"
        if let storage = SyncCoordinator.shared.activeStorage {
            syncIsOff = false
            let stored = await storage.getSyncStatus(type: .devotional, fileName: fileName)
            syncStatus = await Self.syncStatus(of: devotional.meta.id, in: moduleId, stored: stored,
                                               source: librarySource(for: storage), store: store)
        } else {
            syncIsOff = true
            syncStatus = .notAvailable
        }
    }

    private func startSyncStatusPolling() -> Task<Void, Never> {
        Task { @MainActor in
            while !Task.isCancelled {
                await checkSyncStatus()
                try? await Task.sleep(for: .seconds(5))
            }
        }
    }

    @ViewBuilder
    private var syncStatusPopoverContent: some View {
        let note = syncNote
        HStack {
            if let systemImage = note.systemImage {
                Image(systemName: systemImage)
                    .foregroundStyle(note.tint)
            }
            Text(note.text)
        }
        .padding()
        .presentationCompactAdaptation(.popover)
    }

    private struct SyncNote {
        let text: String
        var systemImage: String?
        var tint: Color = .secondary
    }

    private var syncNote: SyncNote {
        switch syncStatus {
        case .synced:
            let backendName = SyncCoordinator.shared.settings.backend.displayName
            return .init(text: "Synced to \(backendName)", systemImage: "checkmark.icloud.fill", tint: .green)
        case .syncing:
            return .init(text: "Syncing...", systemImage: "arrow.triangle.2.circlepath.icloud")
        case .notSynced:
            return .init(text: "Waiting to sync", systemImage: "exclamationmark.icloud", tint: .orange)
        case .notAvailable:
            if syncIsOff {
                return .init(text: "Sync is off. This writing is saved on this device.", systemImage: "icloud.slash")
            }
            return .init(text: "Sync unavailable", systemImage: "xmark.icloud", tint: .red)
        }
    }
}

// MARK: - Link Editor Sheet

/// A passage picker's book list and chapter and verse counts, each read once
/// and kept for as long as the sheet holding it is up. Pickers ask for these
/// with every render, and a render comes with every keystroke in the sheet.
@MainActor
final class PassageShapeMemo {
    private var cachedBooks: [(id: Int, name: String)]?
    private var chapterCounts: [String: Int] = [:]
    private var verseCounts: [String: Int] = [:]

    var books: [(id: Int, name: String)] {
        if let cachedBooks { return cachedBooks }
        let books = (try? BundledModuleDatabase.shared.getAllBooks())?.map { ($0.id, $0.name) } ?? []
        cachedBooks = books
        return books
    }

    func chapters(translationId: String, book: Int) -> [Int] {
        let key = "\(translationId)|\(book)"
        let count = chapterCounts[key] ?? {
            let count = (try? TranslationDatabase.shared.getChapterCount(translationId: translationId, book: book)) ?? 50
            chapterCounts[key] = count
            return count
        }()
        return Array(1...max(1, count))
    }

    func verses(translationId: String, book: Int, chapter: Int) -> [Int] {
        let key = "\(translationId)|\(book)|\(chapter)"
        let count = verseCounts[key] ?? {
            let count = (try? TranslationDatabase.shared.getVerseCount(translationId: translationId, book: book, chapter: chapter)) ?? 30
            verseCounts[key] = count
            return count
        }()
        return Array(1...max(1, count))
    }
}

struct LinkEditorSheet: View {
    @Environment(\.dismiss) private var dismiss

    let selectedText: String
    let onSave: (LinkType) -> Void
    let onCancel: () -> Void

    enum LinkType {
        case url(String)
        case scripture(verseId: Int, endVerseId: Int?)
        case strongs(key: String)
    }

    enum LinkMode: String, CaseIterable {
        case url = "URL"
        case scripture = "Scripture"
        case strongs = "Strong's"
    }

    @State private var linkMode: LinkMode = .scripture
    @State private var urlText: String = ""
    @State private var strongsKey: String = ""

    // Scripture picker state
    @State private var detectedReference: ParsedVerseReference?
    @State private var selectedBook: Int = 1
    @State private var selectedChapter: Int = 1
    @State private var selectedStartVerse: Int = 1
    @State private var selectedEndVerse: Int? = nil
    @State private var useEndVerse: Bool = false
    /// The pickers' books and counts, each read once while the sheet is up
    /// rather than with every render (a keystroke in the URL field is one).
    @State private var shape = PassageShapeMemo()

    private var books: [(id: Int, name: String)] { shape.books }

    private var chapters: [Int] { Self.chapterNumbers(book: selectedBook) }

    private var verses: [Int] { Self.verseNumbers(book: selectedBook, chapter: selectedChapter) }

    /// A picked passage is saved naming no translation, so in the English
    /// scheme, as Lamp names passages and as a preview reads it: the
    /// pickers offer that scheme's chapters and verses, not those of the
    /// default translation, whose Psalm 50 may be the English Psalm 51.
    static func chapterNumbers(book: Int) -> [Int] {
        let last = LampVersification.standard(.english).verseCounts[book]?.keys.max() ?? 1
        return Array(1...max(1, last))
    }

    static func verseNumbers(book: Int, chapter: Int) -> [Int] {
        let last = LampVersification.standard(.english)
            .lastVerse(ofChapterOf: book * 1_000_000 + chapter * 1_000) ?? 1
        return Array(1...max(1, last))
    }

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    Text("Selected text: \"\(selectedText)\"")
                        .font(.subheadline)
                        .foregroundColor(.secondary)
                }

                Section("Link Type") {
                    Picker("Type", selection: $linkMode) {
                        ForEach(LinkMode.allCases, id: \.self) { mode in
                            Text(mode.rawValue).tag(mode)
                        }
                    }
                    .pickerStyle(.segmented)
                }

                switch linkMode {
                case .url:
                    Section("URL") {
                        TextField("https://example.com", text: $urlText)
                            .keyboardType(.URL)
                            .autocapitalization(.none)
                            .autocorrectionDisabled()
                    }

                case .scripture:
                    if let detected = detectedReference {
                        Section("Detected Reference") {
                            HStack {
                                Text(detected.displayText)
                                Spacer()
                                Button("Use This") {
                                    saveDetectedReference(detected)
                                }
                                .buttonStyle(.borderedProminent)
                            }
                        }
                    }

                    Section("Or Select Manually") {
                        Picker("Book", selection: $selectedBook) {
                            ForEach(books, id: \.id) { book in
                                Text(book.name).tag(book.id)
                            }
                        }

                        Picker("Chapter", selection: $selectedChapter) {
                            ForEach(chapters, id: \.self) { chapter in
                                Text("\(chapter)").tag(chapter)
                            }
                        }

                        Picker("Start Verse", selection: $selectedStartVerse) {
                            ForEach(verses, id: \.self) { verse in
                                Text("\(verse)").tag(verse)
                            }
                        }

                        Toggle("Include End Verse", isOn: $useEndVerse)

                        if useEndVerse {
                            Picker("End Verse", selection: Binding(
                                get: { selectedEndVerse ?? selectedStartVerse },
                                set: { selectedEndVerse = $0 }
                            )) {
                                ForEach(verses.filter { $0 >= selectedStartVerse }, id: \.self) { verse in
                                    Text("\(verse)").tag(verse)
                                }
                            }
                        }
                    }

                case .strongs:
                    Section("Strong's Number") {
                        TextField("G1234 or H5678", text: $strongsKey)
                            .autocapitalization(.allCharacters)
                            .autocorrectionDisabled()
                    }
                }
            }
            .navigationTitle("Add Link")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel") {
                        onCancel()
                    }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Add") {
                        saveLink()
                    }
                    .disabled(!isValid)
                }
            }
            .onFirstAppear {
                detectReference()
            }
            .onChange(of: selectedBook) { _, _ in
                // Reset chapter and verse when book changes
                selectedChapter = 1
                selectedStartVerse = 1
                selectedEndVerse = nil
            }
            .onChange(of: selectedChapter) { _, _ in
                // Reset verse when chapter changes
                selectedStartVerse = 1
                selectedEndVerse = nil
            }
        }
        .presentationDetents([.medium, .large])
    }

    private var isValid: Bool {
        switch linkMode {
        case .url:
            return !urlText.isEmpty && URL(string: urlText) != nil
        case .scripture:
            return true // Manual picker always has valid selection
        case .strongs:
            return !strongsKey.isEmpty && (strongsKey.hasPrefix("G") || strongsKey.hasPrefix("H"))
        }
    }

    private func detectReference() {
        let parser = VerseReferenceParser.shared
        let refs = parser.parse(selectedText)
        if let first = refs.first {
            detectedReference = first
            // Also set the picker to match
            selectedBook = first.bookId
            selectedChapter = first.chapter
            selectedStartVerse = first.startVerse
            if let end = first.endVerse {
                useEndVerse = true
                selectedEndVerse = end
            }
        }
    }

    private func saveDetectedReference(_ ref: ParsedVerseReference) {
        let verseId = ref.bookId * 1000000 + ref.chapter * 1000 + ref.startVerse
        let endVerseId = ref.endVerse.map { ref.bookId * 1000000 + ref.chapter * 1000 + $0 }
        onSave(.scripture(verseId: verseId, endVerseId: endVerseId))
    }

    private func saveLink() {
        switch linkMode {
        case .url:
            var url = urlText
            if !url.contains("://") {
                url = "https://" + url
            }
            onSave(.url(url))

        case .scripture:
            let verseId = selectedBook * 1000000 + selectedChapter * 1000 + selectedStartVerse
            let endVerseId: Int?
            if useEndVerse, let ev = selectedEndVerse, ev > selectedStartVerse {
                endVerseId = selectedBook * 1000000 + selectedChapter * 1000 + ev
            } else {
                endVerseId = nil
            }
            onSave(.scripture(verseId: verseId, endVerseId: endVerseId))

        case .strongs:
            onSave(.strongs(key: strongsKey.uppercased()))
        }
    }
}

// MARK: - Footnote Editor Sheet

struct FootnoteEditorSheet: View {
    @Environment(\.dismiss) private var dismiss

    let onSave: (String) -> Void
    let onCancel: () -> Void

    @State private var footnoteContent: String = ""
    @FocusState private var isTextFieldFocused: Bool

    var body: some View {
        NavigationStack {
            Form {
                Section("Footnote Content") {
                    TextEditor(text: $footnoteContent)
                        .frame(minHeight: 100)
                        .focused($isTextFieldFocused)
                }

                Section {
                    Text("A footnote marker goes in at the cursor, and its note is added after the last of the document's notes. Notes are numbered in the order their markers first appear.")
                        .font(.footnote)
                        .foregroundColor(.secondary)
                }
            }
            .navigationTitle("Add Footnote")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel") {
                        onCancel()
                    }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Add") {
                        onSave(footnoteContent)
                    }
                    .disabled(footnoteContent.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                }
            }
            .onAppear {
                isTextFieldFocused = true
            }
        }
        .presentationDetents([.medium])
    }
}

// MARK: - Scripture Quote Sheet

struct ScriptureQuoteSheet: View {
    @Environment(\.dismiss) private var dismiss

    let onInsert: (String, String) -> Void  // (citation, quotation)
    let onCancel: () -> Void

    // Translation picker
    @State private var selectedTranslationId: String = ""
    @State private var availableTranslations: [TranslationModule] = []
    @State private var hasLoaded = false

    // Start verse picker state
    @State private var startBook: Int = 1
    @State private var startChapter: Int = 1
    @State private var startVerse: Int = 1

    // End verse picker state
    @State private var endBook: Int = 1
    @State private var endChapter: Int = 1
    @State private var endVerse: Int = 1

    // Options
    @State private var includeVerseNumbers: Bool = false

    // Preview
    @State private var previewText: String = ""
    @State private var isLoadingPreview: Bool = false
    /// Counts the preview read each picker change; a later one drops an
    /// earlier read that finishes after it.
    @State private var previewGeneration: Int = 0
    /// The pickers' books and counts, each read once while the sheet is up
    /// rather than with every render.
    @State private var shape = PassageShapeMemo()

    private var books: [(id: Int, name: String)] { shape.books }

    private func chapters(for book: Int) -> [Int] {
        shape.chapters(translationId: selectedTranslationId, book: book)
    }

    private func verses(for book: Int, chapter: Int) -> [Int] {
        shape.verses(translationId: selectedTranslationId, book: book, chapter: chapter)
    }

    private func bookName(for bookId: Int) -> String {
        books.first { $0.id == bookId }?.name ?? "Genesis"
    }

    private var selectedTranslationAbbreviation: String {
        availableTranslations.first { $0.id == selectedTranslationId }?.abbreviation ?? selectedTranslationId.uppercased()
    }

    private var startRef: Int {
        startBook * 1000000 + startChapter * 1000 + startVerse
    }

    private var endRef: Int {
        endBook * 1000000 + endChapter * 1000 + endVerse
    }

    private var isValidRange: Bool {
        endRef >= startRef
    }

    /// Convert **n** markdown bold to styled AttributedString for preview
    private var styledPreviewText: AttributedString {
        var result = AttributedString()
        var currentText = previewText

        // Find all **text** patterns and convert to bold
        while let startRange = currentText.range(of: "**") {
            // Add text before **
            let beforeText = String(currentText[currentText.startIndex..<startRange.lowerBound])
            result.append(AttributedString(beforeText))

            // Find closing **
            let afterStart = currentText.index(startRange.upperBound, offsetBy: 0)
            let remaining = String(currentText[afterStart...])
            if let endRange = remaining.range(of: "**") {
                // Extract bold text
                let boldText = String(remaining[remaining.startIndex..<endRange.lowerBound])
                var boldAttr = AttributedString(boldText)
                boldAttr.font = .body.bold()
                result.append(boldAttr)

                // Continue after closing **
                let afterEnd = remaining.index(endRange.upperBound, offsetBy: 0)
                currentText = String(remaining[afterEnd...])
            } else {
                // No closing **, just add the rest as-is
                result.append(AttributedString(String(currentText[startRange.lowerBound...])))
                currentText = ""
            }
        }

        // Add any remaining text
        if !currentText.isEmpty {
            result.append(AttributedString(currentText))
        }

        return result
    }

    private var citation: String {
        let startBookName = bookName(for: startBook)
        let endBookName = bookName(for: endBook)
        let abbrev = selectedTranslationAbbreviation

        if startBook == endBook {
            // Same book
            if startChapter == endChapter {
                // Same chapter
                if startVerse == endVerse {
                    // Single verse
                    return "\(startBookName) \(startChapter):\(startVerse) \(abbrev)"
                } else {
                    // Verse range in same chapter
                    return "\(startBookName) \(startChapter):\(startVerse)-\(endVerse) \(abbrev)"
                }
            } else {
                // Different chapters in same book
                return "\(startBookName) \(startChapter):\(startVerse)-\(endChapter):\(endVerse) \(abbrev)"
            }
        } else {
            // Different books
            return "\(startBookName) \(startChapter):\(startVerse) - \(endBookName) \(endChapter):\(endVerse) \(abbrev)"
        }
    }

    var body: some View {
        NavigationStack {
            Form {
                Section("Translation") {
                    Picker("Translation", selection: $selectedTranslationId) {
                        TranslationLanguageSections(translations: availableTranslations) { items in
                            ForEach(items, id: \.id) { translation in
                                Text("\(translation.abbreviation) - \(translation.name)").tag(translation.id)
                            }
                        }
                    }
                }

                Section("Start Verse") {
                    Picker("Book", selection: $startBook) {
                        ForEach(books, id: \.id) { book in
                            Text(book.name).tag(book.id)
                        }
                    }

                    Picker("Chapter", selection: $startChapter) {
                        ForEach(chapters(for: startBook), id: \.self) { chapter in
                            Text("\(chapter)").tag(chapter)
                        }
                    }

                    Picker("Verse", selection: $startVerse) {
                        ForEach(verses(for: startBook, chapter: startChapter), id: \.self) { verse in
                            Text("\(verse)").tag(verse)
                        }
                    }
                }

                Section("End Verse") {
                    Picker("Book", selection: $endBook) {
                        ForEach(books, id: \.id) { book in
                            Text(book.name).tag(book.id)
                        }
                    }

                    Picker("Chapter", selection: $endChapter) {
                        ForEach(chapters(for: endBook), id: \.self) { chapter in
                            Text("\(chapter)").tag(chapter)
                        }
                    }

                    Picker("Verse", selection: $endVerse) {
                        ForEach(verses(for: endBook, chapter: endChapter), id: \.self) { verse in
                            Text("\(verse)").tag(verse)
                        }
                    }

                    if !isValidRange {
                        Text("End verse must be after start verse")
                            .font(.caption)
                            .foregroundColor(.red)
                    }
                }

                Section("Options") {
                    Toggle("Include verse numbers", isOn: $includeVerseNumbers)
                }

                Section("Preview") {
                    VStack(alignment: .leading, spacing: 8) {
                        Text(citation)
                            .font(.subheadline)
                            .fontWeight(.semibold)
                            .foregroundColor(.secondary)

                        if isLoadingPreview {
                            ProgressView()
                                .frame(maxWidth: .infinity, alignment: .center)
                                .padding()
                        } else if !isValidRange {
                            Text("Invalid verse range")
                                .foregroundColor(.secondary)
                                .italic()
                        } else if previewText.isEmpty {
                            Text("Select a passage to preview")
                                .foregroundColor(.secondary)
                                .italic()
                        } else {
                            // Render with bold verse numbers styled, not raw **
                            Text(styledPreviewText)
                                .font(.body)
                        }
                    }
                    .padding(.vertical, 4)
                }
            }
            .navigationTitle("Insert Scripture Quote")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel") {
                        onCancel()
                    }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Insert") {
                        onInsert(citation, previewText)
                    }
                    // While a new passage loads, the text shown is the last
                    // one's, which the citation no longer names.
                    .disabled(previewText.isEmpty || !isValidRange || isLoadingPreview)
                }
            }
            // Again only where it was hidden before they were read.
            .task {
                if !hasLoaded { await loadTranslations() }
            }
            .onChange(of: selectedTranslationId) { _, _ in
                loadPreview()
            }
            .onChange(of: startBook) { _, newValue in
                startChapter = 1
                startVerse = 1
                // If end is before start, update end to match start
                if endBook < newValue {
                    endBook = newValue
                    endChapter = 1
                    endVerse = 1
                }
                loadPreview()
            }
            .onChange(of: startChapter) { _, newValue in
                startVerse = 1
                // If same book and end chapter is before start, update
                if startBook == endBook && endChapter < newValue {
                    endChapter = newValue
                    endVerse = 1
                }
                loadPreview()
            }
            .onChange(of: startVerse) { _, newValue in
                // If same book/chapter and end verse is before start, update
                if startBook == endBook && startChapter == endChapter && endVerse < newValue {
                    endVerse = newValue
                }
                loadPreview()
            }
            .onChange(of: endBook) { _, _ in
                endChapter = min(endChapter, chapters(for: endBook).last ?? 1)
                endVerse = min(endVerse, verses(for: endBook, chapter: endChapter).last ?? 1)
                loadPreview()
            }
            .onChange(of: endChapter) { _, _ in
                endVerse = min(endVerse, verses(for: endBook, chapter: endChapter).last ?? 1)
                loadPreview()
            }
            .onChange(of: endVerse) { _, _ in
                loadPreview()
            }
            .onChange(of: includeVerseNumbers) { _, _ in
                loadPreview()
            }
        }
        .presentationDetents([.large])
    }

    /// Every translation in both databases, so read off the main actor.
    private func loadTranslations() async {
        let (translations, preferred) = await Task.detached(priority: .userInitiated) {
            ((try? TranslationDatabase.shared.getAllTranslations()) ?? [], UserDatabase.shared.getSettings().readerTranslation)
        }.value
        guard !Task.isCancelled else { return }
        hasLoaded = true
        availableTranslations = translations

        if translations.contains(where: { $0.id == preferred }) {
            selectedTranslationId = preferred
        } else if let first = availableTranslations.first {
            selectedTranslationId = first.id
        }

        loadPreview()
    }

    /// Reads the passage off the main actor: a range can run to whole
    /// chapters, and one picker change sets off several reads as the pickers
    /// below it reset. Only the latest read's text is shown.
    private func loadPreview() {
        previewGeneration &+= 1
        let generation = previewGeneration
        guard !selectedTranslationId.isEmpty, isValidRange else {
            previewText = ""
            isLoadingPreview = false
            return
        }

        isLoadingPreview = true
        let translationId = selectedTranslationId
        let startRef = self.startRef
        let endRef = self.endRef
        let includeVerseNumbers = self.includeVerseNumbers

        Task {
            let text = await Task.detached(priority: .userInitiated) { () -> String in
                do {
                    let verses = try TranslationDatabase.shared.getVerseRange(
                        translationId: translationId,
                        startRef: startRef,
                        endRef: endRef
                    )
                    if includeVerseNumbers {
                        // Include verse numbers as bold: **1** text **2** text
                        return verses.map { "**\($0.verse)** \($0.text)" }.joined(separator: " ")
                    } else {
                        // Join verse text without verse numbers
                        return verses.map { $0.text }.joined(separator: " ")
                    }
                } catch {
                    return "Error loading verses"
                }
            }.value
            guard generation == previewGeneration else { return }
            previewText = text
            isLoadingPreview = false
        }
    }
}

// MARK: - Metadata Editor Sheet

struct MetadataEditorSheet: View {
    @Environment(\.dismiss) private var dismiss
    @Binding var devotional: Devotional
    let onSave: () -> Void

    @State private var details = WritingDetails()
    /// The details as the sheet opened.
    @State private var shown = WritingDetails()

    var body: some View {
        NavigationStack {
            Form {
                Section("Details") {
                    TextField("Title", text: $details.title)
                    TextField("Subtitle", text: $details.subtitle)
                    TextField("Author", text: $details.author)
                    if let date = details.date {
                        DatePicker(
                            "Date", selection: Binding(get: { date }, set: { details.date = $0 }), displayedComponents: .date
                        )
                    } else {
                        // An undated writing isn't shown a date it doesn't have.
                        Button("Add Date", systemImage: "calendar.badge.plus") { details.date = Date() }
                    }
                    DevotionalCategoryField(category: $details.category)
                }

                Section("Tags") {
                    TextField("Tags (comma-separated)", text: $details.tags)
                        .textInputAutocapitalization(.never)
                }
            }
            .navigationTitle("Edit Metadata")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel") {
                        dismiss()
                    }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Save") {
                        saveChanges()
                    }
                }
            }
            .onFirstAppear {
                details = WritingDetails(devotional.meta)
                shown = details
            }
        }
        .staysForLinks(whileUnsaved: details != shown)
    }

    private func saveChanges() {
        if details != shown {
            details.write(to: &devotional.meta, over: shown)
            devotional.meta.lastModified = Int(Date().timeIntervalSince1970)
            onSave()
        }
        dismiss()
    }
}

/// A writing's details as its sheet has them. Only what was changed there is
/// written: a newer version can be taken in under the sheet while it's up.
struct WritingDetails: Equatable {
    var title = ""
    var subtitle = ""
    var author = ""
    /// Nil for a writing with none.
    var date: Date?
    var category = ""
    var tags = ""

    init() {}

    init(_ meta: DevotionalMeta) {
        title = meta.title
        subtitle = meta.subtitle ?? ""
        author = meta.author ?? ""
        category = meta.categoryName ?? ""
        tags = meta.tags?.joined(separator: ", ") ?? ""
        date = meta.date.flatMap { Self.day.date(from: $0) }
    }

    func write(to meta: inout DevotionalMeta, over shown: Self) {
        if title != shown.title { meta.title = title }
        if subtitle != shown.subtitle { meta.subtitle = subtitle.isEmpty ? nil : subtitle }
        if author != shown.author { meta.author = author.isEmpty ? nil : author }
        if let date, date != shown.date { meta.date = Self.day.string(from: date) }
        if category != shown.category { meta.setCategory(fromField: category) }
        if tags != shown.tags {
            meta.tags = tags.isEmpty ? nil : tags
                .components(separatedBy: ",")
                .map { $0.trimmingCharacters(in: .whitespaces) }
                .filter { !$0.isEmpty }
        }
    }

    private static var day: ISO8601DateFormatter {
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withFullDate]
        formatter.timeZone = TimeZone.current  // Use local timezone to avoid date shifting
        return formatter
    }
}

private extension View {
    /// Over a sheet the page took nothing from, which stays up as it was.
    func notAddedAlert(_ isPresented: Binding<Bool>) -> some View {
        alert("Not Added", isPresented: isPresented) {
            Button("OK", role: .cancel) {}
        } message: {
            Text("The writing couldn’t take this just now. It’s still here, so try again in a moment.")
        }
    }
}

// MARK: - Flow Layout for Tags

struct DevotionalFlowLayout: Layout {
    var spacing: CGFloat = 8

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        let result = arrangeSubviews(proposal: proposal, subviews: subviews)
        return result.size
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        let result = arrangeSubviews(proposal: proposal, subviews: subviews)
        for (index, frame) in result.frames.enumerated() {
            subviews[index].place(at: CGPoint(x: bounds.minX + frame.origin.x,
                                               y: bounds.minY + frame.origin.y),
                                   proposal: ProposedViewSize(frame.size))
        }
    }

    private func arrangeSubviews(proposal: ProposedViewSize, subviews: Subviews) -> (size: CGSize, frames: [CGRect]) {
        let maxWidth = proposal.width ?? .infinity
        var frames: [CGRect] = []
        var x: CGFloat = 0
        var y: CGFloat = 0
        var rowHeight: CGFloat = 0

        for subview in subviews {
            let size = subview.sizeThatFits(.unspecified)

            if x + size.width > maxWidth && x > 0 {
                x = 0
                y += rowHeight + spacing
                rowHeight = 0
            }

            frames.append(CGRect(origin: CGPoint(x: x, y: y), size: size))
            x += size.width + spacing
            rowHeight = max(rowHeight, size.height)
        }

        return (CGSize(width: maxWidth, height: y + rowHeight), frames)
    }
}

// MARK: - Helper Extensions

extension Devotional {
    var contentBlocks: [DevotionalContentBlock] {
        switch content {
        case .blocks(let blocks):
            return blocks
        case .structured(let structured):
            var blocks: [DevotionalContentBlock] = []
            if let intro = structured.introduction {
                blocks.append(contentsOf: intro)
            }
            // Flatten sections into blocks with headings
            if let sections = structured.sections {
                for section in sections {
                    blocks.append(contentsOf: flattenSection(section))
                }
            }
            if let conclusion = structured.conclusion {
                blocks.append(contentsOf: conclusion)
            }
            return blocks
        }
    }

    private func flattenSection(_ section: DevotionalSection) -> [DevotionalContentBlock] {
        var blocks: [DevotionalContentBlock] = []

        // Add section title as heading
        blocks.append(DevotionalContentBlock(
            type: .heading,
            content: DevotionalAnnotatedText(text: section.title),
            level: section.level ?? 2
        ))

        // Add section blocks
        if let sectionBlocks = section.blocks {
            blocks.append(contentsOf: sectionBlocks)
        }

        // Recursively add subsections
        if let subsections = section.subsections {
            for subsection in subsections {
                blocks.append(contentsOf: flattenSection(subsection))
            }
        }

        return blocks
    }
}

// MARK: - Preview

#Preview {
    NavigationStack {
        DevotionalView(
            devotional: Devotional(
                meta: DevotionalMeta(
                    id: "preview",
                    title: "Sample Devotional",
                    subtitle: "A reflection on faith",
                    author: "John Doe",
                    date: "2025-01-15",
                    tags: ["faith", "hope", "love"],
                    category: "devotional"
                ),
                content: .blocks([
                    DevotionalContentBlock(type: .paragraph, content: DevotionalAnnotatedText(text: "This is a sample devotional with some content."))
                ])
            ),
            moduleId: WritingCollection.id, openedAfter: 0, since: 0
        )
    }
}

// MARK: - Table Insert Sheet

struct TableInsertSheet: View {
    @Binding var rows: Int
    @Binding var cols: Int
    @Binding var headerRow: Bool
    let onInsert: () -> Void
    let onCancel: () -> Void

    var body: some View {
        NavigationView {
            Form {
                Stepper("Rows: \(rows)", value: $rows, in: 2...10)
                Stepper("Columns: \(cols)", value: $cols, in: 2...6)
                Toggle("Header Row", isOn: $headerRow)
            }
            .navigationTitle("Insert Table")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel", action: onCancel)
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Insert", action: onInsert)
                }
            }
        }
    }
}

private extension View {
    /// Liquid Glass where the OS has it; before iOS 26 a quiet filled capsule.
    @ViewBuilder
    func formattingBarSurface() -> some View {
        if #available(iOS 26.0, *) {
            glassEffect(.regular, in: Capsule())
        } else {
            background(Color(.secondarySystemBackground), in: Capsule())
        }
    }
}

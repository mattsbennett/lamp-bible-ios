import LampCore
import LampModuleKit
import UIKit
import XCTest
import os
@testable import Lamp_Bible

// Most tests have no wipe in them, so what they write began just now. The
// app has none of these: there, whatever writes says when it began
// (`PersonalWriteDoorTests.testNoWriteTakesTheCountAsItWrites`).

/// Waits for what another task is about to do. A wait with no end would hang
/// the whole run instead of failing its test.
func until(
    _ what: String, within patience: Duration = .seconds(20), isolation: isolated (any Actor)? = #isolation, file: StaticString = #filePath, line: UInt = #line,
    _ condition: () throws -> Bool
) async rethrows {
    let limit = ContinuousClock.now + patience
    while try !condition() {
        guard ContinuousClock.now < limit else {
            return XCTFail("Timed out waiting until \(what)", file: file, line: line)
        }
        await Task.yield()
    }
}

extension PersonalWriteDoor {
    /// A write that began just now, for a caller that can't wait.
    func now<T>(_ body: (Entry) throws -> T) throws -> T {
        switch enter(since: count) {
        case .enter(let write):
            defer { write.end() }
            return try body(write)
        case .refused(let why): throw why
        case .wait: throw PersonalWritesBusy(nothingCleared: true)
        }
    }

    func now<T>(isolation: isolated (any Actor)? = #isolation, _ body: (Entry) async throws -> T) async throws -> T {
        let write = try await entry(since: count)
        defer { write.end() }
        return try await body(write)
    }
}

extension WritingStore {
    private var now: Int { database.personalWrites.count }

    func ensureMediaFolder(writingId: String, moduleId: String) throws {
        try database.personalWrites.now { try ensureMediaFolder(writingId: writingId, moduleId: moduleId, in: $0) }
    }

    func saveImage(_ image: UIImage, id: String, writingId: String, moduleId: String) throws -> DevotionalMediaReference {
        try database.personalWrites.now { try saveImage(image, id: id, writingId: writingId, moduleId: moduleId, in: $0) }
    }

    func saveAudio(from url: URL, id: String, writingId: String, moduleId: String) throws -> DevotionalMediaStorage.SavedAudio {
        try database.personalWrites.now { try saveAudio(from: url, id: id, writingId: writingId, moduleId: moduleId, in: $0) }
    }

    func sourceFolder(for draft: Devotional, moduleId: String) throws -> URL {
        try database.personalWrites.now { try sourceFolder(for: draft, moduleId: moduleId, in: $0) }
    }

    @concurrent nonisolated func ensureMyWriting() async throws { try await ensureMyWriting(since: now) }

    @discardableResult
    @concurrent nonisolated func saveNew(_ devotional: Devotional, moduleId: String, publishing: Bool = true) async throws -> Int {
        try await saveNew(devotional, moduleId: moduleId, publishing: publishing, since: now)
    }

    @concurrent nonisolated func saveKeptCopy(
        _ devotional: Devotional, moduleId: String, over second: Int, publishing: Bool = true
    ) async throws -> Int? {
        try await saveKeptCopy(devotional, moduleId: moduleId, over: second, publishing: publishing, since: now)
    }

    @discardableResult
    @concurrent nonisolated func saveHeld(
        _ devotional: Devotional, moduleId: String, over base: Int?, openedAfter deletions: Int = 0
    ) async throws -> ModuleDatabase.HeldWritingSave {
        try await saveHeld(devotional, moduleId: moduleId, over: base, openedAfter: deletions, since: now)
    }

    @concurrent nonisolated func recover(
        _ draft: Devotional, moduleId: String, over base: Int?, openedAfter deletions: Int, after error: Error,
        stopped: @MainActor @Sendable (StopReason) async -> Void = { _ in },
        reserving reserve: @Sendable (String) async -> Bool
    ) async throws -> LampWritingRecovery? {
        try await recover(
            draft, moduleId: moduleId, over: base, openedAfter: deletions, since: now, after: error, stopped: stopped,
            reserving: reserve
        )
    }

    @concurrent nonisolated func delete(id: String, moduleId: String, copySavedAt: Int?) async throws {
        try await delete(id: id, moduleId: moduleId, copySavedAt: copySavedAt, since: now)
    }

    @discardableResult
    @concurrent nonisolated func createModule(_ module: Module) async throws -> String {
        try await createModule(module, since: now)
    }

    @concurrent nonisolated func updateModule(_ module: Module) async throws { try await updateModule(module, since: now) }

    @concurrent nonisolated func importStore(
        newWritingsInto moduleId: String, planned: [String: Data]? = nil
    ) async throws -> ImportStore {
        try await importStore(newWritingsInto: moduleId, planned: planned, since: now)
    }

    @concurrent nonisolated func reset(moduleId: String) async throws { try await reset(moduleId: moduleId, since: now) }

    @concurrent nonisolated func conflicts(
        droppingSettled: Bool
    ) async throws -> (moduleId: String, conflicts: [DevotionalConflict])? {
        try await conflicts(droppingSettled: droppingSettled, since: now)
    }

    @discardableResult
    @concurrent nonisolated func resolve(
        _ conflict: DevotionalConflict, in moduleId: String, keeping choice: DevotionalConflictResolution,
        lastShown: Bool = true
    ) async throws -> Bool {
        try await resolve(conflict, in: moduleId, keeping: choice, lastShown: lastShown, since: now)
    }
}

extension ModuleDatabase {
    @discardableResult
    @concurrent func createNotesModule(_ module: Module) async throws -> String {
        try await createNotesModule(module, since: personalWrites.count)
    }

    @concurrent func updateNotesModule(_ module: Module) async throws {
        try await updateNotesModule(module, since: personalWrites.count)
    }
}

extension NotesStore.Chapter {
    init(sections: [NoteSection], isReadOnly: Bool, source: NotesStore.DraftSource? = nil) {
        self.init(sections: sections, isReadOnly: isReadOnly, source: source, since: 0)
    }
}

extension NotesStore {
    private var now: Int { database.personalWrites.count }

    @discardableResult
    @concurrent nonisolated func saveChapter(
        _ sections: [NoteSection], base: [NoteSection], in scope: NotesScope, localDeletions: Int? = nil
    ) async throws -> [Int] {
        try await saveChapter(sections, base: base, in: scope, localDeletions: localDeletions, since: now)
    }

    @concurrent func recoverChapter(
        _ sections: [NoteSection], base: [NoteSection], in scope: NotesScope, source: DraftSource?, after error: Error
    ) async throws -> Recovery? {
        try await recoverChapter(sections, base: base, in: scope, source: source, after: error, since: now)
    }

    @concurrent nonisolated func importNotes(
        _ notes: [Imported], into moduleId: String, named name: String
    ) async throws -> Int {
        try await importNotes(notes, into: moduleId, named: name, since: now)
    }

    @concurrent nonisolated func reset(moduleId: String) async throws { try await reset(moduleId: moduleId, since: now) }

    @concurrent nonisolated func conflicts(
        droppingSettled: Bool
    ) async throws -> (moduleId: String, conflicts: [NoteConflict])? {
        try await conflicts(droppingSettled: droppingSettled, since: now)
    }

    @discardableResult
    @concurrent nonisolated func resolve(
        _ conflict: NoteConflict, in moduleId: String, keeping choice: ConflictResolution
    ) async throws -> Bool {
        try await resolve(conflict, in: moduleId, keeping: choice, since: now)
    }

    func savePicture(_ image: UIImage, moduleId: String, verseId: Int) throws -> DevotionalMediaReference {
        try database.personalWrites.now { try savePicture(image, moduleId: moduleId, verseId: verseId, in: $0) }
    }

    func picturesAfterAdding(
        _ ref: DevotionalMediaReference, to json: String, moduleId: String, verseId: Int
    ) throws -> NotePictureMap {
        try database.personalWrites.now {
            try picturesAfterAdding(ref, to: json, moduleId: moduleId, verseId: verseId, in: $0)
        }
    }

    func movePictures(moduleId: String, from: Int, to: Int, mediaJson: String? = nil) throws {
        try database.personalWrites.now {
            try movePictures(moduleId: moduleId, from: from, to: to, mediaJson: mediaJson, in: $0)
        }
    }
}

extension HighlightStore {
    private var now: Int { database.personalWrites.count }

    @concurrent func removeSearchHit(_ entry: HighlightEntry) async throws -> Bool {
        try await database.personalWrites.now { try await removeSearchHit(entry, in: $0) }
    }

    @discardableResult
    @concurrent nonisolated func deleteSet(id: String, source: String? = nil) async throws -> Deletion? {
        try await deleteSet(id: id, source: source, since: now)
    }

    @concurrent nonisolated func makeSet(
        name: String?, description: String?, translationId: String, forFirstHighlight: Bool = false
    ) async throws -> HighlightSet {
        try await makeSet(
            name: name, description: description, translationId: translationId, forFirstHighlight: forFirstHighlight,
            since: now
        )
    }

    @concurrent func rename(_ module: Module, librarySetID: String? = nil) async throws {
        try await rename(module, librarySetID: librarySetID, since: now)
    }

    @concurrent func deleteModule(id: String, source: String?) async throws {
        try await deleteModule(id: id, source: source, since: now)
    }

    func writeHere(_ edit: Edit) throws -> Written? { try database.personalWrites.now { try writeHere(edit, in: $0) } }

    @discardableResult
    @concurrent func writeLibrary(_ edit: Edit) async throws -> Written {
        try await database.personalWrites.now { try await writeLibrary(edit, in: $0) }
    }
}

extension HighlightManager {
    func changeTheme(_ theme: HighlightTheme, removing: Bool = false) {
        changeTheme(theme, removing: removing, since: since)
    }

    func createHighlightSet(
        name: String? = nil, description: String? = nil, translationId: String? = nil, forFirstHighlight: Bool = false
    ) async throws -> HighlightSet {
        try await createHighlightSet(
            name: name, description: description, translationId: translationId, forFirstHighlight: forFirstHighlight,
            since: since
        )
    }

    func deleteHighlightSet(id: String) async throws { try await deleteHighlightSet(id: id, since: since) }
    func removeHighlight(_ highlight: HighlightEntry) throws { try removeHighlight(highlight, since: since) }
    func updateHighlight(_ highlight: HighlightEntry, newSc: Int, newEc: Int) throws {
        try updateHighlight(highlight, newSc: newSc, newEc: newEc, since: since)
    }
}

extension HighlightManager.Target {
    init(setId: String?, translationId: String?) { self.init(setId: setId, translationId: translationId, since: 0) }
}

extension DevotionalSharingManager {
    func importFromFile(
        _ fileURL: URL, moduleId: String = WritingCollection.id, store: WritingStore = .shared,
        newID: () -> String = { UUID().uuidString }
    ) throws -> [Devotional] {
        try store.database.personalWrites.now {
            try importFromFile(fileURL, moduleId: moduleId, store: store, newID: newID, in: $0)
        }
    }

    @discardableResult
    func importAndSave(
        _ fileURL: URL, moduleId: String = WritingCollection.id, store: WritingStore = .shared
    ) async throws -> [Devotional] {
        try await importAndSave(fileURL, moduleId: moduleId, store: store, since: store.database.personalWrites.count)
    }
}

extension NotesImportExportManager {
    @concurrent nonisolated func importNotesFromMarkdownString(_ content: String, moduleId: String) async throws -> Int {
        try await importNotesFromMarkdownString(content, moduleId: moduleId, since: 0)
    }
}

extension MarkdownConverter {
    static func importNotesFromMarkdown(_ markdown: String, moduleId: String, store: NotesStore) async throws -> Int {
        try await importNotesFromMarkdown(
            markdown, moduleId: moduleId, store: store, since: store.database.personalWrites.count
        )
    }

    @concurrent nonisolated static func importDevotionalsFromMarkdown(
        _ markdown: String, moduleId: String, store: WritingStore
    ) async throws -> Int {
        try await importDevotionalsFromMarkdown(
            markdown, moduleId: moduleId, store: store, since: store.database.personalWrites.count
        )
    }
}

extension WritingSaveLine {
    convenience init(moduleId: String? = nil, writingID: String? = nil, store: WritingStore = .shared) {
        self.init(moduleId: moduleId, writingID: writingID, store: store, since: store.database.personalWrites.count)
    }

    /// Opened just now, as far as deletions here go.
    convenience init(moduleId: String? = nil, writingID: String? = nil, store: WritingStore = .shared, since: Int) {
        self.init(moduleId: moduleId, writingID: writingID, store: store,
                  openedAfter: store.database.personalWrites.deletions, since: since)
    }
}

extension DevotionalView {
    init(
        devotional: Devotional, moduleId: String, initialMode: DevotionalViewMode = .read, onBack: (() -> Void)? = nil,
        store: WritingStore = .shared, line: WritingSaveLine? = nil, since: Int
    ) {
        self.init(devotional: devotional, moduleId: moduleId, initialMode: initialMode, onBack: onBack, store: store, line: line,
                  openedAfter: store.database.personalWrites.deletions, since: since)
    }
}

extension WritingSaveLine.Edit {
    /// For a writing whose text was never on a page of its own.
    init(writing: Devotional, markdown: String) {
        self.init(writing: writing, markdown: markdown, opened: Devotional.Opened(writing))
    }
}

extension DevotionalView {
    nonisolated static func keepAsCopy(
        _ devotional: Devotional, moduleId: String, over earlier: WritingSaveLine.KeptCopy? = nil,
        publishing: Bool = true, store: WritingStore = .shared
    ) async -> WritingSaveLine.KeptCopy? {
        await keepAsCopy(
            .init(writing: devotional, markdown: Devotional.Opened(devotional).text), moduleId: moduleId, over: earlier,
            publishing: publishing, store: store, since: store.database.personalWrites.count
        )
    }
}

extension NotesPane {
    func noteEditorWrote(
        _ content: String, section: NoteSection, in scope: NotesScope?, load number: Int,
        source: NotesStore.DraftSource?, store: NotesStore, didSave: @escaping @MainActor () -> Void = {}
    ) {
        noteEditorWrote(
            content, section: section, in: scope, load: number, source: source, store: store, since: load.since,
            didSave: didSave
        )
    }

    @discardableResult
    func save(
        in scope: NotesScope, store: NotesStore,
        lateEdit: (section: NoteSection, content: String)? = nil, heldSource: NotesStore.DraftSource? = nil,
        didSave: @escaping @MainActor () -> Void = {}
    ) -> Task<Void, Never> {
        save(in: scope, store: store, lateEdit: lateEdit, heldSource: heldSource, since: load.since, didSave: didSave)
    }
}

extension ModuleShareSelection {
    init() { self.init(since: 0) }
}

extension ModuleDeletion {
    init(type: ModuleType, moduleID: String, name: String, librarySetID: String? = nil) {
        self.init(type: type, moduleID: moduleID, name: name, librarySetID: librarySetID, since: 0)
    }

    func perform(in database: ModuleDatabase, source: String? = nil) async throws {
        try await perform(in: database, source: source, removed: { _ in })
    }

    func perform(in database: ModuleDatabase, removed: () async -> Void) async throws {
        try await perform(in: database, removed: { _ in await removed() })
    }
}

extension PhoneLibrary {
    func remove(moduleID: String, kind: LampModuleKind) async throws {
        try await remove(moduleID: moduleID, kind: kind, queuingForSync: false)
    }
}

/// What `Notice` says while `work` runs, each as its title and message.
func hearing(_ work: () async throws -> Void) async rethrows -> [String] {
    let heard = OSAllocatedUnfairLock(initialState: [String]())
    try await Notice.$heard.withValue({ title, message in heard.withLock { $0.append("\(title): \(message)") } }) {
        try await work()
    }
    return heard.withLock { $0 }
}

let deletionNotRecorded = "Deletion Not Recorded: Deleted here, but Lamp couldn’t record it for sync. "
    + "Your other devices may still have what you deleted."

extension LibrarySyncPass {
    @discardableResult
    nonisolated static func deleteDocument(
        writingID: String, name: String, seen: Data, source: String?, device: String,
        documents: LampWritingDocumentStore? = nil, reviews: LampWritingReviewStore? = nil,
        database: ModuleDatabase = .shared
    ) throws -> String? {
        try database.personalWrites.now {
            try deleteDocument(
                writingID: writingID, name: name, seen: seen, source: source, device: device, documents: documents,
                reviews: reviews, database: database, in: $0
            )
        }
    }
}

extension WritingDocuments {
    @MainActor static func save(
        _ text: String, writingID: String, name: String, opened: WritingDocumentContents?, store: WritingStore = .shared
    ) async throws -> WritingDocumentContents? {
        try await save(
            text, writingID: writingID, name: name, opened: opened, store: store,
            beside: nil, since: store.database.personalWrites.count
        )
    }

    @MainActor static func saveRestored(
        _ restored: String, writingID: String, name: String, opened: WritingDocumentContents,
        plan: LampWritingReview.RestorePlan, base: String, known: [String], store: WritingStore = .shared
    ) async throws -> WritingDocumentContents? {
        try await saveRestored(
            restored, writingID: writingID, name: name, opened: opened, plan: plan, base: base, known: known,
            store: store, beside: nil, since: store.database.personalWrites.count
        )
    }

    @MainActor static func saveAsCopy(
        _ text: String, writingID: String, of name: String, source: LampWritingDocumentText, store: WritingStore = .shared
    ) async throws -> String {
        try await saveAsCopy(
            text, writingID: writingID, of: name, source: source, store: store,
            beside: nil, since: store.database.personalWrites.count
        )
    }

    @MainActor static func delete(
        writingID: String, name: String, seen: Data, store: WritingStore = .shared
    ) async throws -> String? {
        try await delete(
            writingID: writingID, name: name, seen: seen, store: store, beside: nil, since: store.database.personalWrites.count
        )
    }
}

extension WritingReviewSession {
    func follow(
        writingID: String, document: String? = nil, text: String, isShown: Bool, hasMarks: Bool = true
    ) async {
        await follow(
            writingID: writingID, document: document, text: text, isShown: isShown, hasMarks: hasMarks,
            since: ModuleDatabase.shared.personalWrites.count
        )
    }
}

extension WritingRestoreObligations {
    @discardableResult
    func owe(
        _ plan: LampWritingReview.RestorePlan, from base: String, to restored: String, carryingFrom known: [String],
        in place: LampWritingReviewWork.Reservation?, for writingID: String, clearedSince: Bool = false
    ) -> UUID {
        owe(
            plan, from: base, to: restored, carryingFrom: known, in: place, for: writingID, clearedSince: clearedSince,
            since: ModuleDatabase.shared.personalWrites.count
        )
    }

    func settle(writingID: String, saved: String, current: String? = nil, owedThen: Set<UUID>? = nil) async {
        try? await ModuleDatabase.shared.personalWrites.now {
            await settle(writingID: writingID, saved: saved, current: current, owedThen: owedThen, in: $0)
        }
    }
}

extension WritingSaveLine {
    func addMedia(store: WritingStore = .shared, _ add: @escaping @MainActor () async -> Void) {
        addMedia(store: store) { (_: PersonalWriteDoor.Entry) in await add() }
    }

    func enqueueLeaving(
        over opened: Int?, text: String, carry: LampWritingReviewWork.Carry?,
        write: @escaping @MainActor (Int?, KeptCopy?, Int) async -> DevotionalView.WriteOutcome
    ) -> Task<DevotionalView.WriteOutcome, Never> {
        enqueueLeaving(over: opened, text: text, carry: { _ in carry }) { base, copy, snapshot, _ in
            await write(base, copy, snapshot)
        }
    }
}

extension LinkedWriting {
    init(devotional: Devotional, moduleId: String) {
        self.init(devotional: devotional, moduleId: moduleId, openedAfter: 0, since: 0)
    }
}

extension ModuleSyncManager {
    /// A file picked just now.
    @concurrent nonisolated static func readDocument(
        at url: URL, for database: ModuleDatabase = .shared
    ) async throws -> ModuleDocument {
        try await readDocument(at: url, since: database.personalWrites.count)
    }
}

extension ModuleImportQueue {
    mutating func enqueue(_ url: URL) { enqueue(url, since: 0) }
    mutating func deliver(_ index: Int) { deliver(index, since: 0) }
}

extension WritingImporter {
    static func plan(_ urls: [URL]) async throws -> PendingWritingImport {
        try await plan(urls, since: WritingStore.shared.database.personalWrites.count)
    }
}

extension WritingDropFolder {
    static func pendingImport(
        in folder: URL, earlierFolder: URL? = nil, defaults: UserDefaults
    ) async -> PendingWritingImport? {
        await pendingImport(in: folder, earlierFolder: earlierFolder, defaults: defaults,
                            since: WritingStore.shared.database.personalWrites.count)
    }
}

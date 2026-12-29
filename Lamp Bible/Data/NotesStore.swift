import Foundation
import GRDB
import LampCore
import LampModuleKit
import UIKit
import os

// Core dates an install against all endpoints, while the pass plans against
// just one. Keep both views of the same read, before provisional iCloud seeds.
struct NotesSyncSnapshot {
    var digests: [LampExactID: Set<String>] = [:]
    var records = LampSyncFileRecords()
    var removals: [SyncPendingManifestChange] = []
    var removedHere: [LampExactID: Int64] = [:]
    var pickedAt: [LampExactID: Int64] = [:]
    var restored = Set<LampExactID>()

    init() {}

    static func currentPath(_ path: String) -> LampExactID {
        LampExactID(LampSyncFolderLayout.formatFourPath(ofFormatThree: path) ?? path)
    }

    init(in db: Database, installed: Set<LampExactID>, kinds: Set<ModuleType>) throws {
        // Project only exact installed paths into core's String-keyed dating
        // dictionaries. At a source, a current record supersedes the old spelling.
        let notes = kinds.contains(.notes) ? ModuleType.notes.libraryFolder + "/*" : ""
        let writing = kinds.contains(.devotional) ? ModuleType.devotional.libraryFolder + "/*" : ""
        let old = kinds.contains(.devotional) ? LampSyncFolderLayout.FormatThree.writingFolder + "/*" : ""
        let rows = try Row.fetchCursor(db, sql: """
            SELECT source, path, uploaded_digest FROM sync_file_records
            WHERE (path GLOB ? OR path GLOB ? OR path GLOB ?) AND \(SyncFileRecord.vouches)
            """, arguments: [notes, writing, old])
        while let row = try rows.next() {
            let original: String = row["path"]
            let path = Self.currentPath(original)
            let digest: String? = row["uploaded_digest"]
            if let digest { digests[path, default: []].insert(digest) }
            if installed.contains(path) {
                let source: String = row["source"]
                if !LampExactID.same(original, path.string), records.record(path.string, in: source) != nil { continue }
                records.sources[source, default: .init()].files[path.string] = .init(uploadedDigest: digest)
            }
        }
        removals = try kinds.flatMap { try ModuleDatabase.pendingModuleRemovals(in: db, kind: $0) }
        for removal in removals {
            let key = Self.currentPath(removal.path)
            if installed.contains(key) { removedHere[key] = max(removedHere[key] ?? removal.at, removal.at) }
        }
    }

    mutating func forget(_ path: String) {
        digests[LampExactID(path)] = nil
        for source in Array(records.sources.keys) {
            records.forget(path, in: source)
        }
    }
}

extension ModuleDatabase {
    static func pendingModuleRemovals(in db: Database, kind: ModuleType) throws -> [SyncPendingManifestChange] {
        let folder = kind.libraryFolder + "/*"
        let old = kind == .devotional ? LampSyncFolderLayout.FormatThree.writingFolder + "/*" : folder
        return try SyncPendingManifestChange.fetchAll(db, sql: """
            SELECT * FROM sync_pending_manifest_changes WHERE change = 'delete' AND (path GLOB ? OR path GLOB ?)
            """, arguments: [folder, old])
    }

    #if DEBUG
    @TaskLocal static var beforeNotesListing: (@Sendable () throws -> Void)?
    @TaskLocal static var beforeNotesStat: (@Sendable (URL) throws -> Void)?
    @TaskLocal static var beforeNotesAdoption: (@Sendable () throws -> Void)?
    #endif

    // Include a hand import's destination before installing the archive.
    @concurrent func notesSnapshot(
        passSource: String? = nil, importing path: LampExactID? = nil, kinds: Set<ModuleType> = [.notes]
    ) async throws -> (notes: NotesSyncSnapshot, pass: LampSyncFileRecords) {
        #if DEBUG
        try Self.beforeNotesListing?()
        #endif
        let files = try await phone.library.checkedModuleFiles().filter { kinds.contains($0.module.kind) }
        var installed = Set(files.compactMap { try? LampExactID($0.syncPath()) })
        if let path { installed.insert(path) }
        var (notes, pass) = try read { db in
            let notes = try NotesSyncSnapshot(in: db, installed: installed, kinds: kinds)
            let pass = try passSource.map { try Self.libraryRecords(source: $0, in: db) } ?? LampSyncFileRecords()
            return (notes, pass)
        }
        if !notes.removals.isEmpty {
            // A hand pick survives a failed queue clear even when its metadata
            // forbids adoption. Fetches and restores have the epoch date.
            for file in files {
                guard let key = try? LampExactID(file.syncPath()), notes.removedHere[key] != nil else { continue }
                #if DEBUG
                try Self.beforeNotesStat?(file.fileURL)
                #endif
                guard let date = LampFileModification.date(of: file.fileURL) else { continue }
                if date.timeIntervalSince1970 != 0 { notes.pickedAt[key] = LampSyncSavedAt.milliseconds(date) }
            }
            // A portable restore can bring back editable rows directly,
            // without leaving an archive to adopt.
            for module in try await phone.library.editableModules() where kinds.contains(module.kind) {
                let path = try LampSyncFolderLayout.modulePath(kind: .init(module.kind), moduleID: module.id)
                notes.restored.insert(LampExactID(path))
            }
        }
        return (notes, pass)
    }

    @concurrent func notesOutsidePass(importing path: LampExactID? = nil, kind: ModuleType = .notes) async throws -> NotesSyncSnapshot {
        // The library owns adoption and cancellation together. It reads
        // every source, its pending erasure and the queue under its lock.
        if isSyncClaimed { return NotesSyncSnapshot() }
        let pending = try await phone.library.pendingErasure()
        try forgetErasedRecords(pending.paths, claims: claimedKinds)
        return try await notesSnapshot(importing: path, kinds: [kind]).notes
    }

    @concurrent func adoptInstalledWriting(source: String = "") async throws {
        guard isClaimed(.devotional) else { return }
        try await adoptInstalledModules(notesOutsidePass(kind: .devotional), kinds: [.devotional], source: source)
    }

    // No active provider means no provider revision to prefer.
    @concurrent func adoptInstalledNotes(source: String = "") async throws {
        guard isClaimed(.notes) else { return }
        try await adoptInstalledNotes(notesOutsidePass(), source: source)
    }

    // The install committed. Cancel its deletion even if the following
    // adoption fails, using the pre-install snapshot for both operations.
    @concurrent func finishModuleImport(
        _ path: LampExactID, kind: ModuleType, snapshot: NotesSyncSnapshot, source: String
    ) async {
        if isSyncClaimed {
            do { try await adoptInstalledModules(snapshot, kinds: [kind], source: source) }
            catch {
                Logger(subsystem: "com.neus.Lamp-Bible", category: "NotesStore")
                    .warning("Module installed but adoption failed: \(PhoneLibrary.errorCase(error), privacy: .public)")
            }
            return
        }
        var snapshot = snapshot
        let logger = Logger(subsystem: "com.neus.Lamp-Bible", category: "NotesStore")
        do {
            try clearPendingManifestChanges(snapshot.removals.filter { NotesSyncSnapshot.currentPath($0.path) == path })
        } catch {
            logger.warning("Could not clear module removal: \(PhoneLibrary.errorCase(error), privacy: .public)")
        }
        do {
            snapshot.removals.removeAll { NotesSyncSnapshot.currentPath($0.path) == path }
            try await adoptInstalledModules(snapshot, kinds: [kind], source: source)
        } catch {
            logger.warning("Module installed but adoption failed: \(PhoneLibrary.errorCase(error), privacy: .public)")
        }
    }

    @discardableResult
    @concurrent func adoptInstalledNotes(
        _ snapshot: NotesSyncSnapshot, source: String
    ) async throws -> Bool {
        try await adoptInstalledModules(snapshot, kinds: [.notes], source: source)
    }

    @discardableResult
    @concurrent func adoptInstalledModules(
        _ snapshot: NotesSyncSnapshot, kinds: Set<ModuleType>, source: String
    ) async throws -> Bool {
        guard !kinds.isEmpty, kinds.isSubset(of: claimedKinds) else { return false }
        var returned = snapshot.restored
        #if DEBUG
        try Self.beforeNotesAdoption?()
        #endif
        if isSyncClaimed {
            let results = try await phone.library.makeInstalledModulesEditable(kinds: kinds)
            let adopted = results.contains { $0.verdict.madeEditable }
            if adopted { await phone.refreshAfterChange() }
            if kinds.contains(.notes) { await refreshNotesList() }
            if kinds.contains(.devotional) { await refreshWritingList() }
            return adopted
        }
        let results = try await phone.library.makeInstalledModulesEditable(
            kinds: kinds, records: snapshot.records, source: source,
            removedHere: Dictionary(snapshot.removedHere.map { ($0.key.string, $0.value) }, uniquingKeysWith: max)
        )
        for result in results where result.verdict.madeEditable {
            let path = try LampSyncFolderLayout.modulePath(kind: .init(result.module.kind), moduleID: result.module.id)
            returned.insert(LampExactID(path))
        }
        let cancelled = snapshot.removals.filter { removal in
            let key = NotesSyncSnapshot.currentPath(removal.path)
            // Different sources can have different removal times for the same pick.
            if let picked = snapshot.pickedAt[key] { return removal.at < picked }
            return returned.contains(key)
        }
        let adopted = results.contains { $0.verdict.madeEditable }
        if adopted || !cancelled.isEmpty {
            await phone.refreshAfterChange()
            if kinds.contains(.notes) { await refreshNotesList() }
            if kinds.contains(.devotional) { await refreshWritingList() }
            // The queue matches the original source, path and stamp. Never
            // re-read the queue and cancel a deletion made during adoption.
            try clearPendingManifestChanges(cancelled)
        } else if kinds == [.devotional] {
            await refreshWritingList()
        }
        return adopted
    }

    @concurrent func refreshNotesList() async {
        guard isClaimed(.notes) else { return }
        do {
            guard try await phone.refreshEditableNotes() else { return }
        } catch {
            Logger(subsystem: "com.neus.Lamp-Bible", category: "NotesStore")
                .error("Could not list editable notes: \(PhoneLibrary.errorCase(error), privacy: .public)")
            return
        }
        await notifyNotesListChanged()
    }

    @discardableResult
    @concurrent func createNotesModule(_ module: Module, since count: Int) async throws -> String {
        guard module.type == .notes else { throw ModuleSyncError.moduleNotEditable(module.id) }
        try requireClaimed(.notes)
        let write = try await personalWrites.entry(since: count)
        defer { write.end() }
        return try await creatingPersonalModule {
            try await phone.library.createEditableModule(
                kind: .notes, name: module.name, description: module.description,
                author: module.author, version: module.version
            )
        }
    }

    // The ID may only be known after creation. Take the queue snapshot
    // first so a subsequent deletion stays queued at its own timestamp.
    @discardableResult
    @concurrent func creatingPersonalModule(
        kind: ModuleType = .notes, _ create: () async throws -> LampEditableModule
    ) async throws -> String {
        if isSyncClaimed {
            let created = try await create()
            if kind == .devotional { await refreshWritingList() }
            if kind == .notes { await refreshNotesList() }
            return created.id
        }
        let pending = try read { try Self.pendingModuleRemovals(in: $0, kind: kind) }
        let created = try await create()
        let path = try LampExactID(LampSyncFolderLayout.modulePath(kind: .init(kind), moduleID: created.id))
        if kind == .devotional { await refreshWritingList() }
        try clearPendingManifestChanges(pending.filter { NotesSyncSnapshot.currentPath($0.path) == path })
        if kind == .notes { await refreshNotesList() }
        return created.id
    }

    @concurrent func updateNotesModule(_ module: Module, since count: Int) async throws {
        guard module.type == .notes else { throw ModuleSyncError.moduleNotEditable(module.id) }
        try requireClaimed(.notes)
        let write = try await personalWrites.entry(since: count)
        defer { write.end() }
        guard try await phone.library.editableModule(id: module.id)?.kind == .notes else {
            throw ModuleSyncError.moduleNotEditable(module.id)
        }
        try await phone.library.updateEditableModule(
            id: module.id, name: module.name, description: module.description, author: module.author
        )
        await refreshNotesList()
    }
}

/// Whose notes are in memory: what a save writes to, and what an edit
/// arriving late is checked against.
struct NotesScope: Equatable {
    let moduleId: String
    let book: Int
    let chapter: Int

    static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.book == rhs.book && lhs.chapter == rhs.chapter && LampExactID.same(lhs.moduleId, rhs.moduleId)
    }

    /// A verse of the chapter as a note names it; 0 is the chapter's own note.
    func verseId(_ verse: Int) -> Int {
        book * 1_000_000 + chapter * 1000 + verse
    }

    /// The verse a whole reference names in this chapter; nil for another's.
    func verse(_ reference: Int) -> Int? {
        reference / 1_000 == chapterKey ? reference % 1_000 : nil
    }

    /// The chapter as a sync pass names an open one, whichever module it's in.
    var chapterKey: Int { verseId(0) / 1_000 }

    /// Names a section to the editor, across rebuilds of the list.
    func editorKey(_ sectionId: String) -> String { editorKeyPrefix + sectionId }
    /// What the keys of the chapter's sections begin with.
    var editorKeyPrefix: String { "\(moduleId)|\(book)|\(chapter)|" }
}

/// Notes in the library. Until they have moved there, what only shows them
/// shows none, and everything else throws `KindNotReady`, so no editor opens
/// on a chapter that can't be saved. Nothing here asks the old store.
///
/// Callers name a verse in a module. Only this adapter needs to know
/// which row a panel save or a Markdown import would name.
struct NotesStore {
    let database: ModuleDatabase
    let manager: ModuleSyncManager
    var afterRead: @Sendable () async -> Void = {}
    var beforeWrite: @Sendable () async throws -> Void = {}
    #if DEBUG
    var beforeRecovery: (@Sendable (Int) async throws -> Void)?
    var beforeRead: (@Sendable () async throws -> Void)?
    #endif

    static let shared = NotesStore(database: .shared, manager: .shared)

    /// Every call to the library comes this way, so none reaches one that
    /// notes haven't moved to.
    private var library: LampLibrary {
        get throws {
            try database.requireClaimed(.notes)
            return database.phone.library
        }
    }

    /// The way in for a save that can wait. Words typed stay with whoever
    /// asked, as nothing has been written.
    private func enter(since count: Int) async throws -> PersonalWriteDoor.Entry {
        try database.requireClaimed(.notes)
        return try await database.personalWrites.entry(since: count)
    }

    private static func owner(_ moduleId: String) -> String {
        NoteMedia.isKeptByVerse(moduleId) ? LampPersonalModule.notes.id : moduleId
    }

    // Search returns the library owner ID. The picker uses the collection ID.
    private static func isMyNotes(_ moduleId: String) -> Bool {
        LampExactID.same(owner(moduleId), LampPersonalModule.notes.id)
    }

    // All three library reads put the newest copy first within each verse.
    private static func newest(_ notes: [LampVerseNote]) -> [NoteEntry] {
        var seen = Set<Int>()
        return notes.compactMap { seen.insert($0.reference).inserted ? NoteEntry($0) : nil }
    }

    private func libraryChapter(_ scope: NotesScope) async throws -> [NoteEntry] {
        try await Self.newest(library.verseNotes(
            bookNumber: scope.book, chapterNumber: scope.chapter, moduleID: Self.owner(scope.moduleId)
        ))
    }

    private func canEditInLibrary(_ id: String) async throws -> Bool {
        if Self.isMyNotes(id) { return true }
        return try await library.editableModule(id: id)?.kind == .notes
    }

    private func requireInstalledNotes(_ moduleId: String) throws {
        // The installed database is named by a folded key. Verify its
        // exact owner before opening a saved picker selection.
        guard try database.phone.installedModules().contains(where: {
            $0.module.kind == .notes && LampExactID.same($0.module.id, moduleId)
        }) else { throw ModuleSyncError.moduleNotFound(moduleId) }
    }

    // Core reads installed notes by verse or chapter. Visit only chapters
    // present in this archive, in the order Markdown groups them.
    private func installedNotes(_ moduleId: String) async throws -> [NoteEntry] {
        let chapters = try database.phone.read(moduleID: moduleId, kind: .notes) { db in
            try Row.fetchAll(db, sql: """
                SELECT DISTINCT book, chapter FROM note_entries ORDER BY book, chapter
                """).map { ($0["book"] as Int, $0["chapter"] as Int) }
        }
        var entries: [NoteEntry] = []
        for (book, chapter) in chapters {
            try Task.checkCancellation()
            let notes = try await library.moduleVerseNotes(
                moduleID: moduleId, bookNumber: book, chapterNumber: chapter
            )
            entries.append(contentsOf: notes.map(NoteEntry.init))
        }
        return entries
    }

    // The closing editor can outlive both the picker row and the loaded chapter.
    struct DraftSource: Equatable {
        let localDeletions: Int
        let name: String?
        let titles: [Int: String]
    }

    struct Chapter {
        let sections: [NoteSection]
        let isReadOnly: Bool
        var source: DraftSource?
        /// What this device had ended before the chapter was read, for a save
        /// of anything typed in it.
        let since: Int
    }

    @concurrent nonisolated func chapter(_ scope: NotesScope) async throws -> [NoteSection] {
        try await readChapter(scope).sections
    }

    /// The way into an editor: it opens on no chapter that this hasn't read.
    @concurrent nonisolated func readChapter(_ scope: NotesScope) async throws -> Chapter {
        let library = try library
        let since = database.personalWrites.count
        try Task.checkCancellation()
        #if DEBUG
        try await beforeRead?()
        #endif
        let start = DispatchTime.now().uptimeNanoseconds
        var source: DraftSource?
        let entries: [NoteEntry]
        let readOnly: Bool
        let personal = Self.isMyNotes(scope.moduleId)
        let localDeletions = personal ? nil : database.moduleDeletions(scope.moduleId).completed
        let module = personal ? nil : try await library.editableModule(id: scope.moduleId)
        if personal || module?.kind == .notes {
            entries = try await libraryChapter(scope)
            if let localDeletions {
                let titles = entries.compactMap { entry -> (Int, String)? in
                    guard let title = entry.titleForEditing else { return nil }
                    return (entry.verseId, title)
                }
                source = DraftSource(localDeletions: localDeletions, name: module?.name,
                                     titles: Dictionary(uniqueKeysWithValues: titles))
            }
            readOnly = false
        } else {
            try requireInstalledNotes(scope.moduleId)
            entries = try await library.moduleVerseNotes(
                moduleID: scope.moduleId, bookNumber: scope.book, chapterNumber: scope.chapter
            ).map(NoteEntry.init)
            readOnly = true
        }
        let sections = NotesLoad.sections(entries)
        let ms = Double(DispatchTime.now().uptimeNanoseconds - start) / 1_000_000
        Logger(subsystem: "com.neus.Lamp-Bible", category: "NotesStore")
            .notice("NOTES READ ms=\(ms, format: .fixed(precision: 2), privacy: .public)")
        await afterRead()
        return Chapter(sections: sections, isReadOnly: readOnly, source: source, since: since)
    }

    func searchTitle(moduleId: String) -> String {
        if LampExactID.same(moduleId, LampPersonalModule.notes.id) {
            return LampPersonalModule.notes.name
        }
        return (try? database.registry.getModule(id: moduleId))?.name ?? "Note"
    }

    @concurrent nonisolated func note(moduleId: String, verseId: Int, named id: String?) async throws -> NoteEntry? {
        let library = try library
        if try await canEditInLibrary(moduleId) {
            let rows = try await library.verseNotes(reference: verseId, moduleID: Self.owner(moduleId))
            await afterRead()
            return rows.first.map(NoteEntry.init)
        }
        try requireInstalledNotes(moduleId)
        let rows = try await library.moduleVerseNotes(moduleID: moduleId, reference: verseId)
        await afterRead()
        if let id, let row = rows.first(where: { LampExactID.same($0.id, id) }) { return NoteEntry(row) }
        return rows.first.map(NoteEntry.init)
    }

    @concurrent nonisolated func all(moduleId: String) async throws -> [NoteEntry] {
        let rows: [NoteEntry]
        let library = try library
        if try await canEditInLibrary(moduleId) {
            rows = try await Self.newest(library.verseNotes(moduleID: Self.owner(moduleId)))
        } else {
            rows = try await installedNotes(moduleId)
        }
        await afterRead()
        return rows
    }

    func deletedHere(_ scope: NotesScope, since localDeletions: Int) -> Bool {
        Self.deletedHere(scope, since: localDeletions, in: database)
    }

    static func deletedHere(_ scope: NotesScope, since localDeletions: Int, in database: ModuleDatabase) -> Bool {
        !isMyNotes(scope.moduleId) && database.moduleDeletions(scope.moduleId).completed != localDeletions
    }

    /// Saves what the person changed between `base` and `sections`. A stored
    /// note they took out or cleared goes only if it still says what the pane
    /// showed. Any other stays, and its verse is returned for the pane to read
    /// the chapter again.
    ///
    /// Its limits:
    /// - A title changed elsewhere can keep a note once.
    /// - A note that arrived where the pane showed none is written over by
    ///   words typed there, but not by a note moved there. That one stays
    ///   where it was, or goes under the other where its row lacks words it
    ///   has now or was taken by a new note. Copies of its pictures stay at
    ///   the destination. Another change to its verses before the pane has
    ///   read the chapter again writes over the note that arrived.
    /// - A change made between the read here and core's write is not seen.
    /// - An editor's reply that arrives after a delete, a footnote's deletion
    ///   or a move can bring back or lose the last text typed in it.
    @discardableResult
    @concurrent nonisolated func saveChapter(
        _ sections: [NoteSection], base: [NoteSection], in scope: NotesScope,
        localDeletions: Int? = nil, since count: Int
    ) async throws -> (kept: [Int], joined: [Int]) {
        let write = try await enter(since: count)
        defer { write.end() }
        try await beforeWrite()
        let entries = convertSectionsToEntries(sections, in: scope, base: base)
        let original = convertSectionsToEntries(base, in: scope)
        // A late editor save can outlive the editable module it opened.
        guard try await canEditInLibrary(scope.moduleId) else {
            throw ModuleSyncError.moduleNotEditable(scope.moduleId)
        }
        let changes = ModuleDatabase.chapterChanges(entries, base: original, exactFootnoteIDs: true)
        // Use the live chapter to carry titles and skip notes already deleted.
        // Comparing the draft to it instead of its base would overwrite sync arrivals.
        let current = try await libraryChapter(scope)
        // A reinstall during the read must not inherit the old draft's pictures.
        func checkSource() throws {
            if let localDeletions, deletedHere(scope, since: localDeletions) {
                throw ModuleSyncError.moduleNotEditable(scope.moduleId)
            }
        }
        try checkSource()
        let stored = Dictionary(uniqueKeysWithValues: current.map { ($0.verseId, $0) })
        let before = Dictionary(original.map { ($0.verseId, $0) }, uniquingKeysWith: { first, _ in first })
        var operations: [LampLibrary.VerseNoteOperation] = []
        var shown: [Int: NoteEntry.Shown] = [:]
        for (section, entry) in zip(base, original) {
            // Only an empty section's row can be at other verses than its own.
            guard let row = section.holdsText ? entry.verseId : section.stored?.reference else { continue }
            // Its title is judged there too, as one that only names its verses.
            shown[row] = NoteEntry(moduleId: entry.moduleId, verseId: row, title: entry.title, content: entry.content,
                                   verseRefs: entry.verseRefs, footnotes: entry.footnotes).shown
        }
        // Of two sections at one verse, the one with something in it is saved.
        let drafts = Dictionary(sections.map { (scope.verseId($0.verseStart ?? 0), $0) },
                                uniquingKeysWith: { first, second in first.holdsText ? first : second })
        let drafted = NoteSection.rowsHeld(by: sections, of: base, in: scope)
        var held = drafted
        var kept: [Int] = [], joined: [Int] = []
        for var note in changes.saved where drafts[note.verseId]?.holdsText == true {
            let current = stored[note.verseId]
            let section = drafts[note.verseId]?.stored
            // Moved onto a note the pane didn't show there: both stay. Any of
            // the verses it left may have its row, so none is deleted.
            if let current, shown[note.verseId] == nil, let moved = drafts[note.verseId], !moved.movedFrom.isEmpty,
               // Not one moved before the last save, and typed in again here.
               !base.contains(where: { $0.identity == moved.identity && $0.verseStart == moved.verseStart }) {
                let sources = moved.movedFrom.map(scope.verseId).filter { shown[$0] != nil && !drafted.contains($0) }
                if sources.contains(where: { stored[$0]?.shown.saysTheWords(of: note.shown) == true }) {
                    held.formUnion(sources)
                    kept.append(note.verseId)
                    continue
                }
                joined.append(note.verseId)
                let both = current.joined(with: moved)
                try copyPicturesAcrossClaim(both.mediaJson, moduleId: note.moduleId, verseId: note.verseId)
                operations.append(.save(reference: note.verseId, edit: both.libraryEdit))
                continue
            }
            // A new or moved note in the place of one the pane showed there
            // has its own title, not that one's.
            if let was = shown[note.verseId], section?.reference != note.verseId,
               current == nil || current?.shown == was {
                note.title = section?.ownTitle
            } else if let current {
                note.title = current.titleForEditing
            }
            if let current {
                note.keepRange(of: current, unlessChangedFrom: before[note.verseId])
                // So do its footnotes, but never without words: a save with
                // neither is a deletion.
                if note.shown.footnotes == before[note.verseId]?.shown.footnotes,
                   !note.content.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                    note.footnotesJson = current.footnotesJson
                }
            }
            try copyPicturesAcrossClaim(note.mediaJson, moduleId: note.moduleId, verseId: note.verseId)
            operations.append(.save(reference: note.verseId, edit: note.libraryEdit))
        }
        for (row, was) in shown.sorted(by: { $0.key < $1.key }) where !held.contains(row) {
            // Core records even a deletion of a verse that never held a note.
            guard let current = stored[row] else { continue }
            if current.shown == was {
                operations.append(.delete(reference: row))
            } else {
                kept.append(row)
            }
        }
        try checkSource()
        try await applyVerseNoteOperations(operations, moduleID: Self.owner(scope.moduleId))
        return (kept, joined)
    }

    struct Recovery {
        var saved = 0
        var appended = 0
        var droppedPictures = false

        func caption(_ name: String?) -> String {
            let subject = name ?? "The notes module"
            if saved == 0 { return "\(subject) was deleted, so the empty note was discarded." }
            if saved == 1 {
                let addition = appended > 0 ? " It was added under the existing note." : ""
                return "\(subject) was deleted, so this note was saved in My Notes." + addition
                    + (droppedPictures ? " Its pictures could not be kept." : "")
            }
            var message = "\(subject) was deleted, so these notes were saved in My Notes."
            if appended == 1 { message += " One was added under an existing note." }
            if appended > 1 { message += " \(appended) were added under existing notes." }
            return message + (droppedPictures ? " Some pictures could not be kept." : "")
        }
    }

    // Only the pane can vouch for an open draft. The module may disappear
    // before the editability check or between that check and core's write.
    /// `held` is each verse's note as the pane last knew the module to have
    /// it, which is what My Notes got from the module, and `earlier` what the
    /// last recovery of a verse wrote there. Only that is replaced. Anything
    /// else there stays, with the draft under it. `recovered` hears of each
    /// note written.
    @concurrent func recoverChapter(
        _ sections: [NoteSection], base: [NoteSection], in scope: NotesScope,
        source: DraftSource?, held: [NoteSection], earlier: [Int: LampVerseNote] = [:],
        after error: Error, since count: Int, recovered: @MainActor @Sendable (LampVerseNote) -> Void
    ) async throws -> Recovery? {
        let write = try await enter(since: count)
        defer { write.end() }
        let library = try library
        let id: String
        switch error {
        case ModuleSyncError.moduleNotEditable(let missing), LampLibraryError.moduleNotFound(let missing):
            id = missing
        default: throw error
        }
        guard !Self.isMyNotes(id), LampExactID.same(scope.moduleId, id),
              try await library.editableModule(id: id)?.kind != .notes else { throw error }
        do {
            try requireInstalledNotes(id)
            throw error
        } catch ModuleSyncError.moduleNotFound { /* No read-only copy either. */ }
        let deletions = database.moduleDeletions(id)
        guard deletions.pending == 0 else { throw error }
        // Deleted here since the draft was read: that takes it, and nothing
        // is brought back from it. The pane keeps what was typed to copy.
        guard deletions.completed == (source?.localDeletions ?? 0) else { throw error }

        let changes = ModuleDatabase.chapterChanges(
            convertSectionsToEntries(sections, in: scope, base: base), base: convertSectionsToEntries(base, in: scope),
            exactFootnoteIDs: true
        )
        guard !changes.saved.isEmpty else { return nil }
        let known = Dictionary(zip(held, convertSectionsToEntries(held, in: scope)).map { section, entry in
            var entry = entry
            entry.title = section.stored?.title ?? source?.titles[entry.verseId]
            return (entry.verseId, entry)
        }, uniquingKeysWith: { first, _ in first })
        var recovery = Recovery()
        defer { if recovery.saved > 0 { database.personalMarksDidChange() } }
        for var entry in changes.saved {
            #if DEBUG
            try await beforeRecovery?(entry.verseId)
            #endif
            entry.title = entry.title ?? source?.titles[entry.verseId]
            let key = LampLibrary.noteID(moduleID: id, reference: entry.verseId)
            let draft = entry.libraryCopy(id: key, owner: id)
            // Only core can check whether My Notes has changed since.
            guard let saved = try await library.recoverNote(
                draft, over: earlier[entry.verseId] ?? known[entry.verseId]?.libraryCopy(id: key, owner: id)
            ) else { continue }
            await recovered(draft)
            recovery.saved += 1
            if saved.appended { recovery.appended += 1 }
            recovery.droppedPictures = recovery.droppedPictures || saved.droppedPictures
        }
        return recovery
    }

    private func applyVerseNoteOperations(
        _ operations: [LampLibrary.VerseNoteOperation], moduleID: String
    ) async throws {
        // Core clears a deleted note's conflict rows in the same write.
        try await library.applyVerseNoteOperations(operations, moduleID: moduleID)
        if !operations.isEmpty { database.personalMarksDidChange() }
    }

    private func convertSectionsToEntries(
        _ sections: [NoteSection], in scope: NotesScope, base: [NoteSection] = []
    ) -> [NoteEntry] {
        let originals = Dictionary(base.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        return sections.map { section in
            let verseId = scope.verseId(section.verseStart ?? 0)
            let stored = section.stored ?? originals[section.id]?.stored
            let references: [Int]?
            if let stored {
                references = stored.references
            } else {
                references = NoteRange.references(from: verseId, through: section.verseEnd ?? 0)
            }
            return NoteEntry(
                id: NoteEntry.panelID(moduleId: scope.moduleId, verseId: verseId),
                moduleId: scope.moduleId,
                verseId: verseId,
                title: stored?.ownTitle,
                content: section.content,
                verseRefs: references,
                lastModified: Int(Date().timeIntervalSince1970),
                footnotes: section.footnotes,
                mediaJson: section.mediaJson
            )
        }
    }

    struct Imported {
        let verseId: Int
        var title: String? = nil
        var content: String
        var verseRefs: [Int]? = nil
        var lastModified: Int? = nil
        var footnotes: [UserNotesFootnote]? = nil

        /// Without the NULs a damaged file can hold. SQLite reads text only
        /// up to the first one, so the words after it would be lost. Nil for
        /// a note that held nothing else, which would empty the verse's own.
        var withoutNULs: Imported? {
            var note = self
            note.title?.unicodeScalars.removeAll { $0 == "\0" }
            note.content.unicodeScalars.removeAll { $0 == "\0" }
            return note.libraryEdit.isEmpty && !libraryEdit.isEmpty ? nil : note
        }

        var libraryEdit: LampLibrary.VerseNoteEdit {
            .init(title: title, content: content, verseReferences: verseRefs ?? [],
                  footnotes: (footnotes ?? []).map(LampVerseFootnote.init))
        }
    }

    @concurrent nonisolated func importNotes(
        _ notes: [Imported], into moduleId: String, named name: String, since count: Int
    ) async throws -> Int {
        let entry = try await enter(since: count)
        defer { entry.end() }
        let library = try library
        try await beforeWrite()
        // Dated saves can commit a prefix before an error.
        var saved = false
        defer { if saved { database.personalMarksDidChange() } }
        // A Markdown heading can yield no body after stripping its title.
        // An empty batch edit would delete the note already on that verse.
        let imports = notes.compactMap(\.withoutNULs).filter { !$0.libraryEdit.isEmpty }
        guard !imports.isEmpty else { return 0 }
        let owner = Self.owner(moduleId)
        if !LampExactID.same(owner, LampPersonalModule.notes.id), try await library.editableModule(id: owner) == nil {
            try await database.creatingPersonalModule {
                try await library.createEditableModule(kind: .notes, name: name, id: owner)
            }
        }
        // Only the single-note API can retain the source's time. Keep the
        // final occurrence of each verse so a dated row can't reorder a draft.
        var seen = Set<Int>()
        let final = imports.reversed().filter { seen.insert($0.verseId).inserted }
        var operations: [LampLibrary.VerseNoteOperation] = []
        for note in final.reversed() {
            if let time = note.lastModified {
                // The dated API replaces the entire row, including nil media.
                // Only a VerseNoteEdit can carry stored pictures in the write.
                let media = try await library.verseNotes(reference: note.verseId, moduleID: owner).first?.mediaJSON
                try await library.saveVerseNote(.init(
                    id: LampLibrary.noteID(moduleID: owner, reference: note.verseId),
                    moduleID: owner, reference: note.verseId, title: note.title, content: note.content,
                    verseReferences: note.verseRefs ?? [], footnotes: (note.footnotes ?? []).map(LampVerseFootnote.init),
                    mediaJSON: media,
                    lastModified: Date(timeIntervalSince1970: TimeInterval(time))
                ), preserveLastModified: true)
                saved = true
            } else {
                // Markdown has no picture list. Leave existing pictures alone.
                operations.append(.save(reference: note.verseId, edit: note.libraryEdit))
            }
        }
        try await library.applyVerseNoteOperations(operations, moduleID: owner)
        if !operations.isEmpty { saved = true }
        return imports.count
    }

    @concurrent nonisolated func reset(moduleId: String, since count: Int) async throws {
        let write = try await enter(since: count)
        defer { write.end() }
        try await beforeWrite()
        let owner = Self.owner(moduleId)
        let notes = try await library.verseNotes(moduleID: owner)
        try await applyVerseNoteOperations(notes.map { .delete(reference: $0.reference) }, moduleID: owner)
    }

    @concurrent nonisolated func publish(moduleId: String) async throws {
        try database.requireClaimed(.notes)
        try await beforeWrite()
        await manager.scheduleLibraryPass()
    }

    /// Settled conflicts are dropped as the list is read, but never waited
    /// for: a file being taken in can be waiting for the list. There are none
    /// before notes have moved, which is no failure to read them.
    @concurrent nonisolated func conflicts(
        droppingSettled asked: Bool, since count: Int
    ) async throws -> (moduleId: String, conflicts: [NoteConflict])? {
        do { try database.requireClaimed(.notes) } catch { return nil }
        let sweep = database.personalWrites.sweep(since: count)
        defer { sweep?.end() }
        if asked, sweep != nil { try await beforeWrite() }
        let pending = try await libraryConflicts(sweeping: sweep != nil)
        await afterRead()
        guard var pending else { return nil }
        for index in pending.conflicts.indices { pending.conflicts[index].loadLocation() }
        return pending
    }

    private func libraryConflicts(sweeping: Bool) async throws -> (moduleId: String, conflicts: [NoteConflict])? {
        let library = try library
        var groups: [LampExactID: [NoteConflict]] = [:]
        let held = sweeping ? try await library.sweepStaleSyncConflicts(kind: .note)
            : try await library.pendingSyncConflicts(kind: .note)
        for conflict in held {
            guard case let .note(local, cloud) = try await library.syncConflictCopies(id: conflict.id) else { continue }
            let entry = NoteEntry(local)
            groups[LampExactID(entry.moduleId), default: []].append(NoteConflict(
                id: String(entry.verseId), verseId: entry.verseId, localEntry: entry, cloudEntry: NoteEntry(cloud),
                libraryID: conflict.id, libraryCopies: .note(thisDevice: local, otherDevice: cloud)
            ))
        }
        guard let first = groups.keys.min(), let list = groups[first] else { return nil }
        return (first.string, list.sorted { LampExactID($0.id) < LampExactID($1.id) })
    }

    @concurrent nonisolated func resolve(
        _ conflict: NoteConflict, in moduleId: String, keeping choice: ConflictResolution, since count: Int
    ) async throws -> Bool {
        let write = try await enter(since: count)
        defer { write.end() }
        let library = try library
        try await beforeWrite()
        guard LampExactID.same(conflict.localEntry.moduleId, moduleId) else { return false }
        let owner = Self.owner(moduleId)
        let key = LampLibrary.noteID(moduleID: owner, reference: conflict.verseId)
        let id = conflict.libraryID ?? LampSyncConflict.identifier(kind: .note, itemKey: key)
        let copies = conflict.libraryCopies ?? .note(
            thisDevice: conflict.localEntry.libraryCopy(id: key, owner: owner),
            otherDevice: conflict.cloudEntry.libraryCopy(id: key, owner: owner)
        )
        let chosen = switch choice {
        case .keepLocal: conflict.localEntry
        case .keepCloud: conflict.cloudEntry
        case .keepBoth: ModuleSyncManager.mergedNote(conflict, id: key, moduleId: moduleId)
        }
        let edit = chosen.libraryEdit
        if edit.isEmpty {
            guard try await library.resolveNoteConflictByDeleting(id: id, matching: copies) else { return false }
        } else {
            guard try await library.resolveNoteConflict(id: id, matching: copies, saving: edit) != nil
            else { return false }
        }
        database.personalMarksDidChange()
        // The manager reloads the list even after a stale choice. Only the
        // last successful choice for this module should request publication.
        for pending in try await library.pendingSyncConflicts(kind: .note) {
            if case let .note(local, _) = try await library.syncConflictCopies(id: pending.id),
               LampExactID.same(local.moduleID, owner) { return false }
        }
        return true
    }

    func pictureFolder(moduleId: String, verseId: Int) throws -> URL {
        let library = try library
        let folder = Self.isMyNotes(moduleId)
            ? LampLibrary.noteMediaFolderURL(rootURL: library.rootURL, reference: verseId)
            : LampPortableDevotionalMedia.folderURL(
                rootURL: library.rootURL, scope: .note, ownerID: LampLibrary.noteModuleMediaOwnerID(moduleId)
            )
        guard let folder else { throw CocoaError(.fileWriteInvalidFileName) }
        return folder
    }

    func pictures(_ mediaJson: String?, moduleId: String, verseId: Int) -> NotePictureMap {
        guard let folder = try? pictureFolder(moduleId: moduleId, verseId: verseId) else { return [:] }
        var result: [LampExactID: EditorPicture] = [:]
        for ref in DevotionalMediaReference.list(fromJSON: mediaJson)
        where LampPortableDevotionalMedia.isSafePathComponent(ref.filename) {
            let url = folder.appendingPathComponent(ref.filename)
            if FileManager.default.fileExists(atPath: url.path) {
                result[LampExactID(ref.id)] = EditorPicture(url, mimeType: ref.mimeType)
            }
        }
        return NotePictureMap(result)
    }

    // The files' writers run where the caller can't wait, so they are given
    // the write they are part of.
    func savePicture(
        _ image: UIImage, moduleId: String, verseId: Int, in write: PersonalWriteDoor.Entry
    ) throws -> DevotionalMediaReference {
        try DevotionalMediaStorage.notes.saveImage(image, into: pictureFolder(moduleId: moduleId, verseId: verseId))
    }

    /// A picture that isn't in the library may be in the old folder still.
    /// Without its URL the editor can't insert the link.
    func picturesAfterAdding(
        _ ref: DevotionalMediaReference, to json: String, moduleId: String, verseId: Int, in write: PersonalWriteDoor.Entry
    ) throws -> NotePictureMap {
        try database.requireClaimed(.notes)
        let map = pictures(json, moduleId: moduleId, verseId: verseId)
        guard map[ref.id] == nil else { return map }
        try copyPicturesAcrossClaim(json, moduleId: moduleId, verseId: verseId)
        return pictures(json, moduleId: moduleId, verseId: verseId)
    }

    func movePictures(
        moduleId: String, from: Int, to: Int, mediaJson: String? = nil, in write: PersonalWriteDoor.Entry
    ) throws {
        try database.requireClaimed(.notes)
        guard Self.isMyNotes(moduleId), from != to else { return }
        try copyPicturesAcrossClaim(mediaJson, moduleId: moduleId, verseId: from)
        let source = try pictureFolder(moduleId: moduleId, verseId: from)
        let target = try pictureFolder(moduleId: moduleId, verseId: to)
        let files = FileManager.default
        let pictures: [URL]
        do { pictures = try files.contentsOfDirectory(at: source, includingPropertiesForKeys: nil) }
        catch CocoaError.fileReadNoSuchFile { return }
        // Stage every file, including formats this phone cannot draw. Core
        // removes the original folder only after the chapter save commits.
        try files.createDirectory(at: target, withIntermediateDirectories: true)
        for file in pictures {
            let destination = target.appendingPathComponent(file.lastPathComponent)
            if files.contentsEqual(atPath: file.path, andPath: destination.path) { continue }
            try files.copyItem(at: file, to: destination)
        }
    }

    /// Brings over what an earlier version left in the old folder, its note's
    /// row never saved with it.
    private func copyPicturesAcrossClaim(_ json: String?, moduleId: String, verseId: Int) throws {
        guard let json, json != "[]", LampPortableDevotionalMedia.isSafePathComponent(moduleId) else { return }
        let files = FileManager.default
        let old = NoteMedia.folder(moduleId: moduleId, verseId: verseId, documents: database.documentsURL)
        guard database.mayCopyOldPictures, files.fileExists(atPath: old.path) else { return }
        let folder = try pictureFolder(moduleId: moduleId, verseId: verseId)
        for filename in try LampPortableDevotionalMedia.filenames(in: json) {
            let target = folder.appendingPathComponent(filename)
            let source = old.appendingPathComponent(filename)
            guard database.mayCopyOldPicture(source) else { continue }
            try PersonalConversion.copyMissingPicture(from: source, to: target)
        }
    }
}

private extension LampVerseFootnote {
    init(_ note: UserNotesFootnote) {
        self.init(id: note.id, kind: note.type, content: note.plainText)
    }
}

private extension NoteEntry {
    init(_ note: LampVerseNote) {
        let module = LampExactID.same(note.moduleID, LampPersonalModule.notes.id)
            ? LampSyncLocalDeletion.notesCollectionID : note.moduleID
        self.init(id: note.id, moduleId: module, verseId: note.reference, title: note.title, content: note.content,
                  verseRefs: note.verseReferences, lastModified: Int(note.lastModified.timeIntervalSince1970),
                  footnotes: note.footnotes.map { .init(id: $0.id, content: .text($0.content), type: $0.kind) },
                  mediaJson: note.mediaJSON)
    }

    var libraryEdit: LampLibrary.VerseNoteEdit {
        .init(title: title, content: content, verseReferences: verseRefs ?? [],
              footnotes: (footnotes ?? []).map(LampVerseFootnote.init), mediaJSON: mediaJson)
    }

    /// This note with the words of one moved onto its verse under its own.
    func joined(with moved: NoteSection) -> NoteEntry {
        var moved = moved
        if let title = moved.stored?.ownTitle { moved.content = "\(title)\n\n\(moved.content)" }
        let own = NoteSection.verse(verse, content: content, footnotes: footnotes, mediaJson: mediaJson)
        let both = own.joined(with: moved, goesOn: false)
        let end = max(endVerse, moved.verseEnd ?? 0)
        return NoteEntry(
            id: id, moduleId: moduleId, verseId: verseId, title: titleForEditing, content: both.content,
            verseRefs: end > endVerse ? NoteRange.references(from: verseId, through: end) : verseRefs,
            lastModified: lastModified, footnotes: both.footnotes, mediaJson: both.mediaJson
        )
    }

    func libraryCopy(id: String, owner: String) -> LampVerseNote {
        .init(id: id, moduleID: owner, reference: verseId, title: title, content: content,
              verseReferences: verseRefs ?? [], footnotes: (footnotes ?? []).map(LampVerseFootnote.init),
              mediaJSON: mediaJson, lastModified: Date(timeIntervalSince1970: TimeInterval(lastModified ?? 0)))
    }
}

/// A new map after sync must distinguish a file replaced at the same path.
struct EditorPicture: Hashable {
    let url: URL
    let mimeType: String?
    private let modified: Date?
    private let size: Int?

    var cacheKey: String {
        "\(url.absoluteString)|\(modified?.timeIntervalSinceReferenceDate ?? 0)|\(size ?? -1)"
    }

    init(_ url: URL, mimeType: String? = nil) {
        self.url = url
        self.mimeType = mimeType
        // A URL reused after sync can still cache the previous file's values.
        let values = try? FileManager.default.attributesOfItem(atPath: url.path)
        modified = values?[.modificationDate] as? Date
        size = values?[.size] as? Int
    }
}

/// A library merge may keep two picture IDs with different UTF-8 spellings
/// of the same text. Keep them distinct through lookup and the editor bridge.
struct NotePictureMap: Equatable, ExpressibleByDictionaryLiteral {
    private let files: [LampExactID: EditorPicture]

    init(_ files: [LampExactID: EditorPicture]) { self.files = files }

    init(dictionaryLiteral elements: (String, URL)...) {
        files = Dictionary(uniqueKeysWithValues: elements.map { (LampExactID($0.0), EditorPicture($0.1)) })
    }

    subscript(id: String) -> URL? { files[LampExactID(id)]?.url }
    var isEmpty: Bool { files.isEmpty }

    var cacheKey: String { Data(editorJSON { $0.cacheKey }.utf8).base64EncodedString() }
    var editorJSON: String { editorJSON { $0.url.absoluteString } }

    func editorJSON(address: (EditorPicture) -> String) -> String {
        // A single Swift String dictionary would coalesce equivalent keys.
        let encoder = JSONEncoder()
        let pairs = files.sorted { $0.key < $1.key }.compactMap { key, picture -> String? in
            guard let id = try? encoder.encode(key.string), let value = try? encoder.encode(address(picture))
            else { return nil }
            return String(decoding: id, as: UTF8.self) + ":" + String(decoding: value, as: UTF8.self)
        }
        return "{" + pairs.joined(separator: ",") + "}"
    }
}

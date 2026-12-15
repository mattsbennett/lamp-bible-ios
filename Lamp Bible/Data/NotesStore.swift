import Foundation
import GRDB
import LampCore
import LampModuleKit
import UIKit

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
}

/// Callers name a verse in a module. Only this adapter needs to know
/// which row a panel save or a Markdown import would name.
struct NotesStore {
    let database: ModuleDatabase
    let manager: ModuleSyncManager
    var afterRead: @Sendable () async -> Void = {}
    var beforeWrite: @Sendable () async throws -> Void = {}

    static let shared = NotesStore(database: .shared, manager: .shared)

    private func requireOldStore() throws {
        if database.isClaimed(.notes) { throw ModuleDatabase.PersonalWriteError.claimed(.notes) }
    }

    @concurrent nonisolated func chapter(_ scope: NotesScope, creatingMyNotes: Bool) async throws -> [NoteSection] {
        try requireOldStore()
        if creatingMyNotes { try await manager.ensureDefaultNotesModule() }
        try Task.checkCancellation()
        let start = DispatchTime.now().uptimeNanoseconds
        let entries = try database.getNotesForChapter(
            moduleId: scope.moduleId, book: scope.book, chapter: scope.chapter
        )
        let sections = NotesLoad.sections(entries)
        let ms = Double(DispatchTime.now().uptimeNanoseconds - start) / 1_000_000
        print("[NotesStore] ModuleDatabase chapter read \(String(format: "%.2f", ms)) ms")
        await afterRead()
        return sections
    }

    @concurrent nonisolated func note(moduleId: String, verseId: Int, named id: String?) async throws -> NoteEntry? {
        try requireOldStore()
        let rows = try database.getNotesForVerse(moduleId: moduleId, verseId: verseId)
        await afterRead()
        if let id, let row = rows.first(where: { LampExactID.same($0.id, id) }) { return row }
        return rows.max { ($0.lastModified ?? 0) < ($1.lastModified ?? 0) }
    }

    @concurrent nonisolated func all(moduleId: String) async throws -> [NoteEntry] {
        try requireOldStore()
        let rows = try database.read { db in
            try NoteEntry.filter(Column("module_id") == moduleId)
                .order(Column("book"), Column("chapter"), Column("verse"))
                .fetchAll(db)
        }
        await afterRead()
        return rows
    }

    @concurrent nonisolated func saveChapter(
        _ sections: [NoteSection], base: [NoteSection], in scope: NotesScope
    ) async throws {
        try requireOldStore()
        try await beforeWrite()
        try database.saveChapterNotes(
            convertSectionsToEntries(sections, in: scope),
            base: convertSectionsToEntries(base, in: scope),
            moduleId: scope.moduleId, book: scope.book, chapter: scope.chapter
        )
    }

    private func convertSectionsToEntries(_ sections: [NoteSection], in scope: NotesScope) -> [NoteEntry] {
        var entries: [NoteEntry] = []

        for section in sections {
            let verse: Int
            let endVerse: Int?
            let content = section.content

            if section.isGeneral {
                verse = 0
                endVerse = nil
            } else if let start = section.verseStart {
                verse = start
                if let end = section.verseEnd, end != start {
                    endVerse = end
                } else {
                    endVerse = nil
                }
            } else {
                verse = 0
                endVerse = nil
            }

            let verseId = scope.book * 1000000 + scope.chapter * 1000 + verse

            // Generate stable ID based on module + verse
            let entryId = NoteEntry.panelID(moduleId: scope.moduleId, verseId: verseId)

            let entry = NoteEntry(
                id: entryId,
                moduleId: scope.moduleId,
                verseId: verseId,
                title: section.displayTitle.isEmpty ? nil : section.displayTitle,
                content: content,
                verseRefs: endVerse.map { [$0] },
                lastModified: Int(Date().timeIntervalSince1970),
                footnotes: section.footnotes,
                mediaJson: section.mediaJson
            )
            entries.append(entry)
        }

        return entries
    }

    struct Imported {
        let verseId: Int
        var title: String? = nil
        let content: String
        var verseRefs: [Int]? = nil
        var lastModified: Int? = nil
        var footnotes: [UserNotesFootnote]? = nil
    }

    @concurrent nonisolated func importNotes(
        _ notes: [Imported], into moduleId: String, named name: String
    ) async throws -> Int {
        try requireOldStore()
        try await beforeWrite()
        let module = Module(
            id: moduleId, type: .notes, name: name, filePath: "",
            lastSynced: Int(Date().timeIntervalSince1970), isEditable: true
        )
        try await database.insertModule(module, creation: .ifMissing)
        for note in notes {
            let entry = NoteEntry(
                id: NoteEntry.panelID(moduleId: moduleId, verseId: note.verseId),
                moduleId: moduleId, verseId: note.verseId, title: note.title, content: note.content,
                verseRefs: note.verseRefs, lastModified: note.lastModified, footnotes: note.footnotes
            )
            // NoteEntry supplies a time even when the source had none.
            if note.lastModified != nil {
                try database.saveImportedNoteEntry(entry)
            } else {
                try database.saveNoteEntry(entry)
            }
        }
        return notes.count
    }

    @concurrent nonisolated func reset(moduleId: String) async throws {
        try requireOldStore()
        try await beforeWrite()
        try database.resetPersonalModule(moduleId: moduleId)
    }

    @concurrent nonisolated func publish(moduleId: String) async throws {
        try requireOldStore()
        try await beforeWrite()
        try await manager.exportModule(id: moduleId)
    }

    @concurrent nonisolated func conflicts(
        droppingSettled: Bool
    ) async throws -> (moduleId: String, conflicts: [NoteConflict])? {
        try requireOldStore()
        if droppingSettled { try await beforeWrite() }
        let pending = try manager.oldNoteConflicts(droppingSettled: droppingSettled)
        await afterRead()
        guard var pending else { return nil }
        for index in pending.conflicts.indices { pending.conflicts[index].loadLocation() }
        return pending
    }

    @concurrent nonisolated func resolve(
        _ conflict: NoteConflict, in moduleId: String, keeping choice: ConflictResolution
    ) async throws -> Bool {
        try requireOldStore()
        try await beforeWrite()
        return try manager.resolveOldNoteConflict(conflict, in: moduleId, keeping: choice)
    }

    func pictureFolder(moduleId: String, verseId: Int) -> URL {
        NoteMedia.folder(moduleId: moduleId, verseId: verseId, documents: database.documentsURL)
    }

    func pictures(_ mediaJson: String?, moduleId: String, verseId: Int) -> [String: URL] {
        NoteMedia.map(mediaJson, moduleId: moduleId, verseId: verseId, documents: database.documentsURL)
    }

    func savePicture(_ image: UIImage, moduleId: String, verseId: Int) throws -> DevotionalMediaReference {
        try DevotionalMediaStorage.notes.saveImage(image, into: pictureFolder(moduleId: moduleId, verseId: verseId))
    }

    func movePictures(moduleId: String, from: Int, to: Int) throws {
        try NoteMedia.move(moduleId: moduleId, from: from, to: to, documents: database.documentsURL)
    }
}

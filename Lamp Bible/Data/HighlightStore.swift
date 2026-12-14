import Foundation
import LampModuleKit

/// Read the sets together with their marks in the passage. A set switch
/// then takes effect in the same turn as the tap, even in a plan reading.
/// The old store still assigns a saved mark's ID synchronously.
struct HighlightStore {
    let database: ModuleDatabase
    var afterRead: @Sendable () async -> Void = {}

    struct Passage {
        var sets: [HighlightSet] = []
        var marks: [LampExactID: [Int: [HighlightEntry]]] = [:]
        var themes: [LampExactID: [HighlightTheme]] = [:]
    }

    @concurrent nonisolated func passage(
        translation: String, chapters: [HighlightManager.Chapter]
    ) async throws -> Passage {
        var result = Passage(sets: try database.getHighlightSets(forTranslation: translation))
        for set in result.sets {
            let key = LampExactID(set.id)
            result.themes[key] = try database.getHighlightThemes(setId: set.id)
            var grouped: [Int: [HighlightEntry]] = [:]
            for chapter in chapters {
                let rows = try database.getHighlights(setId: set.id, book: chapter.book, chapter: chapter.chapter)
                for row in rows { grouped[row.ref, default: []].append(row) }
            }
            if !chapters.isEmpty { result.marks[key] = grouped }
        }
        await afterRead()
        return result
    }

    @concurrent nonisolated func marks(setId: String, refs: Set<Int>) async throws -> [Int: [HighlightEntry]] {
        var result: [Int: [HighlightEntry]] = [:]
        for ref in refs { result[ref] = try database.getHighlights(setId: setId, ref: ref) }
        return result
    }

    @concurrent nonisolated func length(translation: String, ref: Int) async throws -> Int {
        guard let verse = try TranslationDatabase.shared.getVerse(translationId: translation, ref: ref)
        else { throw HighlightError.verseNotFound }
        return verse.text.count
    }

    @concurrent nonisolated func set(id: String) async throws -> HighlightSet? {
        try database.getHighlightSet(id: id)
    }

    @concurrent nonisolated func removeSearchHit(id: Int64, setId: String) async throws -> HighlightEntry? {
        guard let entry = try database.getHighlight(id: id), LampExactID.same(entry.setId, setId),
              let set = try database.getHighlightSet(id: entry.setId),
              try database.registry.getModule(id: set.moduleId)?.isEditable == true else { return nil }
        try remove(entry)
        return entry
    }

    @concurrent nonisolated func deleteSet(id: String) async throws -> HighlightSet? {
        guard let set = try database.getHighlightSet(id: id) else { return nil }
        try database.deleteModule(id: set.moduleId)
        return set
    }

    @concurrent nonisolated func makeSet(
        name: String?, description: String?, translationId: String
    ) async throws -> HighlightSet {
        let translation = try? database.isAppDatabase
            ? TranslationDatabase.shared.getTranslation(id: translationId)
            : database.getTranslation(id: translationId)
        let abbreviation = translation?.abbreviation ?? translationId
        let setName = name ?? "My \(abbreviation.uppercased()) Highlights"
        let base = "\(abbreviation.lowercased())-highlights"
        while true {
            let moduleId = try await database.registry.availableID(base: base)
            let now = Int(Date().timeIntervalSince1970)
            let module = Module(
                id: moduleId, type: .highlights, name: setName, description: description,
                filePath: "\(moduleId).lamp", isEditable: true, createdAt: now, updatedAt: now
            )
            // Both devices record the translation's original ID.
            let set = HighlightSet(
                moduleId: moduleId, name: setName, description: description,
                translationId: LampTranslationID.original(translationId), created: now, lastModified: now
            )
            try Task.checkCancellation()
            if try database.createHighlightSet(set, module: module) { return set }
        }
    }

    func saveTheme(_ theme: HighlightTheme) throws {
        try database.saveHighlightTheme(theme)
    }

    func deleteTheme(id: String) throws {
        try database.deleteHighlightTheme(id: id)
    }

    func save(_ entry: HighlightEntry) throws -> HighlightEntry {
        let saved = try database.saveHighlight(entry)
        try database.updateHighlightSetModified(id: entry.setId)
        return saved
    }

    func remove(_ entry: HighlightEntry) throws {
        guard let id = entry.id else { return }
        try database.deleteHighlight(id: id)
        try database.updateHighlightSetModified(id: entry.setId)
    }

    func update(_ entry: HighlightEntry, sc: Int, ec: Int) throws {
        guard let id = entry.id else { return }
        try database.updateHighlight(id: id, sc: sc, ec: ec)
        try database.updateHighlightSetModified(id: entry.setId)
    }

    func remove(setId: String, ref: Int) throws {
        try database.deleteHighlights(setId: setId, ref: ref)
        try database.updateHighlightSetModified(id: setId)
    }
}

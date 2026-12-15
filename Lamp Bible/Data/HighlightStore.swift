import Foundation
import GRDB
import LampModuleKit

/// A set switch must draw its marks in the same turn as the tap.
/// The old store still assigns a saved mark's ID synchronously.
struct HighlightStore {
    let database: ModuleDatabase
    var afterRead: @Sendable () async -> Void = {}

    func sync(moduleID: String, using manager: ModuleSyncManager) async throws {
        if database.isClaimed(.highlights) {
            await manager.scheduleLibraryPass()
        } else {
            try await manager.exportModule(id: moduleID)
        }
    }

    struct Passage {
        var sets: [HighlightSet] = []
        var marks: [LampExactID: [Int: [HighlightEntry]]] = [:]
        var themes: [LampExactID: [HighlightTheme]] = [:]
    }

    @concurrent nonisolated func passage(
        translation: String, chapters: [HighlightManager.Chapter]
    ) async throws -> Passage {
        let result = try database.read { db in
            let sets = try ModuleDatabase.highlightSets(forTranslation: translation, in: db)
            var passage = Passage(sets: sets)
            guard !sets.isEmpty else { return passage }
            let ids = sets.map(\.id)
            if !chapters.isEmpty {
                // An empty set is cached too, so its first edit draws immediately.
                for id in ids { passage.marks[LampExactID(id)] = [:] }
                for chapter in chapters {
                    let rows = try ModuleDatabase.highlights(
                        setIDs: ids, book: chapter.book, chapter: chapter.chapter, in: db
                    )
                    for row in rows {
                        passage.marks[LampExactID(row.setId), default: [:]][row.ref, default: []].append(row)
                    }
                }
            }
            let themes = try HighlightTheme.filter(ids.contains(Column("set_id")))
                .order(Column("style"), Column("color")).fetchAll(db)
            passage.themes = Dictionary(grouping: themes) { LampExactID($0.setId) }
            return passage
        }
        await afterRead()
        return result
    }

    @concurrent nonisolated func marks(setId: String, refs: Set<Int>) async throws -> [Int: [HighlightEntry]] {
        var result: [Int: [HighlightEntry]] = [:]
        for ref in refs { result[ref] = try database.getHighlights(setId: setId, ref: ref) }
        await afterRead()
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
        let translation = try database.isAppDatabase
            ? TranslationDatabase.shared.getTranslation(id: translationId)
            : database.translations.getTranslation(id: translationId)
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

import Foundation
import GRDB
import LampCore
import LampModuleKit
import os

/// A set switch must draw its marks in the same turn as the tap.
/// The old store still assigns a saved mark's ID synchronously.
struct HighlightStore {
    let database: ModuleDatabase
    var willReadSearchMarks: @Sendable () -> Void = {}
    /// Around each read a reader waits for. One that throws fails the read.
    var beforeRead: @Sendable () async throws -> Void = {}
    var afterRead: @Sendable () async -> Void = {}

    var claimed: Bool { database.isClaimed(.highlights) }
    private var library: LampLibrary { database.phone.library }
    private var door: PersonalWriteDoor { database.personalWrites }

    @concurrent func sync(moduleID: String, using manager: ModuleSyncManager) async throws {
        if claimed {
            await manager.scheduleLibraryPass()
        } else {
            try await manager.exportModule(id: moduleID)
        }
    }

    struct Passage {
        var storeName = "ModuleDatabase"
        var sets: [HighlightSet] = []
        var marks: [LampExactID: [Int: [HighlightEntry]]] = [:]
        var themes: [LampExactID: [HighlightTheme]] = [:]
    }

    @concurrent nonisolated func passage(
        translation: String, chapters: [HighlightManager.Chapter]
    ) async throws -> Passage {
        try await beforeRead()
        if claimed {
            let snapshot = try await library.highlightPassage(
                translationID: translation, chapters: chapters.map { ($0.book, $0.chapter) }
            )
            var result = Passage(storeName: "LampLibrary", sets: Self.ordered(snapshot.sets.map(\.set)))
            for group in snapshot.sets {
                let key = LampExactID(group.set.id)
                if !chapters.isEmpty { result.marks[key] = [:] }
                result.themes[key] = group.themes.map(HighlightTheme.init).sorted {
                    ($0.style, $0.color) < ($1.style, $1.color)
                }
            }
            // One edit acts on every copy. Show only the topmost one so a
            // partial erase never splits or moves the same key twice.
            var seen = Set<LampVerseHighlightKey>()
            let visible = snapshot.highlights.reversed().filter { seen.insert($0.key).inserted }
            for mark in visible.reversed() {
                result.marks[LampExactID(mark.setID), default: [:]][mark.reference, default: []].append(HighlightEntry(mark))
            }
            await afterRead()
            return result
        }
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
        try await beforeRead()
        var result: [Int: [HighlightEntry]] = [:]
        if claimed {
            let marks = try await library.verseHighlights(setIDs: [setId], references: refs)
            result = Dictionary(grouping: marks.map(HighlightEntry.init), by: \.ref)
        } else {
            for ref in refs { result[ref] = try database.getHighlights(setId: setId, ref: ref) }
        }
        await afterRead()
        return result
    }

    @concurrent nonisolated func length(translation: String, ref: Int) async throws -> Int {
        guard let verse = try TranslationDatabase.shared.getVerse(translationId: translation, ref: ref)
        else { throw HighlightError.verseNotFound }
        return verse.text.count
    }

    @concurrent nonisolated func set(id: String) async throws -> HighlightSet? {
        if claimed { return try await librarySet(id).map(HighlightSet.init) }
        return try database.getHighlightSet(id: id)
    }

    private func librarySet(_ id: String) async throws -> LampHighlightSet? {
        try await library.highlightSets().first { LampExactID.same($0.id, id) }
    }

    private static func ordered(_ sets: [LampHighlightSet]) -> [HighlightSet] {
        sets.map(HighlightSet.init).sorted { LampExactID($0.name) < LampExactID($1.name) }
    }

    @concurrent func removeSearchHit(_ entry: HighlightEntry, in write: PersonalWriteDoor.Entry) async throws -> Bool {
        if !claimed {
            guard let set = try database.getHighlightSet(id: entry.setId),
                  try database.registry.getModule(id: set.moduleId)?.isEditable == true,
                  let current = try database.getHighlights(setId: entry.setId, ref: entry.ref)
                    .first(where: { $0.key == entry.key }) else { return false }
            if try writeHere(.remove(current), in: write) != nil { return true }
        }
        guard entry.libraryKey != nil else { return false }
        return try await !writeLibrary(.remove(entry), in: write).missedRemoval
    }

    @concurrent func count(setID: String) async throws -> Int {
        if claimed { return try await library.verseHighlights(setIDs: [setID]).count }
        return try database.getHighlightCount(setId: setID)
    }

    @concurrent func themes(setID: String) async throws -> [HighlightTheme] {
        if claimed { return try await library.highlightThemes(setID: setID).map(HighlightTheme.init) }
        return try database.getHighlightThemes(setId: setID)
    }

    struct SearchSource {
        var sets: [HighlightSet] = []
        var marks: [LampExactID: [LampVerseHighlight]] = [:]
        // Core searches known styles. Preserve the stored value for a hit's deletion key.
        var unknownStyles: [Int64: Int] = [:]
        var themes: [HighlightTheme] = []
        var colors: Set<String> = []
        var failed = false
    }

    /// Synchronous callers without a prepared snapshot can still read the
    /// old store until the flip. They must never search its frozen rows.
    func oldSearchSource(includeMarks: Bool = true) throws -> SearchSource {
        guard !claimed else { return SearchSource(failed: true) }
        var source = SearchSource(sets: try database.getAllHighlightSets())
        source.themes = try database.getAllHighlightThemes()
        source.colors = Set(try database.getUniqueHighlightColors())
        guard includeMarks else { return source }
        for set in source.sets {
            try Task.checkCancellation()
            willReadSearchMarks()
            source.marks[LampExactID(set.id)] = try database.getAllHighlights(setId: set.id).compactMap { entry in
                guard let id = entry.id else { return nil }
                if HighlightStyle(rawValue: entry.style) == nil { source.unknownStyles[id] = entry.style }
                return LampVerseHighlight(
                    id: id, setID: set.id, translationID: set.translationId, reference: entry.ref,
                    startOffset: entry.sc, endOffset: entry.ec, style: entry.highlightStyle.core, color: entry.color
                )
            }
        }
        return source
    }

    @concurrent func searchSource(includeMarks: Bool = true) async throws -> SearchSource {
        guard claimed else { return try oldSearchSource(includeMarks: includeMarks) }
        let sets = try await Self.ordered(library.highlightSets())
        var source = SearchSource(sets: sets)
        if includeMarks {
            willReadSearchMarks()
            let marks = try await library.verseHighlights(setIDs: sets.map(\.id))
            source.marks = Dictionary(grouping: marks) { LampExactID($0.setID) }
            source.colors = Set(marks.compactMap(\.color))
        } else {
            source.colors = try await library.highlightColorsInUse()
        }
        for set in sets {
            try Task.checkCancellation()
            source.themes += try await library.highlightThemes(setID: set.id).map(HighlightTheme.init)
        }
        return source
    }

    struct Deletion {
        let set: HighlightSet
        let moduleIDs: [String]

        init(set: HighlightSet, foldedModuleIDs: [String], keepingSetElsewhere: Bool = false) {
            self.set = set
            var seen = Set<LampExactID>()
            // A folded name must not put the unsynced set's own path back in the queue.
            if keepingSetElsewhere { seen.insert(LampExactID(set.moduleId)) }
            moduleIDs = ([set.moduleId] + foldedModuleIDs).filter {
                !$0.isEmpty && seen.insert(LampExactID($0)).inserted
            }
        }
    }

    @concurrent nonisolated func deleteSet(id: String, source: String? = nil, since count: Int) async throws -> Deletion? {
        let write = try await door.entry(since: count)
        defer { write.end() }
        if !claimed {
            do {
                guard let set = try database.getHighlightSet(id: id) else { return nil }
                try database.deleteModule(id: set.moduleId)
                database.personalMarksDidChange()
                let deletion = Deletion(set: set, foldedModuleIDs: [])
                await record(deletion, source: source, in: write)
                return deletion
            } catch ModuleDatabase.PersonalWriteError.claimed(.highlights) {}
        }
        guard let set = try await librarySet(id) else { return nil }
        if let moduleID = set.moduleID, !moduleID.isEmpty {
            // A second live set sharing this name must be resolved by the pass first.
            guard let current = try await owner(of: moduleID), LampExactID.same(current.id, id)
            else { throw ModuleSyncError.moduleNotEditable(moduleID) }
        }
        return try await deleteLibrarySet(set, source: source, in: write)
    }

    /// Even an unsynced set can have folded files to remove.
    private func record(_ deletion: Deletion, source: String?, in write: PersonalWriteDoor.Entry) async {
        for id in deletion.moduleIDs {
            await database.recordRemoval(of: id, type: .highlights, source: source, in: write)
        }
    }

    @concurrent private func deleteLibrarySet(
        _ set: LampHighlightSet, source: String?, in write: PersonalWriteDoor.Entry
    ) async throws -> Deletion {
        // Gather can name a set before it ever syncs. Another device may
        // already have a default with the same ID and marks we never saw.
        let keepingSetElsewhere: Bool
        // Match recordModuleRemoval. A record at a previous source
        // cannot authorize deleting the active library's default.
        if let source, let id = set.moduleID,
           (try? LampSyncFolderLayout.modulePath(kind: .highlights, moduleID: id)) != nil {
            keepingSetElsewhere = try database.syncFileRecords(source: source, type: .highlights, moduleID: id).isEmpty
        } else {
            // A picked archive can also carry a name the sync folder won't accept.
            keepingSetElsewhere = true
        }
        let folded = try await library.deleteHighlightSet(id: set.id, keepingSetElsewhere: keepingSetElsewhere)
        database.personalMarksDidChange()
        // A changed file can now name a different set. The fold row
        // remembers its old path, not who owns that path today.
        var recordedAndUnowned: [String] = []
        for id in folded {
            do {
                // A local fold alone says nothing about a file another
                // phone may have published at this path, nor does a record
                // at another server.
                let path = try LampSyncFolderLayout.modulePath(kind: .highlights, moduleID: id)
                guard let source, try database.syncSources(recording: path).contains(source),
                      try await owner(of: id) == nil else { continue }
                recordedAndUnowned.append(id)
            } catch {
                // Core has committed the deletion. Refuse this disputed
                // or unreadable path without losing the other removals.
                Logger(subsystem: "com.neus.Lamp-Bible", category: "HighlightStore")
                    .warning("Could not verify folded highlight path: \(PhoneLibrary.errorCase(error), privacy: .public)")
            }
        }
        let deletion = Deletion(set: HighlightSet(set), foldedModuleIDs: recordedAndUnowned,
                                keepingSetElsewhere: keepingSetElsewhere)
        await record(deletion, source: source, in: write)
        return deletion
    }

    @concurrent nonisolated func makeSet(
        name: String?, description: String?, translationId: String, forFirstHighlight: Bool = false, since count: Int
    ) async throws -> HighlightSet {
        let write = try await door.entry(since: count)
        defer { write.end() }
        let translation = try database.isAppDatabase
            ? TranslationDatabase.shared.getTranslation(id: translationId)
            : database.translations.getTranslation(id: translationId)
        let abbreviation = translation?.abbreviation ?? translationId
        let title = name?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let automatic = forFirstHighlight && title.isEmpty
        let setName = title.isEmpty
            ? (automatic ? "My \(abbreviation.uppercased()) Highlights" : "\(abbreviation.uppercased()) Highlights")
            : title
        let base = "\(abbreviation.lowercased())-highlights"
        // The old store needs a module immediately. Reserve the
        // unsuffixed name for its automatic first set.
        func legacyName() throws -> String {
            var suffix = automatic ? 1 : 2
            while true {
                try Task.checkCancellation()
                let id = suffix == 1 ? base : "\(base)-\(suffix)"
                if try !database.registry.contains(id: id) { return id }
                suffix += 1
            }
        }
        while !claimed {
            let moduleId = try legacyName()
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
            do {
                if try database.createHighlightSet(set, module: module) { return set }
            } catch ModuleDatabase.PersonalWriteError.claimed(.highlights) { break }
        }
        if automatic {
            let sets = try await library.highlightSets()
            // A menu captured before the first load may have missed a set.
            if let existing = Self.ordered(sets.filter {
                LampTranslationID.sameTranslation($0.translationID, translationId)
            }).first { return existing }
            try Task.checkCancellation()
            return try await HighlightSet(library.ensureDefaultHighlightSet(translationID: translationId))
        }
        // Let the pass mint from the UUID. A local sequence number
        // would give independent choices on two phones the same file.
        try Task.checkCancellation()
        return try await HighlightSet(library.saveHighlightSet(.init(
            name: setName, description: description, translationID: translationId
        )))
    }

    struct Listing {
        let set: HighlightSet
        let module: Module
        let count: Int
        var librarySetID: String? = nil
    }

    @concurrent func listing() async throws -> [Listing] {
        if !claimed {
            return try database.getAllHighlightSets().compactMap { set in
                guard let module = try database.registry.getModule(id: set.moduleId) else { return nil }
                return Listing(set: set, module: module, count: (try? database.getHighlightCount(setId: set.id)) ?? 0)
            }
        }
        let sets = try await Self.ordered(library.highlightSets())
        let counts = try await library.verseHighlights(setIDs: sets.map(\.id)).reduce(into: [LampExactID: Int]()) {
            $0[LampExactID($1.setID), default: 0] += 1
        }
        return sets.map { set in
            let module = Module(id: set.moduleId, type: .highlights, name: set.name, description: set.description,
                                filePath: set.moduleId.isEmpty ? "" : "\(set.moduleId).lamp", isEditable: true,
                                createdAt: set.created, updatedAt: set.lastModified)
            return Listing(set: set, module: module, count: counts[LampExactID(set.id), default: 0],
                           librarySetID: set.id)
        }
    }

    private func owner(of moduleID: String) async throws -> LampHighlightSet? {
        guard !moduleID.isEmpty else { return nil }
        let matches = try await library.highlightSets().filter { LampExactID.same($0.moduleID, moduleID) }
        // The pass must settle a disputed publication name before it can identify a single set.
        guard matches.count <= 1 else { throw ModuleSyncError.moduleNotEditable(moduleID) }
        return matches.first
    }

    @concurrent func existingName(moduleID: String) async throws -> String? {
        guard claimed else { return nil }
        return try await owner(of: moduleID)?.name
    }

    @concurrent func rename(_ module: Module, librarySetID: String? = nil, since count: Int) async throws {
        let write = try await door.entry(since: count)
        defer { write.end() }
        if !claimed {
            do {
                try database.saveModule(module)
                try database.renameHighlightSets(forModule: module.id, name: module.name, description: module.description)
                return
            } catch ModuleDatabase.PersonalWriteError.claimed(.highlights) {}
        }
        let target: LampHighlightSet?
        if let librarySetID {
            target = try await librarySet(librarySetID)
        } else {
            // An old-store row can still be open when the claim lands.
            target = try await owner(of: module.id)
        }
        guard let set = target else { throw ModuleSyncError.moduleNotFound(librarySetID ?? module.id) }
        try await library.saveHighlightSet(.init(id: set.id, name: module.name, description: module.description,
                                                translationID: set.translationID))
    }

    @concurrent func deleteModule(id: String, source: String?, since count: Int) async throws {
        let write = try await door.entry(since: count)
        defer { write.end() }
        if !claimed {
            do {
                try database.deleteModule(id: id)
                database.personalMarksDidChange()
                await database.recordRemoval(of: id, type: .highlights, source: source, in: write)
                return
            } catch ModuleDatabase.PersonalWriteError.claimed(.highlights) {}
        }
        guard let set = try await owner(of: id) else { throw ModuleSyncError.moduleNotFound(id) }
        _ = try await deleteLibrarySet(set, source: source, in: write)
    }

    /// Inside the import's own write.
    @concurrent func importFile(_ url: URL, unpacked: URL, moduleID: String) async throws {
        // Reuse the inspected database. On an older export the picked
        // filename supplies the module ID for core's default-set rule.
        var configuration = Configuration()
        configuration.readonly = true
        let queue = try DatabaseQueue(path: unpacked.path, configuration: configuration)
        let id = try await queue.read { db -> String? in
            let compact = try db.tableExists("highlight_meta")
            let sql = compact ? "SELECT id, translation_id FROM highlight_meta LIMIT 1"
                              : "SELECT id, translation_id FROM highlight_sets LIMIT 2"
            let rows = try Row.fetchAll(db, sql: sql)
            // A multi-set archive has no single owner for the picked path.
            guard rows.count == 1, let id: String = rows[0]["id"],
                  let translation: String = rows[0]["translation_id"] else { return nil }
            return LampExactID.same(id, moduleID)
                ? LampLibrary.canonicalHighlightSetID(id, translationID: translation) : id
        }
        let free = try !database.registry.contains(id: moduleID)
        _ = try await library.importPersonalStudyData(from: url, forSync: false, expectedKind: .highlights)
        defer { database.personalMarksDidChange() }
        guard free, let id else { return }
        let sets = try await library.highlightSets()
        guard !sets.contains(where: { LampExactID.same($0.moduleID, moduleID) }),
              sets.contains(where: { LampExactID.same($0.id, id) && $0.moduleID == nil }) else { return }
        try await library.recordHighlightSetModuleID(moduleID, forSet: id)
    }

    enum Edit {
        case add(HighlightEntry)
        case remove(HighlightEntry)
        case move(HighlightEntry, Int, Int)
        case clear(String, Int)
        case theme(HighlightTheme, removing: Bool)

        func inSet(_ id: String) -> Self {
            guard !LampExactID.same(id, setID) else { return self }
            switch self {
            case .add(var entry):
                entry.setId = id
                return .add(entry)
            case .remove(var entry):
                entry.setId = id
                return .remove(entry)
            case .move(var entry, let start, let end):
                entry.setId = id
                return .move(entry, start, end)
            case .clear(_, let ref):
                return .clear(id, ref)
            case .theme(var theme, let removing):
                theme.setId = id
                return .theme(theme, removing: removing)
            }
        }

        var setID: String {
            switch self {
            case .add(let entry), .remove(let entry), .move(let entry, _, _): entry.setId
            case .clear(let id, _): id
            case .theme(let theme, _): theme.setId
            }
        }
    }

    /// nil hands the edit to the library FIFO. Only a refusal of the
    /// edit itself can do this. Once committed, the flip includes it.
    struct Written {
        var saved: HighlightEntry?
        var missedRemoval = false
    }

    func writeHere(_ edit: Edit, in write: PersonalWriteDoor.Entry) throws -> Written? {
        guard !claimed else { return nil }
        var result = Written()
        do {
            switch edit {
            case .add(let entry): result.saved = try database.saveHighlight(entry)
            case .remove(let entry):
                if let id = entry.id { try database.deleteHighlight(id: id) }
            case .move(let entry, let sc, let ec):
                if let id = entry.id { try database.updateHighlight(id: id, sc: sc, ec: ec) }
            case .clear(let id, let ref): try database.deleteHighlights(setId: id, ref: ref)
            case .theme(let theme, let removing):
                if removing { try database.deleteHighlightTheme(id: theme.id) }
                else { try database.saveHighlightTheme(theme) }
                return result
            }
        } catch ModuleDatabase.PersonalWriteError.claimed(.highlights) { return nil }
        defer { database.personalMarksDidChange() }
        do { try database.updateHighlightSetModified(id: edit.setID) }
        catch ModuleDatabase.PersonalWriteError.claimed(.highlights) {}
        return result
    }

    /// An edit that waited at the door may name a mark by the number it was
    /// drawn with, before the one ahead of it was saved.
    @concurrent func writeHereAfterWaiting(_ edit: Edit, in write: PersonalWriteDoor.Entry) async throws -> Written? {
        guard !claimed else { return nil }
        func saved(_ entry: HighlightEntry) throws -> HighlightEntry {
            guard let id = entry.id, id < 0 else { return entry }
            return try database.getHighlights(setId: entry.setId, ref: entry.ref).first { $0.key == entry.key } ?? entry
        }
        switch edit {
        case .remove(let entry): return try writeHere(.remove(saved(entry)), in: write)
        case .move(let entry, let sc, let ec): return try writeHere(.move(saved(entry), sc, ec), in: write)
        case .add(var entry):
            entry.id = nil
            return try writeHere(.add(entry), in: write)
        case .clear, .theme: return try writeHere(edit, in: write)
        }
    }

    @discardableResult
    @concurrent func writeLibrary(_ edit: Edit, in write: PersonalWriteDoor.Entry) async throws -> Written {
        var result = Written()
        switch edit {
        case .add(let entry):
            guard let key = entry.libraryKey else { throw HighlightError.highlightNotFound }
            let rows = try await library.verseHighlights(setIDs: [key.setID], references: [key.reference])
            if let existing = rows.first(where: { $0.key == key }) {
                return Written(saved: HighlightEntry(existing))
            }
            let saved = try await library.saveVerseHighlight(inExistingSet: key)
            result.saved = HighlightEntry(saved)
        case .remove(let entry):
            guard let key = entry.libraryKey else { return Written() }
            guard try await library.deleteVerseHighlight(key: key) else { return Written(missedRemoval: true) }
        case .move(var entry, let sc, let ec):
            guard entry.sc != sc || entry.ec != ec else { return Written() }
            guard let source = entry.libraryKey else { throw HighlightError.highlightNotFound }
            entry.sc = sc
            entry.ec = ec
            guard let destination = entry.libraryKey,
                  try await library.moveVerseHighlight(from: source, to: destination)
            else { throw HighlightError.highlightNotFound }
        case .clear(let id, let ref):
            try await library.deleteVerseHighlights(setID: id, reference: ref)
        case .theme(let theme, let removing):
            if removing {
                try await library.deleteHighlightTheme(
                    setID: theme.setId, color: theme.color, style: theme.highlightStyle.core
                )
            } else {
                try await library.saveHighlightTheme(.init(
                    setID: theme.setId, color: theme.color, style: theme.highlightStyle.core,
                    name: theme.name, description: theme.themeDescription
                ))
            }
            return result
        }
        database.personalMarksDidChange()
        return result
    }
}

extension HighlightEntry {
    var key: LampExactID { LampExactID(ModuleDatabase.ledgerKey(self)) }

    // An old search hit can outlive the claim. Never substitute the display
    // style for an unknown stored style when identifying a library row.
    var libraryKey: LampVerseHighlightKey? {
        guard let style = LampHighlightStyle(rawValue: style) else { return nil }
        return .init(setID: setId, reference: ref, startOffset: sc, endOffset: ec, style: style, color: color)
    }

    init(_ mark: LampVerseHighlight) {
        self.init(id: mark.id, setId: mark.setID, ref: mark.reference, sc: mark.startOffset,
                  ec: mark.endOffset, style: HighlightStyle(mark.style))
        color = mark.color
    }
}

private extension HighlightSet {
    init(_ set: LampHighlightSet) {
        self.init(id: set.id, moduleId: set.moduleID ?? "", name: set.name, description: set.description,
                  translationId: set.translationID, created: Int(set.created.timeIntervalSince1970),
                  lastModified: Int(set.lastModified.timeIntervalSince1970))
    }
}

private extension HighlightTheme {
    init(_ theme: LampHighlightTheme) {
        self.init(setId: theme.setID, color: theme.color, style: theme.style.rawValue,
                  name: theme.name, description: theme.description)
    }
}

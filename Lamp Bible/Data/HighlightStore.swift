import Foundation
import GRDB
import LampCore
import LampModuleKit
import os

/// Highlights in the library. Until they have moved there, what only shows
/// them shows none, and everything else throws `KindNotReady`. Nothing here
/// asks the old store.
struct HighlightStore {
    let database: ModuleDatabase
    var willReadSearchMarks: @Sendable () -> Void = {}
    /// Around each read a reader waits for. One that throws fails the read.
    var beforeRead: @Sendable () async throws -> Void = {}
    /// Between finding the set to delete and deleting it.
    var beforeDeletion: @Sendable () async throws -> Void = {}
    var afterRead: @Sendable () async -> Void = {}

    /// Every call to the library comes this way, so none reaches one that
    /// highlights haven't moved to.
    private var library: LampLibrary {
        get throws {
            try database.requireClaimed(.highlights)
            return database.phone.library
        }
    }

    /// What a read that only shows highlights has of a kind that isn't ready.
    /// It hasn't failed: a retry would find the same.
    private func orNothing<T>(_ nothing: T, _ read: () async throws -> T) async throws -> T {
        do { return try await read() } catch is ModuleDatabase.KindNotReady { return nothing }
    }

    private var door: PersonalWriteDoor { database.personalWrites }

    /// The way in for a save that can wait.
    private func enter(since count: Int) async throws -> PersonalWriteDoor.Entry {
        try database.requireClaimed(.highlights)
        return try await door.entry(since: count)
    }

    struct Passage {
        var sets: [HighlightSet] = []
        var marks: [LampExactID: [Int: [HighlightEntry]]] = [:]
        var themes: [LampExactID: [HighlightTheme]] = [:]
    }

    @concurrent nonisolated func passage(
        translation: String, chapters: [HighlightManager.Chapter]
    ) async throws -> Passage {
        try await beforeRead()
        let result = try await orNothing(Passage()) {
            let snapshot = try await library.highlightPassage(
                translationID: translation, chapters: chapters.map { ($0.book, $0.chapter) }
            )
            var result = Passage(sets: Self.ordered(snapshot.sets.map(\.set)))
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
            return result
        }
        await afterRead()
        return result
    }

    @concurrent nonisolated func marks(setId: String, refs: Set<Int>) async throws -> [Int: [HighlightEntry]] {
        try await beforeRead()
        let marks = try await library.verseHighlights(setIDs: [setId], references: refs)
        await afterRead()
        return Dictionary(grouping: marks.map(HighlightEntry.init), by: \.ref)
    }

    @concurrent nonisolated func length(translation: String, ref: Int) async throws -> Int {
        guard let verse = try TranslationDatabase.shared.getVerse(translationId: translation, ref: ref)
        else { throw HighlightError.verseNotFound }
        return verse.text.count
    }

    @concurrent nonisolated func set(id: String) async throws -> HighlightSet? {
        try await librarySet(id).map(HighlightSet.init)
    }

    private func librarySet(_ id: String) async throws -> LampHighlightSet? {
        try await library.highlightSets().first { LampExactID.same($0.id, id) }
    }

    private static func ordered(_ sets: [LampHighlightSet]) -> [HighlightSet] {
        sets.map(HighlightSet.init).sorted { LampExactID($0.name) < LampExactID($1.name) }
    }

    @concurrent func removeSearchHit(_ entry: HighlightEntry, in write: PersonalWriteDoor.Entry) async throws -> Bool {
        guard entry.libraryKey != nil else { return false }
        return try await !writeLibrary(.remove(entry), in: write).missedOld
    }

    @concurrent func count(setID: String) async throws -> Int {
        try await library.verseHighlights(setIDs: [setID]).count
    }

    @concurrent func themes(setID: String) async throws -> [HighlightTheme] {
        try await library.highlightThemes(setID: setID).map(HighlightTheme.init)
    }

    struct SearchSource {
        var sets: [HighlightSet] = []
        var marks: [LampExactID: [LampVerseHighlight]] = [:]
        var themes: [HighlightTheme] = []
        var colors: Set<String> = []
        var failed = false
    }

    /// For a search given no source, which can't wait for the library: of a
    /// kind that isn't ready there is nothing to miss, and otherwise it says
    /// it left highlights out.
    var unpreparedSource: SearchSource {
        SearchSource(failed: (try? database.requireClaimed(.highlights)) != nil)
    }

    @concurrent func searchSource(includeMarks: Bool = true) async throws -> SearchSource {
        try await orNothing(SearchSource()) {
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
        let write = try await enter(since: count)
        defer { write.end() }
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
    ) async throws -> Deletion? {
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
        try await beforeDeletion()
        // Folded into another as it was being deleted, it is left alone. Its
        // file isn't this device's to remove.
        guard let folded = try await library.deleteHighlightSetUnlessFolded(
            id: set.id, keepingSetElsewhere: keepingSetElsewhere
        ) else { return nil }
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
        let write = try await enter(since: count)
        defer { write.end() }
        let translation = try database.isAppDatabase
            ? TranslationDatabase.shared.getTranslation(id: translationId)
            : database.translations.getTranslation(id: translationId)
        let abbreviation = translation?.abbreviation ?? translationId
        let title = name?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        if forFirstHighlight && title.isEmpty {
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
            name: title.isEmpty ? "\(abbreviation.uppercased()) Highlights" : title,
            description: description, translationID: translationId
        )))
    }

    struct Listing {
        let set: HighlightSet
        let module: Module
        let count: Int
        let librarySetID: String
    }

    @concurrent func listing() async throws -> [Listing] {
        try await orNothing([]) {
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
    }

    private func owner(of moduleID: String) async throws -> LampHighlightSet? {
        guard !moduleID.isEmpty else { return nil }
        let matches = try await library.highlightSets().filter { LampExactID.same($0.moduleID, moduleID) }
        // The pass must settle a disputed publication name before it can identify a single set.
        guard matches.count <= 1 else { throw ModuleSyncError.moduleNotEditable(moduleID) }
        return matches.first
    }

    @concurrent func existingName(moduleID: String) async throws -> String? {
        try await orNothing(nil) { try await owner(of: moduleID)?.name }
    }

    @concurrent func rename(_ module: Module, librarySetID: String? = nil, since count: Int) async throws {
        let write = try await enter(since: count)
        defer { write.end() }
        let target: LampHighlightSet?
        if let librarySetID {
            target = try await librarySet(librarySetID)
        } else {
            target = try await owner(of: module.id)
        }
        guard let set = target else { throw ModuleSyncError.moduleNotFound(librarySetID ?? module.id) }
        try await library.saveHighlightSet(.init(id: set.id, name: module.name, description: module.description,
                                                translationID: set.translationID))
    }

    @concurrent func deleteModule(id: String, source: String?, since count: Int) async throws {
        let write = try await enter(since: count)
        defer { write.end() }
        guard let set = try await owner(of: id) else { throw ModuleSyncError.moduleNotFound(id) }
        guard try await deleteLibrarySet(set, source: source, in: write) != nil else {
            throw ModuleSyncError.moduleNotFound(id)
        }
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
        /// Marks in place of others in the same set: a new colour over words,
        /// saved whether or not what it covers is still there, or what is
        /// left of a mark cut in two, which needs the mark.
        case replace([HighlightEntry], with: [HighlightEntry], requiringOld: Bool)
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
            case .replace(let old, let new, let requiringOld):
                func moved(_ entry: HighlightEntry) -> HighlightEntry {
                    var entry = entry
                    entry.setId = id
                    return entry
                }
                return .replace(old.map(moved), with: new.map(moved), requiringOld: requiringOld)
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
            case .replace(let old, let new, _): (new.first ?? old.first)?.setId ?? ""
            case .clear(let id, _): id
            case .theme(let theme, _): theme.setId
            }
        }
    }

    struct Written {
        /// The mark to be changed isn't there, so nothing was.
        var missedOld = false
    }

    @discardableResult
    @concurrent func writeLibrary(_ edit: Edit, in write: PersonalWriteDoor.Entry) async throws -> Written {
        var result = Written()
        switch edit {
        case .add(let entry):
            guard let key = entry.libraryKey else { throw HighlightError.highlightNotFound }
            try await library.replaceVerseHighlights([], with: [key], requiringOld: false)
        case .remove(let entry):
            guard let key = entry.libraryKey else { return Written() }
            guard try await library.deleteVerseHighlight(key: key) else { return Written(missedOld: true) }
        case .move(var entry, let sc, let ec):
            guard entry.sc != sc || entry.ec != ec else { return Written() }
            guard let source = entry.libraryKey else { throw HighlightError.highlightNotFound }
            entry.sc = sc
            entry.ec = ec
            guard let destination = entry.libraryKey,
                  try await library.moveVerseHighlight(from: source, to: destination)
            else { throw HighlightError.highlightNotFound }
        case .replace(let old, let new, let requiringOld):
            let made = new.compactMap(\.libraryKey)
            guard made.count == new.count else { throw HighlightError.highlightNotFound }
            guard try await library.replaceVerseHighlights(
                old.compactMap(\.libraryKey), with: made, requiringOld: requiringOld
            ) else { return Written(missedOld: true) }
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

    // Never substitute the display style for an unknown one when identifying
    // a row: it would name another mark.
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

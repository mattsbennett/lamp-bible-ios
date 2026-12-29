//
//  ModuleManagerView.swift
//  Lamp Bible
//
//  Created by Claude on 2024-12-30.
//

import SwiftUI
import GRDB
import UniformTypeIdentifiers
import LampModuleKit
import LampCore

// MARK: - Module Source

enum ModuleSource: String, CaseIterable {
    case all = "All"
    case bundled = "Built In"
    case user = "User"

    /// The segment's name: "Yours" for what you added or made.
    var title: String {
        switch self {
        case .all: "All"
        case .bundled: "Built In"
        case .user: "Yours"
        }
    }
}

// MARK: - Commentary Series Group

struct CommentarySeriesGroup: Identifiable {
    let id: String  // series ID
    let series: CommentarySeries?  // Full series metadata (for bundled with new schema)
    let seriesFull: String         // Series name for legacy/fallback
    let seriesAbbrev: String?
    let books: [CommentaryBook]
    let isBundled: Bool
    let bookNamesByNumber: [Int: String]

    var bookCount: Int { books.count }

    var displayName: String { series?.name ?? seriesFull }

    var abbreviation: String? { series?.abbreviation ?? seriesAbbrev }

    var publisher: String? { series?.publisher }

    var editor: String? { series?.editor }

    func bookName(for book: CommentaryBook) -> String {
        bookNamesByNumber[book.bookNumber] ?? "Unknown"
    }

    func deletion(for book: CommentaryBook, since count: Int) -> ModuleDeletion {
        ModuleDeletion(type: .commentary, moduleID: book.moduleId,
                       name: book.title ?? bookNamesByNumber[book.bookNumber] ?? displayName, since: count)
    }

    var bookNames: String {
        books.prefix(3).compactMap { bookNamesByNumber[$0.bookNumber] }.joined(separator: ", ")
            + (books.count > 3 ? "..." : "")
    }

    var shareRequests: [ModuleSharing.Request] {
        guard !isBundled else { return [] }
        var counts: [LampExactID: Int] = [:]
        for book in books { counts[LampExactID(book.moduleId), default: 0] += 1 }
        return ModuleSharing.Request.distinct(books.map { book in
            // A file holding several volumes is named as the series, as the
            // volume's own Share names it.
            let volumes = counts[LampExactID(book.moduleId), default: 0]
            return .init(moduleID: book.moduleId, type: .commentary,
                         name: volumes > 1 ? displayName : book.title ?? bookNamesByNumber[book.bookNumber] ?? book.moduleId)
        })
    }

    /// Initialize with full series metadata (new schema)
    init(id: String, series: CommentarySeries, books: [CommentaryBook], isBundled: Bool, bookNamesByNumber: [Int: String]) {
        self.id = id
        self.series = series
        self.seriesFull = series.name
        self.seriesAbbrev = series.abbreviation
        self.books = books
        self.bookNamesByNumber = bookNamesByNumber
        self.isBundled = isBundled
    }

    /// Initialize with legacy schema (series_full from books)
    init(
        id: String, seriesFull: String, seriesAbbrev: String?, books: [CommentaryBook],
        isBundled: Bool, bookNamesByNumber: [Int: String]
    ) {
        self.id = id
        self.series = nil
        self.seriesFull = seriesFull
        self.seriesAbbrev = seriesAbbrev
        self.books = books
        self.bookNamesByNumber = bookNamesByNumber
        self.isBundled = isBundled
    }
}

// MARK: - Dictionary Series Group

struct DictionarySeriesGroup: Identifiable {
    let id: String  // series name (e.g., "Greek", "Hebrew")
    let seriesName: String
    let modules: [DisplayModule]

    var moduleCount: Int { modules.count }

    var displayName: String { seriesName }

    var shareRequests: [ModuleSharing.Request] {
        ModuleSharing.Request.distinct(modules.compactMap { module in
            guard !module.isBundled else { return nil }
            return .init(moduleID: module.id, type: .dictionary, name: module.name)
        })
    }

    var moduleNames: String {
        modules.map { $0.name }.joined(separator: ", ")
    }
}

// MARK: - Highlight Set Display

struct HighlightSetDisplay: Identifiable {
    let id: String
    let set: HighlightSet
    let module: Module
    let translationName: String
    let highlightCount: Int
    var librarySetID: String? = nil
}

// MARK: - Display Module (unified wrapper for bundled and user modules)

struct DisplayModule: Identifiable {
    let id: String
    let name: String
    let type: ModuleType
    let source: ModuleSource
    let description: String?
    let version: String?
    let isEditable: Bool
    let entryCount: Int?
    let series: String?  // For grouping (e.g., "Greek", "Hebrew" for dictionaries)
    /// A translation whose words carry Strong's numbers, badged as such.
    var isStrongsTagged = false
    var hasDictionaryArticles = false
    var heldItemsCaption: String?

    @concurrent static func heldWritingCaption(for module: Module, in database: ModuleDatabase) async -> String? {
        guard module.type == .devotional, module.isEditable, database.isClaimed(.devotional),
              !LampExactID.same(module.id, WritingCollection.id),
              let held = try? await database.phone.library.itemsHeldElsewhere(moduleID: module.id) else { return nil }
        let count = held.count { $0.kind == .devotional && LampExactID.same($0.holder.moduleID, LampPersonalModule.writing.id) }
        guard count > 0 else { return nil }
        return count == 1 ? "1 writing stayed in My Writing" : "\(count) writings stayed in My Writing"
    }

    @concurrent static func heldNotesCaption(for module: Module, in database: ModuleDatabase) async -> String? {
        guard module.type == .notes, module.isEditable, database.isClaimed(.notes),
              !LampExactID.same(module.id, LampSyncLocalDeletion.notesCollectionID),
              let held = try? await database.phone.library.itemsHeldElsewhere(moduleID: module.id),
              !held.isEmpty else { return nil }
        return held.count == 1 ? "1 note stayed in My Notes" : "\(held.count) notes stayed in My Notes"
    }

    var exactID: LampExactID { LampExactID(id) }

    // Reference to underlying user module (nil for bundled)
    let userModule: Module?

    init(lexicon: BundledModuleDatabase.Lexicon, entryCount: Int) {
        let strongs = lexicon.lexiconKey == "strongs"
        self.init(
            id: strongs ? lexicon.searchId : lexicon.moduleId,
            name: lexicon.name,
            type: .dictionary,
            description: strongs ? "Strong's Concordance \(lexicon.language.capitalized) definitions" : lexicon.description,
            entryCount: entryCount,
            series: strongs ? "Strong's Concordance" : nil
        )
    }

    init(translation: TranslationModule, database: TranslationDatabase) {
        let count = try? database.getTotalVerseCount(translationId: translation.id)
        let id = "translation-\(translation.id)"
        if (try? database.isTranslationBundled(id: translation.id)) ?? translation.isBundled {
            self.init(id: id, name: translation.name, type: .translation,
                      description: translation.translationDescription?.isEmpty == false ? translation.translationDescription : nil,
                      version: translation.abbreviation, entryCount: count ?? 0)
        } else {
            let module = Module(id: id, type: .translation, name: translation.name,
                                description: translation.translationDescription, version: translation.abbreviation,
                                filePath: "\(translation.id).lamp", isEditable: false)
            self.init(from: module, entryCount: count ?? 0)
        }
        isStrongsTagged = translation.features?.strongs == true
    }

    /// Create from a user module
    init(from module: Module, entryCount: Int? = nil, series: String? = nil) {
        self.id = module.id
        self.name = module.name
        self.type = module.type
        self.source = .user
        self.description = module.description
        self.version = module.version
        self.isEditable = module.isEditable
        self.entryCount = entryCount
        // Use provided series, or fall back to module's seriesFull field
        self.series = series ?? module.seriesFull
        self.userModule = module
    }

    /// Create a bundled module representation
    init(
        id: String,
        name: String,
        type: ModuleType,
        description: String?,
        version: String? = nil,
        entryCount: Int? = nil,
        series: String? = nil
    ) {
        self.id = id
        self.name = name
        self.type = type
        self.source = .bundled
        self.description = description
        self.version = version
        self.isEditable = false
        self.entryCount = entryCount
        self.series = series
        self.userModule = nil
    }

    var isBundled: Bool {
        source == .bundled
    }

    /// A leading mark in the translation ID can join the list prefix's
    /// hyphen into one Character. Remove only the prefix's bytes.
    static func translationID(from displayID: String, type: ModuleType) -> String? {
        guard type == .translation else { return nil }
        return LampPath.removingPrefix("translation-", from: displayID)
    }

    /// The default notes or writings module: the one file every note or
    /// every writing syncs in. It resets rather than deletes, so each entry
    /// goes as its own deletion and no device takes the whole collection.
    var isDefaultCollection: Bool {
        (type == .notes && LampExactID.same(id, LampSyncLocalDeletion.notesCollectionID))
            || (type == .devotional && LampExactID.same(id, WritingCollection.id))
    }

    func deletion(since count: Int) -> ModuleDeletion? {
        // Plans and quizzes are deleted through their own rows, never as a module.
        guard !isBundled, !isDefaultCollection, userModule != nil, type != .quiz, type != .plan else { return nil }
        return ModuleDeletion(type: type, moduleID: ModuleInfo.moduleID(of: self), name: name, since: count)
    }
}

// MARK: - Module list and selection

/// A group has its own identity even when it shares a file with another
/// group. Share and Delete each resolve those rows to distinct targets.
enum ModuleListRow: Identifiable {
    case module(DisplayModule)
    case highlight(HighlightSetDisplay)
    case dictionaries(DictionarySeriesGroup)
    case commentaries(CommentarySeriesGroup)
    case plan(Plan, isBundled: Bool)
    case quiz(QuizModule, isBundled: Bool)

    enum ID: Hashable {
        case module(ModuleType, LampExactID, bundled: Bool)
        case highlight(LampExactID)
        case dictionaries(LampExactID)
        case commentaries(LampExactID, legacy: Bool)
        case plan(LampExactID, bundled: Bool)
        case quiz(LampExactID, bundled: Bool)
    }

    var id: ID {
        switch self {
        case .module(let module): .module(module.type, LampExactID(module.id), bundled: module.isBundled)
        case .highlight(let set): .highlight(LampExactID(set.id))
        case .dictionaries(let group): .dictionaries(LampExactID(group.id))
        case .commentaries(let group): .commentaries(LampExactID(group.id), legacy: group.series == nil)
        case .plan(let plan, let bundled): .plan(LampExactID(plan.id), bundled: bundled)
        case .quiz(let quiz, let bundled): .quiz(LampExactID(quiz.id), bundled: bundled)
        }
    }

    var name: String {
        switch self {
        case .module(let module): module.name
        case .highlight(let set): set.set.name
        case .dictionaries(let group): group.displayName
        case .commentaries(let group): group.displayName
        case .plan(let plan, _): plan.name
        case .quiz(let quiz, _): quiz.name
        }
    }

    var isSelectable: Bool { !shareRequests.isEmpty || !deletions(since: 0).isEmpty }

    /// `count` is the one of the list the row is in.
    func deletions(since count: Int) -> [ModuleDeletion] {
        switch self {
        case .module(let module):
            return module.deletion(since: count).map { [$0] } ?? []
        case .highlight(let set):
            return [.init(type: .highlights, moduleID: set.module.id, name: set.set.name,
                          librarySetID: set.librarySetID, since: count)]
        case .dictionaries(let group):
            return group.modules.compactMap { $0.deletion(since: count) }
        case .commentaries(let group):
            return group.isBundled ? [] : group.books.map { group.deletion(for: $0, since: count) }
        case .plan(let plan, let bundled):
            return bundled ? [] : [.init(type: .plan, moduleID: plan.id, name: plan.name, since: count)]
        case .quiz(let quiz, let bundled):
            guard !bundled else { return [] }
            return [.init(type: .quiz, moduleID: quiz.id, name: quiz.name, since: count)]
        }
    }

    var shareRequests: [ModuleSharing.Request] {
        func single(_ id: String, _ type: ModuleType, _ name: String, bundled: Bool) -> [ModuleSharing.Request] {
            guard !bundled, ModuleSharing.canShare(type) else { return [] }
            return [.init(moduleID: id, type: type, name: name)]
        }

        switch self {
        case .module(let module):
            return single(ModuleInfo.moduleID(of: module), module.type, module.name, bundled: module.isBundled)
        case .highlight:
            return []
        case .dictionaries(let group):
            return group.shareRequests
        case .commentaries(let group):
            return group.shareRequests
        case .plan(let plan, let bundled):
            return single(plan.id, .plan, plan.name, bundled: bundled)
        case .quiz(let quiz, let bundled):
            return single(quiz.id, .quiz, quiz.name, bundled: bundled)
        }
    }
}

struct ModuleListSection {
    let title: String
    let rows: [ModuleListRow]
}

struct ModuleLibrarySnapshot {
    var modules: [DisplayModule] = []
    var commentarySeriesGroups: [CommentarySeriesGroup] = []
    var commentaryLoadFailed = false
    var dictionarySeriesGroups: [DictionarySeriesGroup] = []
    var highlightSets: [HighlightSetDisplay] = []
    var bundledPlans: [Plan] = []
    var userPlans: [Plan] = []
    var bundledQuizzes: [QuizModule] = []
    var userQuizzes: [QuizModule] = []
    var missing: [String: MissingModule] = [:]
    /// What this device had ended before it was read. What is chosen from it
    /// keeps this from then on, since the list is read again behind a sheet
    /// or a question.
    var since = 0

    /// The list and the outgoing batch walk the same sections in the same order.
    func sections(type: ModuleType? = nil, source: ModuleSource = .all) -> [ModuleListSection] {
        func includes(_ kind: ModuleType) -> Bool { type == nil || type == kind }
        func matches(_ bundled: Bool) -> Bool { source == .all || source == (bundled ? .bundled : .user) }

        let grouped = Set(dictionarySeriesGroups.flatMap { $0.modules.map { ModuleListRow.module($0).id } })
        let visible = modules.filter {
            includes($0.type) && matches($0.isBundled)
                && ($0.type != .dictionary || !grouped.contains(ModuleListRow.module($0).id))
        }
        func installed(_ kind: ModuleType) -> [ModuleListRow] {
            visible.filter { $0.type == kind && !$0.isDefaultCollection }.map(ModuleListRow.module)
        }

        var result: [ModuleListSection] = []
        func add(_ title: String, _ rows: [ModuleListRow]) {
            if !rows.isEmpty { result.append(ModuleListSection(title: title, rows: rows)) }
        }

        var personal = visible.filter(\.isDefaultCollection)
            .sorted { $0.type == .devotional && $1.type == .notes }
            .map(ModuleListRow.module)
        if includes(.highlights), matches(false) {
            personal += highlightSets.map(ModuleListRow.highlight)
        }
        add("Personal", personal)
        add("Translations", installed(.translation))
        if includes(.dictionary) {
            let groups = dictionarySeriesGroups.compactMap { group -> ModuleListRow? in
                if source == .all { return .dictionaries(group) }
                let members = group.modules.filter { matches($0.isBundled) }
                guard !members.isEmpty else { return nil }
                return .dictionaries(.init(id: group.id, seriesName: group.seriesName, modules: members))
            }
            add("Dictionaries", groups + installed(.dictionary))
        }
        if includes(.commentary) {
            add("Commentaries", commentarySeriesGroups.filter { matches($0.isBundled) }.map(ModuleListRow.commentaries))
        }
        add("Books", installed(.book))
        if includes(.plan) {
            var plans: [ModuleListRow] = []
            if matches(true) { plans += bundledPlans.map { .plan($0, isBundled: true) } }
            if matches(false) { plans += userPlans.map { .plan($0, isBundled: false) } }
            add("Reading Plans", plans)
        }
        add("Writing", installed(.devotional))
        if includes(.quiz) {
            var quizzes: [ModuleListRow] = []
            if matches(true) { quizzes += bundledQuizzes.map { .quiz($0, isBundled: true) } }
            if matches(false) { quizzes += userQuizzes.map { .quiz($0, isBundled: false) } }
            add("Quizzes", quizzes)
        }
        add("Notes", installed(.notes))
        let shelved: Set<ModuleType> = [.translation, .dictionary, .highlights, .book, .devotional, .notes]
        add("Other", visible.filter { !shelved.contains($0.type) }.map(ModuleListRow.module))
        return result
    }
}

struct ModuleShareSelection {
    let id = UUID()
    /// Of the list it began on. A wipe ends the selection.
    let since: Int
    private var checked: Set<ModuleListRow.ID> = []

    init(since count: Int) { since = count }

    func contains(_ row: ModuleListRow) -> Bool {
        checked.contains(row.id) && row.isSelectable
    }

    mutating func toggle(_ row: ModuleListRow) {
        guard row.isSelectable else { return }
        if !checked.insert(row.id).inserted { checked.remove(row.id) }
    }

    /// A filter only hides checks. A reload can remove them for good.
    mutating func reconcile(with library: ModuleLibrarySnapshot) {
        let retained = library.sections().flatMap(\.rows).filter { contains($0) }
        checked.formIntersection(retained.map(\.id))
    }

    struct Batch {
        let requests: [ModuleSharing.Request]
        let deletions: [ModuleDeletion]
        let canShare: Bool
        let canDelete: Bool
        let title: String
        let deleteTitle: String
        let deleteMessage: String
        let name: String

        init(rows: [ModuleListRow], since count: Int) {
            let shares = rows.map(\.shareRequests)
            let targets = rows.map { $0.deletions(since: count) }
            canShare = !rows.isEmpty && shares.allSatisfy { !$0.isEmpty }
            canDelete = !rows.isEmpty && targets.allSatisfy { !$0.isEmpty }
            requests = ModuleSharing.Request.distinct(shares.flatMap { $0 })
            deletions = ModuleDeletion.distinct(targets.flatMap { $0 })
            name = rows.count == 1 ? rows[0].name : "\(requests.count) Modules"
            title = rows.isEmpty ? "Select Modules" : "\(rows.count) Selected"
            deleteTitle = rows.count == 1 ? "Delete “\(rows[0].name)”?" : "Delete \(rows.count) Modules?"
            deleteMessage = rows.count == 1
                ? "This will permanently delete it and all its entries. This cannot be undone."
                : "This will permanently delete them and all their entries. This cannot be undone."
        }
    }

    func batch(in sections: [ModuleListSection]) -> Batch {
        Batch(rows: sections.flatMap(\.rows).filter { contains($0) }, since: since)
    }
}

/// Every entry of a default collection goes, each as its own deletion. The
/// module stays.
struct ModuleReset {
    let module: Module
    /// Of the list it was chosen from.
    let since: Int

    func perform(in database: ModuleDatabase, manager: ModuleSyncManager) async throws {
        if module.type == .devotional {
            let store = WritingStore(database: database, manager: manager)
            try database.requireClaimed(.devotional)
            try await database.personalWrites.write(since: since) {
                try await store.reset(moduleId: module.id, since: since)
                try await store.publish(moduleId: module.id)
            }
        } else if module.type == .notes {
            let store = NotesStore(database: database, manager: manager)
            try database.requireClaimed(.notes)
            try await database.personalWrites.write(since: since) {
                try await store.reset(moduleId: module.id, since: since)
                try await store.publish(moduleId: module.id)
            }
        }
    }
}

struct ModuleMetadataEdit: Identifiable {
    let module: Module
    var librarySetID: String? = nil
    /// Of the list it was chosen from.
    let since: Int

    var id: LampExactID { LampExactID(librarySetID ?? module.id) }

    func save(_ module: Module, in database: ModuleDatabase, manager: ModuleSyncManager) async throws {
        if module.type == .highlights {
            let store = HighlightStore(database: database)
            try await store.rename(module, librarySetID: librarySetID, since: since)
            // An open reader lists the set by its name.
            if database.isAppDatabase { await HighlightWrites.shared.externalChange() }
            await manager.scheduleLibraryPass()
        } else if module.type == .devotional {
            let store = WritingStore(database: database, manager: manager)
            try database.requireClaimed(.devotional)
            try await database.personalWrites.write(since: since) {
                try await store.updateModule(module, since: since)
                try await store.publish(moduleId: module.id)
            }
        } else if module.type == .notes {
            try await database.updateNotesModule(module, since: since)
            await manager.scheduleLibraryPass()
        } else {
            throw ModuleSyncError.moduleNotEditable(module.id)
        }
    }
}

/// A new module for writing in. The library chooses its ID.
struct NewModule {
    let module: Module
    /// Of the sheet it was named in.
    let since: Int

    func perform(in database: ModuleDatabase, manager: ModuleSyncManager) async throws -> String {
        switch module.type {
        case .notes: try await database.createNotesModule(module, since: since)
        case .devotional: try await WritingStore(database: database, manager: manager).createModule(module, since: since)
        default: throw ModuleSyncError.moduleNotEditable(module.id)
        }
    }
}

/// The ID used by the database and sync, which can differ from the row ID.
struct ModuleDeletion: Sendable {
    let type: ModuleType
    let moduleID: String
    let name: String

    var librarySetID: String? = nil
    /// Of the list it was chosen from.
    let since: Int

    #if DEBUG
    @TaskLocal static var beforeNotesDeletion: (@Sendable () async throws -> Void)?
    @TaskLocal static var afterFindingModule: (@Sendable () async throws -> Void)?
    #endif

    static func distinct(_ targets: [Self]) -> [Self] {
        var sets = Set<LampExactID>()
        var seen: [ModuleType: Set<LampExactID>] = [:]
        return targets.filter { target in
            if let id = target.librarySetID { return sets.insert(LampExactID(id)).inserted }
            return seen[target.type, default: []].insert(LampExactID(target.moduleID)).inserted
        }
    }

    static func run(_ targets: [Self], delete: (Self) async throws -> Void) async -> [String] {
        var failures: [String] = []
        for target in targets {
            do {
                try await delete(target)
            } catch PersonalWriteEnded.wiped {
                // Gone already, with everything else.
            } catch {
                failures.append("Couldn't delete “\(target.name)”: \(error.localizedDescription)")
            }
        }
        return failures
    }

    /// Shared by the row menus and the selection. The caller reloads once
    /// after the last target. Only the storage lookup needs the main actor.
    fileprivate func perform() async throws {
        let sync = ModuleSyncManager.shared
        let storage = await sync.getStorage()
        let source = await LibrarySyncPass.activeSource(for: storage)
        var unfinished: RemovalUnfinished?
        do {
            try await perform(in: .shared, source: source, removed: { moduleID in
                await sync.recordInstalledRemoval(type: type, moduleId: moduleID, source: source)
            })
        } catch let error as RemovalUnfinished { unfinished = error }
        // An open reader can be showing the set.
        if type == .highlights { await HighlightWrites.shared.externalChange() }
        // A plan's deletion sends its own.
        if type != .plan { await sync.scheduleRemoval(at: storage) }
        if let unfinished { throw unfinished }
    }

    func wasDefault(_ stored: String, in translations: TranslationDatabase) -> Bool {
        // An unknown spelling passes through unchanged. Only deleting
        // that exact ID can reset the default in this case.
        LampExactID.same(translations.held(stored), moduleID)
    }

    /// One Lamp offers stays the default with its file gone: the reader's
    /// other devices can still have it, and it can be downloaded again.
    func resetsDefault(_ stored: String, in translations: TranslationDatabase) -> Bool {
        LampOfferedModule.named(moduleID) == nil && wasDefault(stored, in: translations)
    }

    /// `removed` hears of an installed module core didn't queue, for the
    /// caller to record. What a wipe would erase is recorded here, in the
    /// write that removes it.
    func perform(
        in database: ModuleDatabase, source: String? = nil, settings user: UserDatabase = .shared,
        defaults: UserDefaults = .standard, reads: TranslationDatabase? = nil, removed: (String) async -> Void
    ) async throws {
        // A set goes through the door in its store.
        let write = [.notes, .devotional].contains(type)
            ? try await database.personalWrites.entry(since: since) : nil
        defer { write?.end() }
        try database.beginEdit(type)
        defer { database.endEdit(type) }
        // Core queues a removal itself if it's asked to, and only then. The
        // sync claim can land at any point after, so what was asked is kept,
        // not read again.
        var queuedByCore = false
        switch type {
        case .plan:
            // Includes library removal and unfollowing the plan.
            try await ReadingPlanLibrary.delete(planId: moduleID)
            return
        case .translation:
            // Resolve the default while this translation can still answer to it.
            let settings = user.getSettings()
            let reads = reads ?? TranslationDatabase(userDb: database)
            let resetsDefault = self.resetsDefault(settings.readerTranslationId, in: reads)
            queuedByCore = database.isSyncClaimed
            try await database.phone.remove(moduleID: moduleID, kind: type, queuingForSync: queuedByCore)
            // They know of it, so they aren't asked whether to download it.
            // While the app still has one of its own, or nobody can tell, the
            // question is left for when it has none.
            if let offered = LampOfferedModule.named(moduleID), (try? OfferedModuleDownload.isHeld(offered, in: reads)) == false {
                OfferedModulePrompt.download(offered).answered(in: defaults)
            }
            if resetsDefault {
                try? user.updateSettings {
                    if LampExactID.same($0.readerTranslationId, settings.readerTranslationId) {
                        $0.readerTranslationId = UserSettings().readerTranslationId
                    }
                }
            }
        case .highlights:
            let store = HighlightStore(database: database)
            if let librarySetID {
                // Use the current names even if the list predates a fold.
                guard try await store.deleteSet(id: librarySetID, source: source, since: since) != nil else {
                    throw ModuleSyncError.moduleNotFound(librarySetID)
                }
            } else {
                try await store.deleteModule(id: moduleID, source: source, since: since)
            }
            return
        case .notes,
             .devotional where database.isClaimed(.devotional):
            let asked = database.isSyncClaimed
            queuedByCore = asked
            let stamp: Int64?
            if type == .devotional {
                let door = database.personalWrites
                stamp = try await database.writingChanges.run {
                    try await removePersonal(from: database.phone, queuedByCore: asked) {
                        door.deleted(writingModule: moduleID)
                    }
                }
            } else {
                database.beginModuleDeletion(moduleID)
                do { stamp = try await removePersonal(from: database.phone, queuedByCore: asked) } catch {
                    database.finishModuleDeletion(moduleID, succeeded: false)
                    throw error
                }
                database.finishModuleDeletion(moduleID, succeeded: true)
            }
            if let write {
                if !queuedByCore {
                    await database.recordRemoval(of: moduleID, type: type, source: source, stamp: stamp, in: write)
                }
                write.end()
            }
            if type == .notes { await database.refreshNotesList() }
            else { await database.refreshWritingList() }
            return
        case .commentary, .dictionary, .book, .devotional, .quiz:
            if database.isClaimed(type) {
                queuedByCore = database.isSyncClaimed
                try await database.phone.remove(moduleID: moduleID, kind: type, queuingForSync: queuedByCore)
            } else if type == .quiz {
                throw ModuleSyncError.moduleNotEditable(moduleID)
            } else {
                // Its entries clear the commentary book, units and front matter too.
                try database.deleteModuleAndEntries(id: moduleID)
                // An editor can outlive both this and the claim, which waits
                // for `endEdit`. Only then does a save ask.
                if type == .devotional { database.personalWrites.deleted(writingModule: moduleID) }
            }
        }
        guard !queuedByCore else { return }
        if let write {
            await database.recordRemoval(of: moduleID, type: type, source: source, in: write)
        } else {
            await removed(moduleID)
        }
    }

    /// Core's stamp for the removal of an editable module. `committed` is
    /// called once it's the person's last word, before anything else is
    /// waited for, even where this then throws.
    private func removePersonal(
        from phone: PhoneLibrary, queuedByCore: Bool, committed: () -> Void = {}
    ) async throws -> Int64? {
        #if DEBUG
        if type == .notes { try await Self.beforeNotesDeletion?() }
        #endif
        guard let editable = try await phone.library.editableModule(id: moduleID) else {
            try await phone.remove(moduleID: moduleID, kind: type, queuingForSync: queuedByCore)
            committed()
            return nil
        }
        guard editable.kind == type else { throw ModuleSyncError.moduleNotEditable(moduleID) }
        #if DEBUG
        try await Self.afterFindingModule?()
        #endif
        do {
            let stamp = try await phone.library.deleteEditableModule(id: moduleID, recordingRemoval: queuedByCore)
            committed()
            return stamp
        } catch LampLibraryError.moduleNotFound(let id) {
            // Another device's deletion came first. Core notes this one all
            // the same.
            committed()
            throw LampLibraryError.moduleNotFound(id)
        } catch {
            // Core commits the deletion before it queues it, so this can be
            // for the queue alone. It throws after the commit for nothing else.
            guard queuedByCore else { throw error }
            let left = try? await phone.library.editableModules()
            if left?.contains(where: { LampExactID.same($0.id, moduleID) }) == true { throw error }
            // Unread, it counts as committed. That refuses only a put-back,
            // and a module still there has its rows.
            committed()
            guard left != nil else { throw error }
            Notice.deletionNotRecorded()
            return nil
        }
    }
}

struct ModuleManagerView: View {
    enum Action: Hashable { case importModule, createModule }
    struct InitialAction {
        private var handled = false

        mutating func take(_ action: Action?, isLoading: Bool) -> Action? {
            guard let action, !handled, !isLoading else { return nil }
            handled = true
            return action
        }
    }

    var initialAction: Action? = nil
    var inSettings = false
    @State private var opening = InitialAction()
    @Environment(AppNavigator.self) private var navigator: AppNavigator?
    @Environment(\.scenePhase) private var scenePhase
    @State private var library = ModuleLibrarySnapshot()
    @State private var localSelection: ModuleShareSelection?
    @State private var pendingDeletion: ModuleShareSelection.Batch?
    @State private var isDeleting = false
    /// Covers the reload after a deletion, so no deleted row can be opened.
    @State private var isReloadingAfterDeletion = false
    @State private var selectedType: ModuleType? = nil
    @State private var selectedSource: ModuleSource = .all
    @State private var isLoading: Bool = true
    @State private var libraryRead: Task<ModuleLibrarySnapshot, Never>?
    @State private var loadGeneration: Int = 0
    @State private var isSyncing: Bool = false
    @State private var showingImportSheet: Bool = false
    @State private var showingLampImporter: Bool = false
    @State private var pendingLampImport: Bool = false
    /// The one file importer serves both module packages and Bibles: two on
    /// the same view have not reliably both presented.
    @State private var importingBible: Bool = false
    @State private var pendingBibleImport: Bool = false
    @State private var bibleImportProgress: String? = nil
    @State private var pendingTranslationImport: PendingTranslationImport? = nil
    @State private var bibleUnlockRequest: TranslationUnlockRequest? = nil
    @State private var bibleUnlockKey: String = ""
    @State private var alertMessage: String = ""
    @State private var showingAlert: Bool = false
    @State private var showingDuplicateAlert: Bool = false
    /// A module file read and waiting on the overwrite question.
    @State private var pendingImport: ModuleDocument? = nil
    @State private var duplicateModuleName: String = ""
    @State private var selectedCommentarySeries: CommentarySeriesGroup? = nil
    @State private var selectedDictionarySeries: DictionarySeriesGroup? = nil
    /// Of the list an open series was chosen from.
    @State private var seriesSince = 0
    @State private var selectedDictionary: DisplayModule?
    private struct ListedQuiz: Identifiable {
        let quiz: QuizModule
        let isBundled: Bool
        var id: String { quiz.id }
    }
    @State private var selectedQuiz: ListedQuiz? = nil

    // Markdown export
    @State private var showingMarkdownExportPicker: Bool = false
    @State private var markdownExportData: String = ""
    @State private var markdownExportFilename: String = ""
    @State private var markdownExportGeneration = 0
    @State private var moduleForMarkdownExport: Module? = nil
    @State private var pendingMarkdownContent: String = ""

    // Create new module
    @State private var showingCreateModule: Bool = false

    // Edit module metadata
    @State private var moduleToEdit: ModuleMetadataEdit?

    /// Says an import finished, which otherwise showed only as a new row.
    @State private var toast: LampToast? = nil

    private let database = ModuleDatabase.shared
    private let syncManager = ModuleSyncManager.shared

    // Checked rows belong to this list. Navigation can end a selection
    // while Settings keeps the list mounted underneath another screen.
    private var selection: ModuleShareSelection? {
        if inSettings, localSelection?.id != navigator?.settingsModuleSelectionID { return nil }
        return localSelection
    }

    private func beginSelection() {
        pendingDeletion = nil
        let next = ModuleShareSelection(since: library.since)
        if inSettings { navigator?.beginSettingsModuleSelection(next.id) }
        localSelection = next
    }

    private func endSelection(_ id: UUID?) {
        guard let id, localSelection?.id == id else { return }
        if inSettings { navigator?.endSettingsModuleSelection(id) }
        localSelection = nil
    }

    var body: some View {
        let sections = library.sections(type: selectedType, source: selectedSource)
        let batch = selection?.batch(in: sections)
        // Always pushed onto a stack. A NavigationStack of its own here
        // would take the pushed screen away as it appeared.
        Group {
            VStack(spacing: 0) {
                if inSettings {
                    modulesList(sections, settingsTitle: "Modules")
                        .settingsPage { moduleActions }
                } else {
                    VStack(spacing: 0) {
                        filters
                        if isLoading {
                            Spacer()
                            ProgressView()
                            Spacer()
                        } else if sections.isEmpty {
                            // Pulled, as the list is, to fetch modules from another device.
                            VStack(spacing: 0) { emptyStateView }
                                .scrollableForPull()
                                .refreshableBySync { await loadModules() }
                        } else {
                            modulesList(sections)
                                .contentMargins(.top, 0, for: .scrollContent)
                        }
                    }
                    .lampScreenBar {
                        LampScreenHeader {
                            LampHeaderTitle(batch?.title ?? "Modules")
                        } actions: { moduleActions }
                    }
                }
            }
            .toolbar { moduleToolbar(batch) }
            .onChange(of: selection?.id) { pendingDeletion = nil }
            .lampToast($toast)
            .task {
                await loadModules()
            }
            // A sync that finished while the screen is open marks or clears.
            .onReceive(SyncCoordinator.shared.$missingModules.dropFirst()) { _ in
                Task { await loadModules() }
            }
            // Modules another device added or removed, taken in by a pass.
            .onReceive(NotificationCenter.default.publisher(for: .libraryModulesDidChange)) { _ in
                Task { await loadModules() }
            }
            .onReceive(DeepLinkManager.shared.moduleImportsFinished) {
                Task { await loadModules() }
            }
            // What these were filled in from is gone; the list is read again.
            .onReceive(NotificationCenter.default.publisher(for: .personalDataWiped)) { _ in
                endSelection(localSelection?.id)
                moduleToEdit = nil
                showingCreateModule = false
                showingImportSheet = false
                pendingMarkdownContent = ""
                Task { await loadModules() }
            }
            .onChange(of: scenePhase) { _, newPhase in
                if newPhase == .active {
                    // Refresh modules when app becomes active (catches external imports)
                    Task {
                        await loadModules()
                    }
                }
            }
            .alert("Module Manager", isPresented: $showingAlert) {
                Button("OK") {}
            } message: {
                Text(alertMessage)
            }
            .alert("Module Already Exists", isPresented: $showingDuplicateAlert) {
                Button("Overwrite") {
                    if let document = pendingImport {
                        performImport(document)
                    }
                }
                Button("Cancel", role: .cancel) {
                    pendingImport?.source.stopAccessingSecurityScopedResource()
                    pendingImport = nil
                }
            } message: {
                Text("\"\(duplicateModuleName)\" is already installed. Overwrite it?")
            }
            // Markdown export picker
            .fileExporter(
                isPresented: $showingMarkdownExportPicker,
                document: MarkdownExportDocument(content: markdownExportData),
                contentType: .text,
                defaultFilename: markdownExportFilename
            ) { result in
                handleMarkdownExportResult(result)
            }
            // Import module sheet
            .lampSheet(isPresented: $showingImportSheet, onDismiss: {
                if pendingLampImport || pendingBibleImport {
                    importingBible = pendingBibleImport
                    pendingLampImport = false
                    pendingBibleImport = false
                    DispatchQueue.main.asyncAfter(deadline: .now() + 0.3) {
                        showingLampImporter = true
                    }
                }
            }) {
                let claimedWriting = database.isClaimed(.devotional)
                ImportModuleSheet(
                    modules: library.modules
                        .filter { !$0.isBundled && (($0.type == .devotional && (!claimedWriting || $0.isEditable)) ||
                            ($0.type == .notes && $0.isEditable)) }
                        .compactMap { $0.userModule },
                    onRequestLampImport: {
                        pendingLampImport = true
                        showingImportSheet = false
                    },
                    onRequestBibleImport: {
                        pendingBibleImport = true
                        showingImportSheet = false
                    },
                    onImportMarkdown: { moduleId, moduleType, content, since in
                        pendingMarkdownContent = content
                        Task {
                            await importMarkdownToModule(moduleId: moduleId, type: moduleType, since: since)
                        }
                    },
                    onImportComplete: {
                        Task {
                            await loadModules()
                        }
                    }
                )
            }
            // .lamp or Bible file importer (presented after import sheet dismisses).
            // USFM has no system type of its own, and a Bible may be a folder
            // of books; the importer says what it can't read.
            .fileImporter(
                isPresented: $showingLampImporter,
                allowedContentTypes: importingBible ? [.folder, .data] : [.lampFile, .lampBundle, .json],
                allowsMultipleSelection: false
            ) { result in
                if importingBible {
                    handleBibleImport(result)
                } else {
                    handleLampImport(result)
                }
            }
            .lampSheet(item: $pendingTranslationImport) { pending in
                TranslationImportView(pending: pending) { destination, name, abbreviation, language in
                    importBible(pending, into: destination, name: name, abbreviation: abbreviation, language: language)
                }
            }
            .alert(
                "Unlock Module",
                isPresented: Binding(
                    get: { bibleUnlockRequest != nil },
                    set: { if !$0 { bibleUnlockRequest = nil } }
                ),
                presenting: bibleUnlockRequest
            ) { request in
                TextField("Unlock key", text: $bibleUnlockKey)
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
                Button("Unlock") {
                    let key = bibleUnlockKey
                    bibleUnlockKey = ""
                    bibleUnlockRequest = nil
                    readBible(at: request.url, unlockKey: key)
                }
                Button("Cancel", role: .cancel) {
                    bibleUnlockKey = ""
                    bibleUnlockRequest = nil
                }
            } message: { request in
                Text(request.prompt)
            }
            .overlay {
                if let progress = (isDeleting || isReloadingAfterDeletion) ? "Deleting…" : bibleImportProgress {
                    ProgressView(progress)
                        .padding(24)
                        .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 14))
                }
            }
            // Create new module
            .lampSheet(isPresented: $showingCreateModule) {
                CreateModuleView(
                    onCreate: { newModule, since in
                        Task {
                            await createModule(newModule, since: since)
                        }
                    },
                    onCreateHighlightSet: { _ in
                        Task {
                            await loadModules()
                        }
                    }
                )
            }
        }
        .disabled(isDeleting || isReloadingAfterDeletion)
    }

    @ToolbarContentBuilder
    private func moduleToolbar(_ batch: ModuleShareSelection.Batch?) -> some ToolbarContent {
        if let batch {
            ToolbarItemGroup(placement: .bottomBar) {
                Button("Share", systemImage: "square.and.arrow.up") {
                    let selectionID = selection?.id
                    ModuleSharePresenter.share(name: batch.name, requests: batch.requests) {
                        endSelection(selectionID)
                    }
                }
                .disabled(!batch.canShare)

                Spacer()

                if inSettings {
                    Text(batch.title)
                    Spacer()
                }

                Button(role: .destructive) {
                    pendingDeletion = batch
                } label: {
                    Label("Delete", systemImage: "trash")
                }
                .disabled(!batch.canDelete)
                .confirmationDialog(
                    pendingDeletion?.deleteTitle ?? "",
                    isPresented: Binding(
                        get: { pendingDeletion != nil },
                        set: { if !$0 { pendingDeletion = nil } }
                    ),
                    titleVisibility: .visible,
                    presenting: pendingDeletion
                ) { confirmed in
                    Button("Delete", role: .destructive) {
                        delete(confirmed.deletions)
                    }
                    Button("Cancel", role: .cancel) {}
                } message: { confirmed in
                    Text(confirmed.deleteMessage)
                }
            }
        }
    }

    private func handleLampImport(_ result: Result<[URL], Error>) {
        switch result {
        case .success(let urls):
            guard let url = urls.first else { return }
            if LampModuleBundle.isBundle(url) {
                DeepLinkManager.shared.handleURL(url)
                return
            }

            let since = ModuleDatabase.shared.personalWrites.count
            Task {
                do {
                    guard url.startAccessingSecurityScopedResource() else {
                        print("[ModuleManagerView] Could not access security scoped resource")
                        return
                    }

                    // Read once, named by what it holds.
                    let document = try await ModuleSyncManager.readDocument(at: url, since: since)

                    // Check for duplicate. One question at a time: a pick
                    // that finishes while another waits on it is let go.
                    if let existingName = await syncManager.existingModuleName(of: document) {
                        guard pendingImport == nil else {
                            url.stopAccessingSecurityScopedResource()
                            alertMessage = "Answer the question about the module already being imported first."
                            showingAlert = true
                            return
                        }
                        pendingImport = document
                        duplicateModuleName = existingName
                        showingDuplicateAlert = true
                        // Don't stop accessing — performImport will handle it
                        return
                    }

                    let media = try await syncManager.importDocument(document)
                    let name = await syncManager.existingModuleName(of: document)
                    url.stopAccessingSecurityScopedResource()
                    await loadModules()
                    announceImport(name: name, type: document.type, media: media)
                } catch {
                    url.stopAccessingSecurityScopedResource()
                    print("[ModuleManagerView] Failed to import .lamp module: \(error)")
                    if error as? PersonalWriteEnded == .wiped { return }
                    alertMessage = "Failed to import module: \(error.localizedDescription)"
                    showingAlert = true
                }
            }

        case .failure(let error):
            print("[ModuleManagerView] File picker error: \(error)")
        }
    }

    /// Reading a whole Bible takes a second or more, so it happens off the
    /// main actor, as does the look at what is installed that the review
    /// sheet decides with.
    private func handleBibleImport(_ result: Result<[URL], Error>) {
        guard case .success(let urls) = result, let url = urls.first else { return }
        readBible(at: url, unlockKey: nil)
    }

    /// A locked SWORD module comes back as a request for its key, and is
    /// read again with it.
    private func readBible(at url: URL, unlockKey: String?) {
        bibleImportProgress = "Reading the Bible…"
        Task {
            do {
                let (translation, library) = try await Task.detached(priority: .userInitiated) {
                    (
                        try LampTranslationImporter().read(url, unlockKey: unlockKey),
                        try ModuleSyncManager.shared.translationImportLibrary()
                    )
                }.value
                pendingTranslationImport = PendingTranslationImport(
                    sourceName: url.lastPathComponent,
                    translation: translation,
                    library: library
                )
            } catch let error as LampTranslationImportError where error.unlockPrompt != nil {
                bibleUnlockRequest = TranslationUnlockRequest(url: url, prompt: error.unlockPrompt ?? "")
            } catch {
                alertMessage = error.localizedDescription
                showingAlert = true
            }
            bibleImportProgress = nil
        }
    }

    private func importBible(
        _ pending: PendingTranslationImport,
        into destination: LampTranslationImportDestination,
        name: String,
        abbreviation: String,
        language: String
    ) {
        bibleImportProgress = "Importing…"
        Task {
            do {
                try await syncManager.importTranslation(
                    pending.translation,
                    into: destination,
                    name: name,
                    abbreviation: abbreviation,
                    language: language
                )
                await loadModules()
                alertMessage = pending.translation.report.completionMessage(
                    translationName: name,
                    replaced: destination.replacedModuleID != nil
                )
            } catch {
                alertMessage = "Failed to import the Bible: \(error.localizedDescription)"
            }
            bibleImportProgress = nil
            showingAlert = true
        }
    }

    private func performImport(_ document: ModuleDocument) {
        Task {
            do {
                let media = try await syncManager.importDocument(document)
                let name = await syncManager.existingModuleName(of: document)
                await loadModules()
                announceImport(name: name, type: document.type, replaced: true, media: media)
            } catch PersonalWriteEnded.wiped {
            } catch {
                alertMessage = "Failed to import module: \(error.localizedDescription)"
                showingAlert = true
            }
            document.source.stopAccessingSecurityScopedResource()
            pendingImport = nil
        }
    }

    /// The confirmation an import finished: what came in, and where it went.
    private func announceImport(
        name: String??, type: ModuleType, replaced: Bool = false, media: LampModuleMediaReport = .init()
    ) {
        let title: String
        if let name = name ?? nil, !name.isEmpty {
            title = replaced ? "Updated “\(name)”" : "Imported “\(name)”"
        } else {
            title = replaced ? "Module Updated" : "Module Imported"
        }
        let message = type == .book
            ? "Book · open it from Books"
            : "\(type.displayName) · ready to use"
        toast = .imported(title: title, message: message, media: media)
        UINotificationFeedbackGenerator().notificationOccurred(.success)
    }

    @ViewBuilder
    private var emptyStateView: some View {
        Spacer()
        VStack(spacing: 12) {
            Image(systemName: "folder")
                .font(.largeTitle)
                .foregroundStyle(.tertiary)
            if selection != nil {
                Text(library.sections().isEmpty ? "No modules installed" : "No modules match these filters")
                    .font(.headline)
                    .foregroundStyle(.secondary)
            } else {
                Text("No modules installed")
                    .font(.headline)
                    .foregroundStyle(.secondary)
                Text("Import modules from .lamp files or markdown")
                    .font(.caption)
                    .foregroundStyle(.tertiary)
                Button {
                    showingImportSheet = true
                } label: {
                    Label("Import Module", systemImage: "square.and.arrow.down")
                }
                .buttonStyle(.borderedProminent)
                .padding(.top)
            }
        }
        Spacer()
    }

    @ViewBuilder private var filters: some View {
        // Filter controls in one row: where from (a menu), then what kind.
        VStack(spacing: 10) {
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 8) {
                    Menu {
                        Picker("Source", selection: $selectedSource) {
                            ForEach(ModuleSource.allCases, id: \.self) { source in
                                Text(source.title).tag(source)
                            }
                        }
                    } label: {
                        FilterChipLabel(
                            title: selectedSource == .all ? "Any Source" : selectedSource.title,
                            systemImage: "line.3.horizontal.decrease",
                            isSelected: selectedSource != .all,
                            showsMenuIndicator: true
                        )
                    }
                    .accessibilityLabel("Source")
                    .accessibilityValue(selectedSource.title)

                    Rectangle()
                        .fill(LampTheme.hairline)
                        .frame(width: 1, height: 22)
                        .accessibilityHidden(true)

                    FilterChip(title: "All", isSelected: selectedType == nil) {
                        selectedType = nil
                    }
                    ForEach(ModuleType.allCases, id: \.self) { type in
                        FilterChip(title: type.displayName, isSelected: selectedType == type) {
                            selectedType = type
                        }
                    }
                }
                .padding(.horizontal)
            }
            // Fade the trailing edge, so chips past it read as more to scroll to.
            .mask {
                HStack(spacing: 0) {
                    Color.black
                    LinearGradient(colors: [.black, .black.opacity(0)], startPoint: .leading, endPoint: .trailing)
                        .frame(width: 28)
                }
            }

        }
        .padding(.top, 4)
        .padding(.bottom, 10)

        if library.commentaryLoadFailed && !isLoading {
            Button("Retry Loading Commentaries") { Task { await loadModules() } }
        }
    }

    @ViewBuilder private var moduleActions: some View {
        if selection != nil {
            Button("Cancel") { endSelection(selection?.id) }.foregroundStyle(Color.accentColor)
        } else {
            LampHeaderMore {
                Button("Select", systemImage: "checkmark.circle", action: beginSelection)
                    .disabled(isLoading || !library.sections().contains { $0.rows.contains(where: \.isSelectable) })
                Button("Import Module", systemImage: "square.and.arrow.down") { showingImportSheet = true }
                Button("Create New Module", systemImage: "plus.square") { showingCreateModule = true }
                Button(isSyncing ? "Syncing…" : "Sync", systemImage: "arrow.triangle.2.circlepath") {
                    syncAllModules()
                }
                .disabled(isSyncing)
            }
        }
    }

    private func modulesList(_ sections: [ModuleListSection], settingsTitle: String? = nil) -> some View {
        List {
            if let settingsTitle {
                SettingsPageTitle(settingsTitle)
                    .padding(.horizontal, 16)
                filters
                    .listRowInsets(EdgeInsets())
                    .listRowSeparator(.hidden)
                    .buttonStyle(.plain)
                if isLoading {
                    ProgressView().frame(maxWidth: .infinity)
                } else if sections.isEmpty {
                    VStack { emptyStateView }.frame(maxWidth: .infinity)
                }
            }
            ForEach(sections, id: \.title) { section in
                Section {
                    // A plain list pins its headers, which would hold them
                    // under Settings' floating Back. There they are rows.
                    if settingsTitle != nil {
                        Text(section.title).lampSectionHeader()
                            .accessibilityAddTraits(.isHeader)
                            .listRowSeparator(.hidden)
                            .padding(.top, 16)
                    }
                    ForEach(Array(section.rows.enumerated()), id: \.element.id) { index, row in
                        listRow(row)
                            .listRowSeparator(index == section.rows.count - 1 ? .hidden : .visible, edges: .bottom)
                    }
                } header: {
                    if settingsTitle == nil { Text(section.title).lampSectionHeader() }
                }
            }
        }
        .listStyle(.plain)
        // Pulling asks the library for what other devices changed first.
        .refreshableBySync { await loadModules() }
        .lampSheet(item: $selectedCommentarySeries) { series in
            CommentarySeriesDetailView(series: series, onDelete: series.isBundled ? nil : { book in
                delete([series.deletion(for: book, since: seriesSince)])
            })
        }
        .lampSheet(item: $selectedDictionarySeries) { series in
            DictionarySeriesDetailView(series: series, onDelete: { module in
                if let target = module.deletion(since: seriesSince) { delete([target]) }
            })
        }
        .lampSheet(item: $selectedQuiz) { item in
            QuizDetailView(quiz: item.quiz, isBundled: item.isBundled)
        }
        .dictionaryBrowseSheet($selectedDictionary)
        .lampSheet(item: $moduleToEdit) { edit in
            ModuleEditSheet(module: edit.module) { updatedModule in
                Task { await saveModuleMetadata(updatedModule, edit) }
            }
        }
    }

    private func rowSelection(for row: ModuleListRow) -> ModuleRowSelection? {
        guard let selection else { return nil }
        guard row.isSelectable else {
            return ModuleRowSelection(isSelected: false, toggle: nil)
        }
        return ModuleRowSelection(isSelected: selection.contains(row)) {
            self.localSelection?.toggle(row)
        }
    }

    @ViewBuilder
    private func listRow(_ row: ModuleListRow) -> some View {
        let check = rowSelection(for: row), since = library.since
        switch row {
        case .module(let module):
            moduleRow(for: module, since: since, selection: check)
        case .highlight(let set):
            HighlightSetModuleRow(
                highlightSet: set,
                onEdit: { moduleToEdit = ModuleMetadataEdit(module: set.module, librarySetID: set.librarySetID, since: since) },
                onDelete: { delete(row.deletions(since: since)) },
                missing: missing(.highlights, set.module.id),
                selection: check
            )
        case .dictionaries(let series):
            let member = series.modules.first { !$0.isBundled && missing(.dictionary, $0.id) != nil }
            DictionarySeriesRow(
                series: series,
                missing: member.flatMap { missing(.dictionary, $0.id) },
                missingName: member?.name,
                onShare: ModuleSharePresenter.seriesAction(name: series.displayName, requests: series.shareRequests),
                onOpen: { seriesSince = since; selectedDictionarySeries = series },
                selection: check
            )
        case .commentaries(let series):
            let requests = series.shareRequests
            CommentarySeriesRow(
                series: series,
                missing: requests.lazy.compactMap { missing(.commentary, $0.moduleID) }.first,
                onShare: ModuleSharePresenter.seriesAction(name: series.displayName, requests: requests),
                onOpen: { seriesSince = since; selectedCommentarySeries = series },
                selection: check
            )
        case .plan(let plan, let bundled):
            PlanRow(
                plan: plan, isBundled: bundled,
                onShare: ModuleSharePresenter.action(moduleID: plan.id, type: .plan, name: plan.name, isBundled: bundled),
                onDelete: bundled ? nil : { delete(row.deletions(since: since)) },
                missing: bundled ? nil : missing(.plan, plan.id),
                selection: check
            )
        case .quiz(let quiz, let bundled):
            QuizRow(
                quiz: quiz, isBundled: bundled,
                missing: bundled ? nil : missing(.quiz, quiz.id),
                onShare: ModuleSharePresenter.action(moduleID: quiz.id, type: .quiz, name: quiz.name, isBundled: bundled),
                onOpen: { selectedQuiz = ListedQuiz(quiz: quiz, isBundled: bundled) },
                selection: check
            )
        }
    }

    @ViewBuilder
    private func moduleRow(for displayModule: DisplayModule, since: Int, selection: ModuleRowSelection?) -> some View {
        ModuleRow(
            module: displayModule,
            missing: displayModule.isBundled ? nil : missing(displayModule.type, ModuleInfo.moduleID(of: displayModule)),
            onEdit: (displayModule.isEditable && !displayModule.isBundled
                && !(displayModule.isDefaultCollection && database.isClaimed(displayModule.type))) ? {
                if let userModule = displayModule.userModule {
                    moduleToEdit = ModuleMetadataEdit(module: userModule, since: since)
                }
            } : nil,
            onMarkdownExport: displayModule.isBundled ? nil : {
                if let userModule = displayModule.userModule {
                    Task { await exportModuleToMarkdown(userModule) }
                }
            },
            // By kind: a book marked editable is still one someone installed.
            onShare: ModuleSharePresenter.action(
                moduleID: ModuleInfo.moduleID(of: displayModule), type: displayModule.type,
                name: displayModule.name, isBundled: displayModule.isBundled
            ),
            onDelete: displayModule.deletion(since: since).map { target in { delete([target]) } },
            onReset: displayModule.isDefaultCollection ? {
                if let userModule = displayModule.userModule {
                    Task { await resetModule(ModuleReset(module: userModule, since: since)) }
                }
            } : nil,
            // The library syncs as a whole: a module's own sync is the library's.
            onSync: displayModule.isBundled ? nil : {
                syncAllModules()
            },
            onOpen: displayModule.hasDictionaryArticles ? { selectedDictionary = displayModule }
                : displayModule.type == .book ? { navigator?.open(.book(LampExactID(displayModule.id))) } : nil,
            selection: selection
        )
    }

    /// The last sync's report for a module of `type` with this ID.
    private func missing(_ type: ModuleType, _ id: String) -> MissingModule? {
        guard !library.missing.isEmpty else { return nil }
        return library.missing[MissingModule.key(folder: type.libraryFolder, moduleID: id)]
    }

    /// Reads the library off the main actor, so opening the screen (and every
    /// reload after an import or delete) never waits on the databases: a
    /// count of every translation's verses, every commentary book and every
    /// highlight set is too much to decode while the screen slides in. A load
    /// that a later one overtakes drops its result.
    @MainActor
    private func loadModules() async {
        // A sync notification during a batch mustn't publish a partial list.
        guard !isDeleting else { return }
        loadGeneration &+= 1
        let generation = loadGeneration
        if library.modules.isEmpty { isLoading = true }

        let database = self.database
        let since = database.personalWrites.count
        let missing = SyncCoordinator.shared.missingModules
        let missingIDs = SyncCoordinator.shared.missingModuleIDs
        let storage = SyncCoordinator.shared.activeStorage
        libraryRead?.cancel()
        let read = Task.detached(priority: .userInitiated) {
            var snapshot = await Self.readLibrary(database: database)
            snapshot.since = since
            snapshot.missing = MissingModule.index(missing, moduleIDs: missingIDs, storage: storage)
            return snapshot
        }
        libraryRead = read
        let snapshot = await withTaskCancellationHandler { await read.value } onCancel: { read.cancel() }
        guard generation == loadGeneration else { return }
        libraryRead = nil
        guard !Task.isCancelled, !read.isCancelled else { return }
        library = snapshot
        localSelection?.reconcile(with: snapshot)
        isLoading = false
        runInitialAction()
    }

    private func runInitialAction() {
        switch opening.take(initialAction, isLoading: isLoading) {
        case .importModule: showingImportSheet = true
        case .createModule: showingCreateModule = true
        case nil: break
        }
    }

    private nonisolated static func readLibrary(database: ModuleDatabase) async -> ModuleLibrarySnapshot {
        var snapshot = ModuleLibrarySnapshot()
        var allModules: [DisplayModule] = []

        // Load translations from GRDB (bundled + user-imported)
        if let translations = try? TranslationDatabase.shared.getAllTranslations() {
            for translation in translations {
                allModules.append(DisplayModule(translation: translation, database: .shared))
            }
        }

        // The bundle's lexicons, as its own table lists them: Strong's Greek
        // and Hebrew grouped as the "Strong's Concordance" series, any other
        // a module of its own.
        let bundledDb = BundledModuleDatabase.shared
        var strongsModules: [DisplayModule] = []
        for lexicon in bundledDb.lexicons() {
            let count = (try? bundledDb.getDictionaryEntryCount(moduleId: lexicon.moduleId)) ?? 0
            guard count > 0 else { continue }
            let module = DisplayModule(lexicon: lexicon, entryCount: count)
            if module.series != nil {
                strongsModules.append(module)
            } else {
                allModules.append(module)
            }
        }

        // Create Strong's series group if we have modules
        if !strongsModules.isEmpty {
            snapshot.dictionarySeriesGroups = [
                DictionarySeriesGroup(id: "strongs", seriesName: "Strong's Concordance", modules: strongsModules)
            ]
        }

        // Long-form books are optional in the bundled database.
        if let books = try? bundledDb.getBookModules() {
            for book in books {
                let sectionCount = (try? bundledDb.getBookSections(moduleId: book.id).count) ?? 0
                allModules.append(DisplayModule(
                    id: book.id,
                    name: book.title,
                    type: .book,
                    description: book.description,
                    version: book.version,
                    entryCount: sectionCount
                ))
            }
        }

        // Load user modules from GRDB
        // Group user dictionaries with series, show others individually
        var userDictionariesBySeries: [String: [DisplayModule]] = [:]

        do {
            if database.isClaimed(.notes), database.phone.editableNotes == nil {
                await database.refreshNotesList()
            }
            let userModules = try database.registry.getAllModules(omittingUnloadedNotes: true, omittingUnloadedWriting: true)
            for module in userModules {
                // Skip commentary modules - they're shown grouped by series
                if module.type == .commentary {
                    continue
                }

                // Skip highlight modules - they're shown in their own section
                if module.type == .highlights {
                    continue
                }

                guard !Task.isCancelled else { return snapshot }
                var displayModule = DisplayModule(from: module)
                if module.type == .notes, database.isClaimed(.notes) {
                    displayModule.heldItemsCaption = await DisplayModule.heldNotesCaption(for: module, in: database)
                } else if module.type == .devotional {
                    displayModule.heldItemsCaption = await DisplayModule.heldWritingCaption(for: module, in: database)
                }
                if module.type == .dictionary {
                    let page = try? database.dictionaries.browse(moduleID: module.id, after: nil)
                    displayModule.hasDictionaryArticles = page?.divisions.isEmpty == false
                }

                // Group user dictionaries by series if they have one
                if module.type == .dictionary, let series = module.seriesFull {
                    userDictionariesBySeries[series, default: []].append(displayModule)
                } else {
                    // Add non-dictionary modules and dictionaries without series to main list
                    allModules.append(displayModule)
                }
            }
        } catch {
            print("Failed to load user modules: \(error)")
        }

        // Add user dictionary series groups
        let userDictGroups = userDictionariesBySeries.map { key, modules in
            DictionarySeriesGroup(id: "user-\(key)", seriesName: key, modules: modules)
        }.sorted { $0.seriesName < $1.seriesName }

        // Combine bundled Strong's group with user dictionary series groups
        snapshot.dictionarySeriesGroups += userDictGroups

        // Load plans from bundled database
        snapshot.bundledPlans = (try? PlanReads.bundled.getAllPlans()) ?? []

        // Load user plans from user database
        snapshot.userPlans = (try? database.plans.getAllPlans()) ?? []

        // Load quizzes from bundled database
        do {
            let quizzes = try QuizReads.bundled.getAllQuizModules()
            print("[ModuleManager] Loaded \(quizzes.count) bundled quizzes")
            snapshot.bundledQuizzes = quizzes
        } catch {
            print("[ModuleManager] Failed to load bundled quizzes: \(error)")
            snapshot.bundledQuizzes = []
        }

        // Load user quizzes from user database
        do {
            let userQuizzes = try database.quizzes.getAllQuizModules()
            print("[ModuleManager] Loaded \(userQuizzes.count) user quizzes")
            snapshot.userQuizzes = userQuizzes
        } catch {
            print("[ModuleManager] Failed to load user quizzes: \(error)")
            snapshot.userQuizzes = []
        }

        // Load commentary series groups (bundled + user)
        var allCommentaryGroups: [CommentarySeriesGroup] = []
        let bookNames = Dictionary(((try? bundledDb.getAllBooks()) ?? []).map { ($0.id, $0.name) }) { first, _ in first }

        // Load bundled commentaries
        do {
            var booksInSeries = Set<LampExactID>()

            // Try new schema first: commentary_series table
            if bundledDb.hasCommentarySeriesTable() {
                let bundledSeries = try bundledDb.getAllBundledCommentarySeries()
                for series in bundledSeries {
                    let books = try bundledDb.getBundledCommentaryBooks(forSeriesId: series.id)
                    if !books.isEmpty {
                        for book in books {
                            booksInSeries.insert(LampExactID(book.id))
                        }
                        let group = CommentarySeriesGroup(
                            id: "bundled-\(series.id)",
                            series: series,
                            books: books.sorted { $0.bookNumber < $1.bookNumber },
                            isBundled: true, bookNamesByNumber: bookNames
                        )
                        allCommentaryGroups.append(group)
                    }
                }
            }

            // Also check for books not assigned to any series (via series_full grouping)
            let allBundledBooks = try bundledDb.getAllBundledCommentaryBooks()
            var remainingSeriesDict: [String: [CommentaryBook]] = [:]
            for book in allBundledBooks where !booksInSeries.contains(LampExactID(book.id)) {
                let seriesKey = book.seriesFull ?? "Unknown Series"
                remainingSeriesDict[seriesKey, default: []].append(book)
            }
            let remainingGroups = remainingSeriesDict.map { key, books in
                CommentarySeriesGroup(
                    id: "bundled-legacy-\(key)",
                    seriesFull: key,
                    seriesAbbrev: books.first?.seriesAbbrev,
                    books: books.sorted { $0.bookNumber < $1.bookNumber },
                    isBundled: true, bookNamesByNumber: bookNames
                )
            }
            allCommentaryGroups.append(contentsOf: remainingGroups)
        } catch {
            print("Failed to load bundled commentary series: \(error)")
        }

        // Load user commentaries
        do {
            // First check for series in commentary_series table
            var booksWithSeries = Set<LampExactID>()
            let reads = database.commentaries
            let userSeries = try reads.getAllCommentarySeries()
            for series in userSeries {
                let books = try reads.getCommentaryBooksForSeries(seriesId: series.id)
                if !books.isEmpty {
                    booksWithSeries.formUnion(books.map { LampExactID($0.id) })
                    let group = CommentarySeriesGroup(
                        id: "user-\(series.id)",
                        series: series,
                        books: books.sorted { $0.bookNumber < $1.bookNumber },
                        isBundled: false, bookNamesByNumber: bookNames
                    )
                    allCommentaryGroups.append(group)
                }
            }

            // Also load any legacy user commentaries that use series_full instead of series_id
            let allUserBooks = try reads.getAllCommentaryBooks()

            // Group remaining books by series_full
            var legacySeriesDict: [LampExactID: [CommentaryBook]] = [:]
            for book in allUserBooks where !booksWithSeries.contains(LampExactID(book.id)) {
                let seriesKey = book.seriesFull ?? "Unknown Series"
                legacySeriesDict[LampExactID(seriesKey), default: []].append(book)
            }

            let legacyGroups = legacySeriesDict.map { key, books in
                CommentarySeriesGroup(
                    id: "user-legacy-\(key.string)",
                    seriesFull: key.string,
                    seriesAbbrev: books.first?.seriesAbbrev,
                    books: books.sorted { $0.bookNumber < $1.bookNumber },
                    isBundled: false, bookNamesByNumber: bookNames
                )
            }
            allCommentaryGroups.append(contentsOf: legacyGroups)
        } catch {
            snapshot.commentaryLoadFailed = true
            print("Failed to load user commentary series: \(error)")
        }

        snapshot.commentarySeriesGroups = allCommentaryGroups.sorted {
            ($0.displayName, LampExactID($0.id)) < ($1.displayName, LampExactID($1.id))
        }

        // Load highlight sets with translation info
        var allHighlightSets: [HighlightSetDisplay] = []
        do {
            for row in try await HighlightStore(database: database).listing() {
                let set = row.set
                // Get translation name
                let translationName: String
                if let translation = try? TranslationDatabase.shared.getTranslation(id: set.translationId) {
                    translationName = translation.abbreviation
                } else {
                    translationName = set.translationId
                }

                allHighlightSets.append(HighlightSetDisplay(
                    id: set.id,
                    set: set,
                    module: row.module,
                    translationName: translationName,
                    highlightCount: row.count,
                    librarySetID: row.librarySetID
                ))
            }
        } catch {
            print("Failed to load highlight sets: \(error)")
        }
        snapshot.highlightSets = allHighlightSets.sorted { $0.set.name < $1.set.name }

        snapshot.modules = allModules
        return snapshot
    }

    private func syncAllModules() {
        isSyncing = true
        Task {
            do {
                try await SyncCoordinator.shared.syncNow()
            } catch is CancellationError {
                // Ended by a change of server.
            } catch {
                alertMessage = "Failed to sync: \(error.localizedDescription)"
                showingAlert = true
            }
            await loadModules()
            isSyncing = false
        }
    }

    @MainActor
    private func delete(_ targets: [ModuleDeletion]) {
        guard !isDeleting, !targets.isEmpty else { return }
        isDeleting = true
        libraryRead?.cancel()
        loadGeneration &+= 1  // Discard any read started before the deletion.
        let selectionID = selection?.id
        Task {
            let failures = await Task.detached(priority: .userInitiated) {
                await ModuleDeletion.run(targets) { try await $0.perform() }
            }.value

            // After a failure the rows that stay stay checked, to try again.
            if failures.isEmpty { endSelection(selectionID) }
            selectedCommentarySeries = nil
            selectedDictionarySeries = nil
            // The list stays in place under the overlay until the reload.
            isReloadingAfterDeletion = true
            isDeleting = false
            await loadModules()
            isReloadingAfterDeletion = false
            // An alert here would go with the sheet that is closing.
            if !failures.isEmpty { Notice.say("Module Manager", failures.joined(separator: "\n")) }
        }
    }

    private func resetModule(_ target: ModuleReset) async {
        do {
            try await target.perform(in: database, manager: syncManager)
            await loadModules()
            alertMessage = "Module reset successfully"
            showingAlert = true
        } catch PersonalWriteEnded.wiped {
        } catch {
            alertMessage = "Failed to reset: \(error.localizedDescription)"
            showingAlert = true
        }
    }

    private func saveModuleMetadata(_ module: Module, _ edit: ModuleMetadataEdit) async {
        do {
            print("[ModuleManager] Saving module metadata: id=\(module.id), name=\(module.name), description=\(module.description ?? "nil")")
            try await edit.save(module, in: database, manager: syncManager)
            await loadModules()
            print("[ModuleManager] Module metadata saved successfully")
        } catch PersonalWriteEnded.wiped {
        } catch {
            print("[ModuleManager] Failed to save module metadata: \(error)")
            alertMessage = "Failed to save: \(error.localizedDescription)"
            showingAlert = true
        }
    }

    private func createModule(_ module: Module, since: Int) async {
        do {
            let creation = NewModule(module: module, since: since)
            if module.type == .devotional {
                let store = WritingStore(database: database, manager: syncManager)
                try database.requireClaimed(.devotional)
                try await database.personalWrites.write(since: since) {
                    let created = try await creation.perform(in: database, manager: syncManager)
                    try await store.publish(moduleId: created)
                }
            } else {
                _ = try await creation.perform(in: database, manager: syncManager)
                await syncManager.scheduleLibraryPass()
            }

            await loadModules()
            alertMessage = "Created module: \(module.name)"
            showingAlert = true
        } catch PersonalWriteEnded.wiped {
        } catch {
            alertMessage = "Failed to create module: \(error.localizedDescription)"
            showingAlert = true
        }
    }

    // MARK: - Markdown Import/Export

    private func importMarkdownToModule(moduleId: String, type: ModuleType, since: Int) async {
        do {
            let count: Int
            switch type {
            case .notes:
                let store = NotesStore(database: database, manager: syncManager)
                try database.requireClaimed(.notes)
                count = try await database.personalWrites.write(since: since) {
                    let count = try await MarkdownConverter.importNotesFromMarkdown(
                        pendingMarkdownContent, moduleId: moduleId, store: store, since: since
                    )
                    try await store.publish(moduleId: moduleId)
                    return count
                }
            case .devotional:
                count = try await MarkdownConverter.importDevotionalsFromMarkdown(
                    pendingMarkdownContent, moduleId: moduleId, store: WritingStore(database: database, manager: syncManager),
                    since: since
                )
            default:
                alertMessage = "Markdown import not supported for this module type"
                showingAlert = true
                return
            }

            await loadModules()
            alertMessage = "Imported \(count) entries"
            showingAlert = true
        } catch PersonalWriteEnded.wiped {
        } catch {
            alertMessage = "Import failed: \(error.localizedDescription)"
            showingAlert = true
        }
        pendingMarkdownContent = ""
    }

    private func exportModuleToMarkdown(_ module: Module) async {
        markdownExportGeneration &+= 1
        let generation = markdownExportGeneration
        do {
            let markdown: String
            switch module.type {
            case .notes:
                markdown = try await MarkdownConverter.exportNotesToMarkdown(
                    moduleId: module.id, store: NotesStore(database: database, manager: syncManager)
                )
            case .devotional:
                markdown = try await MarkdownConverter.exportDevotionalsToMarkdown(
                    moduleId: module.id, store: WritingStore(database: database, manager: syncManager)
                )
            default:
                alertMessage = "Markdown export not supported for this module type"
                showingAlert = true
                return
            }

            guard generation == markdownExportGeneration else { return }
            markdownExportData = markdown
            markdownExportFilename = module.type == .devotional
                ? "\(DevotionalPickerView.displayName(of: module)).md"
                : "\(module.name).md"
            moduleForMarkdownExport = module
            showingMarkdownExportPicker = true
        } catch {
            guard generation == markdownExportGeneration else { return }
            alertMessage = "Export failed: \(error.localizedDescription)"
            showingAlert = true
        }
    }

    private func handleMarkdownExportResult(_ result: Result<URL, Error>) {
        switch result {
        case .success:
            alertMessage = "Markdown exported successfully"
            showingAlert = true
        case .failure(let error):
            alertMessage = "Export failed: \(error.localizedDescription)"
            showingAlert = true
        }
        moduleForMarkdownExport = nil
        markdownExportData = ""
    }
}

// MARK: - Supporting Views

struct FilterChip: View {
    let title: String
    let isSelected: Bool
    var color: Color = .accentColor
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            FilterChipLabel(title: title, isSelected: isSelected, color: color)
        }
        .buttonStyle(.plain)
        .accessibilityAddTraits(isSelected ? .isSelected : [])
    }
}

/// A filter chip as the shared tokens draw a selected tile: quiet fill when
/// off; a light accent wash, an accent border and a semibold label when on,
/// so selection never rests on a loud solid colour alone.
struct FilterChipLabel: View {
    let title: String
    var systemImage: String? = nil
    let isSelected: Bool
    var color: Color = .accentColor
    var showsMenuIndicator = false

    var body: some View {
        HStack(spacing: 5) {
            if let systemImage {
                Image(systemName: systemImage)
                    .font(.caption.weight(.semibold))
            }
            Text(title)
            if showsMenuIndicator {
                Image(systemName: "chevron.down")
                    .font(.caption2.weight(.bold))
            }
        }
        .font(.subheadline.weight(isSelected ? .semibold : .regular))
        .foregroundStyle(isSelected ? color : Color.primary)
        .padding(.horizontal, 12)
        .padding(.vertical, 7)
        .background(isSelected ? color.opacity(0.16) : LampTheme.tileFill, in: Capsule())
        .overlay {
            if isSelected {
                Capsule().strokeBorder(color, lineWidth: 1.5)
            }
        }
        .contentShape(Capsule())
    }
}

/// Nil on a browsing row. A nil toggle means neither action is available.
struct ModuleRowSelection {
    let isSelected: Bool
    let toggle: (() -> Void)?
}

/// Only the tile and text are shared with the browsing row. The button
/// owns the entire row, including any passive sync warning.
private struct ModuleSelectionRow<Content: View>: View {
    let selection: ModuleRowSelection
    let missing: MissingModule?
    @ViewBuilder let content: () -> Content

    var body: some View {
        Button {
            selection.toggle?()
        } label: {
            HStack(alignment: .top, spacing: 14) {
                Image(systemName: selection.isSelected ? "checkmark.circle.fill" : "circle")
                    .font(.title2)
                    .foregroundStyle(selection.isSelected ? Color.accentColor : Color.secondary)
                    .frame(height: 48)
                    .accessibilityHidden(true)
                content()
                Spacer(minLength: 0)
                if missing != nil {
                    Image(systemName: "exclamationmark.triangle")
                        .foregroundStyle(.secondary)
                        .accessibilityLabel("Missing from library or could not be checked")
                }
            }
            .padding(.vertical, 4)
            .frame(maxWidth: .infinity, alignment: .leading)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityAddTraits(selection.isSelected ? .isSelected : [])
        .disabled(selection.toggle == nil)
        .opacity(selection.toggle == nil ? 0.5 : 1)
    }
}

struct ModuleRow: View {
    let module: DisplayModule
    /// Not found in the library by the last sync.
    var missing: MissingModule? = nil
    var onEdit: (() -> Void)? = nil
    var onMarkdownExport: (() -> Void)? = nil
    /// Sends the module to someone, as a `.lamp` (`ModuleSharing`).
    var onShare: (() -> Void)? = nil
    var onDelete: (() -> Void)? = nil
    var onReset: (() -> Void)? = nil
    var onSync: (() -> Void)? = nil

    var onOpen: (() -> Void)? = nil
    var selection: ModuleRowSelection? = nil

    @State private var showingDeleteConfirmation: Bool = false
    @State private var showingResetConfirmation: Bool = false
    /// What the open question asks about. The row can be given a newer
    /// list's while it waits.
    @State private var confirming: (() -> Void)?
    @State private var showingInfo = false

    private var supportsMarkdownExport: Bool {
        !module.isBundled && (module.type == .notes || module.type == .devotional)
    }

    private var meta: [String] {
        var parts: [String] = []
        // A translation's abbreviation is on its tile.
        if module.type != .translation, let version = module.version, let first = version.first, first.isNumber {
            parts.append("Version \(version)")
        }
        if let count = module.entryCount {
            parts.append(ModuleListStyle.countText(count, for: module.type))
        }
        if module.isEditable { parts.append("Editable") }
        return parts
    }

    @ViewBuilder
    private var label: some View {
        ModuleTile(type: module.type, abbreviation: module.type == .translation ? module.version : nil)
        ModuleRowText(
            title: module.name,
            meta: meta,
            isBundled: module.isBundled,
            description: module.description,
            isStrongsTagged: module.isStrongsTagged,
            heldItemsCaption: module.heldItemsCaption
        )
    }

    var body: some View {
        if let selection {
            ModuleSelectionRow(selection: selection, missing: missing) { label }
        } else {
            browsingRow
                .contentShape(Rectangle())
                .onTapGesture { onOpen?() }
        }
    }

    private var browsingRow: some View {
        HStack(alignment: .top, spacing: 14) {
            label
            Spacer(minLength: 0)

            if let missing {
                MissingModuleMark(missing: missing, name: module.name, onDelete: onDelete)
            }

            // Every module has its info; a built-in one has nothing else.
            Menu {
                Button {
                    showingInfo = true
                } label: {
                    Label("Info", systemImage: "info.circle")
                }

                if module.isEditable, onEdit != nil {
                    Button {
                        onEdit?()
                    } label: {
                        Label("Edit", systemImage: "pencil")
                    }
                }

                if onSync != nil {
                    Button {
                        onSync?()
                    } label: {
                        Label("Sync", systemImage: "arrow.triangle.2.circlepath")
                    }
                }

                if let onShare {
                    Button {
                        onShare()
                    } label: {
                        Label("Share", systemImage: "square.and.arrow.up")
                    }
                }

                if supportsMarkdownExport, onMarkdownExport != nil {
                    Divider()

                    Button {
                        onMarkdownExport?()
                    } label: {
                        Label("Export (Markdown)", systemImage: "square.and.arrow.up")
                    }
                }

                // Reset for a default collection, Delete for others
                if module.isDefaultCollection {
                    if onReset != nil {
                        Divider()

                        Button(role: .destructive) {
                            confirming = onReset
                            showingResetConfirmation = true
                        } label: {
                            Label("Reset", systemImage: "arrow.counterclockwise")
                        }
                    }
                } else if onDelete != nil {
                    Divider()

                    Button(role: .destructive) {
                        confirming = onDelete
                        showingDeleteConfirmation = true
                    } label: {
                        Label("Delete", systemImage: "trash")
                    }
                }
            } label: {
                Image(systemName: "ellipsis")
                    .font(.title3)
                    .foregroundColor(Color(uiColor: .label))
                    .padding(8)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.borderless)
        }
        .padding(.vertical, 4)
        .lampSheet(isPresented: $showingInfo) {
            ModuleInfoSheet(module: module)
        }
        .confirmationDialog(
            "Delete Module",
            isPresented: $showingDeleteConfirmation,
            titleVisibility: .visible
        ) {
            Button("Delete", role: .destructive) {
                confirming?()
            }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("Delete \"\(module.name)\"?\n\nThis will permanently delete the module and all its entries. This cannot be undone.")
        }
        .confirmationDialog(
            "Reset Module",
            isPresented: $showingResetConfirmation,
            titleVisibility: .visible
        ) {
            Button("Reset", role: .destructive) {
                confirming?()
            }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("Reset \"\(module.name)\"?\n\nThis will delete all entries in this module. The module itself will be kept. This cannot be undone.")
        }
    }
}

// MARK: - Module List Pieces

enum ModuleListStyle {
    /// Each kind's colour, as search marks results by kind.
    static func color(for type: ModuleType) -> Color {
        switch type {
        case .translation: return .gray
        case .notes: return .blue
        case .commentary: return .green
        case .book: return .brown
        case .devotional: return .orange
        case .dictionary: return .purple
        case .plan: return .teal
        case .highlights: return .yellow
        case .quiz: return .indigo
        }
    }

    static func symbol(for type: ModuleType) -> String {
        switch type {
        case .translation: return "book.closed.fill"
        case .notes: return "note.text"
        case .commentary: return "text.book.closed.fill"
        case .book: return "book.fill"
        case .devotional: return "pencil.line"
        case .dictionary: return "character.book.closed.fill"
        case .plan: return "calendar"
        case .highlights: return "highlighter"
        case .quiz: return "questionmark.bubble.fill"
        }
    }

    /// "31,086 verses", "5,624 entries": what a module's count counts.
    static func countText(_ count: Int, for type: ModuleType) -> String {
        let number = count.formatted()
        switch type {
        case .translation: return count == 1 ? "1 verse" : "\(number) verses"
        case .book: return count == 1 ? "1 section" : "\(number) sections"
        case .notes: return count == 1 ? "1 note" : "\(number) notes"
        case .devotional: return count == 1 ? "1 writing" : "\(number) writings"
        default: return count == 1 ? "1 entry" : "\(number) entries"
        }
    }
}

/// A module's mark at the head of its row: a translation's abbreviation set
/// in serif, as a Bible's spine carries it, or the glyph for its kind.
struct ModuleTile: View {
    let type: ModuleType
    var abbreviation: String? = nil

    private var shownAbbreviation: String? {
        guard let abbreviation, !abbreviation.isEmpty else { return nil }
        return abbreviation
    }

    var body: some View {
        let color = ModuleListStyle.color(for: type)
        Group {
            if let shown = shownAbbreviation {
                // Set as a Bible's spine is: cream serif capitals on cloth,
                // in the colours of the library's covers.
                let pair = LampArtPalette.pair(for: abbreviation ?? shown)
                Text(shown)
                    .font(.system(size: 14, weight: .semibold, design: .serif))
                    .tracking(0.6)
                    .foregroundStyle(Color(red: 0.99, green: 0.95, blue: 0.86))
                    .lineLimit(1)
                    .minimumScaleFactor(0.55)
                    .padding(.horizontal, 5)
                    .frame(width: 48, height: 48)
                    .background(
                        LinearGradient(colors: [pair.top, pair.bottom], startPoint: .top, endPoint: .bottom),
                        in: RoundedRectangle(cornerRadius: LampTheme.Radius.tile, style: .continuous)
                    )
            } else {
                Image(systemName: ModuleListStyle.symbol(for: type))
                    .font(.system(size: 19, weight: .semibold))
                    .foregroundStyle(color)
                    .frame(width: 48, height: 48)
                    .background(color.opacity(0.16), in: RoundedRectangle(cornerRadius: LampTheme.Radius.tile, style: .continuous))
            }
        }
        .accessibilityHidden(true)
    }
}

/// A module row's words: its name, a line of facts, where it came from, and
/// its description.
struct ModuleRowText: View {
    let title: String
    let meta: [String]
    let isBundled: Bool
    let description: String?
    var isStrongsTagged = false

    var heldItemsCaption: String?

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack(alignment: .firstTextBaseline, spacing: 6) {
                Text(title)
                    .font(.headline)
                    .foregroundStyle(.primary)
                    .fixedSize(horizontal: false, vertical: true)
                if isStrongsTagged {
                    StrongsBadge()
                }
            }
            HStack(spacing: 5) {
                if !meta.isEmpty {
                    Text(verbatim: meta.joined(separator: " · "))
                    Text(verbatim: "·")
                }
                Label(isBundled ? "Built in" : "Yours", systemImage: isBundled ? "checkmark.seal.fill" : "person.crop.circle.fill")
                    .labelStyle(ModuleSourceLabelStyle())
            }
            .font(.subheadline)
            .foregroundStyle(Color.primary.opacity(0.7))
            .lineLimit(1)
            .minimumScaleFactor(0.85)
            if let heldItemsCaption {
                Text(heldItemsCaption)
                    .font(.footnote)
                    .foregroundStyle(LampTheme.caption)
            }
            // A step below the facts: smaller and in the caption grey, so the
            // names and counts lead and the description is there to consult.
            if let description, !description.isEmpty {
                Text(description)
                    .font(.footnote)
                    .foregroundStyle(LampTheme.caption)
                    .lineLimit(2)
                    .padding(.top, 1)
            }
        }
        // The row's separator starts under the name, not the tile.
        .alignmentGuide(.listRowSeparatorLeading) { $0[.leading] }
    }
}

/// Marks a translation whose words carry Strong's numbers, which its name no
/// longer says: the ones the word analysis, a Strong's search and a tapped
/// word's lexicon entry can read.
struct StrongsBadge: View {
    var body: some View {
        Text("Strong’s")
            .font(.caption.weight(.semibold))
            .foregroundStyle(Color.primary.opacity(0.7))
            .padding(.horizontal, 7)
            .padding(.vertical, 2)
            .background(LampTheme.tileFill, in: Capsule())
            .fixedSize()
            .accessibilityLabel("Tagged with Strong’s numbers")
    }
}

private struct ModuleSourceLabelStyle: LabelStyle {
    func makeBody(configuration: LabelStyleConfiguration) -> some View {
        HStack(spacing: 3) {
            configuration.icon
                .font(.caption)
            configuration.title
        }
    }
}

// MARK: - Highlight Set Module Row

struct HighlightSetModuleRow: View {
    let highlightSet: HighlightSetDisplay
    var onEdit: (() -> Void)?
    var onDelete: (() -> Void)?
    var missing: MissingModule? = nil

    var selection: ModuleRowSelection? = nil

    @State private var showingDeleteConfirmation: Bool = false
    /// As in `ModuleRow`.
    @State private var confirming: (() -> Void)?

    @ViewBuilder
    private var label: some View {
        ModuleTile(type: .highlights)
        ModuleRowText(
            title: highlightSet.set.name,
            meta: [highlightSet.translationName, highlightSet.highlightCount == 1 ? "1 highlight" : "\(highlightSet.highlightCount) highlights"],
            isBundled: false,
            description: highlightSet.set.description
        )
    }

    var body: some View {
        if let selection {
            ModuleSelectionRow(selection: selection, missing: missing) { label }
        } else {
            browsingRow
        }
    }

    private var browsingRow: some View {
        HStack(alignment: .top, spacing: 14) {
            label
            Spacer()

            if let missing {
                MissingModuleMark(missing: missing, name: highlightSet.set.name, onDelete: onDelete)
            }

            if onEdit != nil || onDelete != nil {
                Menu {
                    if let onEdit = onEdit {
                        Button {
                            onEdit()
                        } label: {
                            Label("Edit", systemImage: "pencil")
                        }
                    }

                    if onDelete != nil {
                        Button(role: .destructive) {
                            confirming = onDelete
                            showingDeleteConfirmation = true
                        } label: {
                            Label("Delete", systemImage: "trash")
                        }
                    }
                } label: {
                    Image(systemName: "ellipsis")
                        .font(.title3)
                        .foregroundColor(Color(uiColor: .label))
                        .padding(8)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.borderless)
            }
        }
        .padding(.vertical, 4)
        .confirmationDialog(
            "Delete Highlight Set",
            isPresented: $showingDeleteConfirmation,
            titleVisibility: .visible
        ) {
            Button("Delete", role: .destructive) {
                confirming?()
            }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("Delete \"\(highlightSet.set.name)\"?\n\nThis will permanently delete all highlights in this set. This cannot be undone.")
        }
    }
}

// MARK: - Plan Row

struct PlanRow: View {
    let plan: Plan
    var isBundled: Bool = true
    var onShare: (() -> Void)? = nil
    var onDelete: (() -> Void)? = nil
    var missing: MissingModule? = nil

    var selection: ModuleRowSelection? = nil

    @State private var showingDeleteConfirmation: Bool = false

    @ViewBuilder
    private var label: some View {
        ModuleTile(type: .plan)
        ModuleRowText(
            title: plan.name,
            meta: ["Reading Plan"] + (plan.duration.map { ["\($0) days"] } ?? []),
            isBundled: isBundled,
            description: plan.planDescription
        )
    }

    var body: some View {
        if let selection {
            ModuleSelectionRow(selection: selection, missing: missing) { label }
        } else {
            browsingRow
        }
    }

    private var browsingRow: some View {
        HStack(alignment: .top, spacing: 14) {
            label
            Spacer(minLength: 0)

            if let missing {
                MissingModuleMark(missing: missing, name: plan.name, onDelete: onDelete)
            }

            if !isBundled, onShare != nil || onDelete != nil {
                Menu {
                    if let onShare {
                        Button("Share", systemImage: "square.and.arrow.up", action: onShare)
                    }
                    if onDelete != nil {
                        Button(role: .destructive) {
                            showingDeleteConfirmation = true
                        } label: {
                            Label("Delete", systemImage: "trash")
                        }
                    }
                } label: {
                    Image(systemName: "ellipsis")
                        .font(.title3)
                        .foregroundColor(Color(uiColor: .label))
                        .padding(8)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.borderless)
            }
        }
        .padding(.vertical, 4)
        .confirmationDialog(
            "Delete Plan",
            isPresented: $showingDeleteConfirmation,
            titleVisibility: .visible
        ) {
            Button("Delete", role: .destructive) {
                onDelete?()
            }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("Delete \"\(plan.name)\"?\n\nThis will permanently delete this reading plan. This cannot be undone.")
        }
    }
}

/// The menu and missing-module mark are siblings of the detail button,
/// so using either leaves the detail sheet closed.
private struct ModuleDetailRow<Content: View>: View {
    let onOpen: () -> Void
    let onShare: (() -> Void)?
    let shareTitle: LocalizedStringKey
    let missing: MissingModule?
    let missingName: String?
    var selection: ModuleRowSelection? = nil
    @ViewBuilder let content: () -> Content

    var body: some View {
        if let selection {
            ModuleSelectionRow(selection: selection, missing: missing, content: content)
        } else {
            browsingRow
        }
    }

    private var browsingRow: some View {
        HStack(alignment: .top, spacing: 14) {
            Button(action: onOpen) {
                HStack(alignment: .top, spacing: 14) {
                    content()
                    Spacer(minLength: 0)
                    // With a menu beside it, the menu takes the chevron's
                    // place, as on the other rows: a tap still opens it.
                    if onShare == nil {
                        Image(systemName: "chevron.right")
                            .font(.subheadline.weight(.semibold))
                            .foregroundStyle(.secondary)
                            .padding(.top, 12)
                    }
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)

            if let missing {
                MissingModuleMark(missing: missing, name: missingName ?? missing.fileName)
            }
            if let onShare {
                Menu {
                    Button(shareTitle, systemImage: "square.and.arrow.up", action: onShare)
                } label: {
                    Image(systemName: "ellipsis")
                        .font(.title3)
                        .foregroundColor(Color(uiColor: .label))
                        .padding(8)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.borderless)
            }
        }
        .padding(.vertical, 4)
    }
}

struct QuizRow: View {
    let quiz: QuizModule
    let isBundled: Bool
    let missing: MissingModule?
    let onShare: (() -> Void)?
    let onOpen: () -> Void

    var selection: ModuleRowSelection? = nil

    var body: some View {
        let ageGroupCount = quiz.ageGroups.count
        ModuleDetailRow(
            onOpen: onOpen, onShare: onShare, shareTitle: "Share",
            missing: missing, missingName: quiz.name, selection: selection
        ) {
            ModuleTile(type: .quiz)
            ModuleRowText(
                title: quiz.name,
                meta: ["Quiz"] + (ageGroupCount > 0 ? ["\(ageGroupCount) age group\(ageGroupCount == 1 ? "" : "s")"] : []),
                isBundled: isBundled,
                description: quiz.description
            )
        }
    }
}

struct QuizDetailView: View {
    let quiz: QuizModule
    let isBundled: Bool
    @Environment(\.dismiss) var dismiss

    @State private var ageGroupLabels: [String] = []
    @State private var questionCount: Int = 0
    @State private var availableDays: [Int] = []

    private func formatAgeGroup(_ key: String) -> String {
        if let group = quiz.ageGroups.first(where: { $0.id == key }) {
            return group.label
        }
        return key.replacingOccurrences(of: "_", with: " ").capitalized
    }

    var body: some View {
        NavigationStack {
            Form {
                Section("Overview") {
                    LabeledContent("Name", value: quiz.name)
                    if let description = quiz.description, !description.isEmpty {
                        LabeledContent("Description", value: description)
                    }
                    if let questionsPerReading = quiz.questionsPerReading {
                        LabeledContent("Questions per Reading", value: "\(questionsPerReading)")
                    }
                    LabeledContent("Total Questions", value: "\(questionCount)")
                    LabeledContent("Days Available", value: "\(availableDays.count)")
                }

                Section("Age Groups") {
                    ForEach(ageGroupLabels, id: \.self) { label in
                        Text(label)
                    }
                }
            }
            .navigationTitle(quiz.name)
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Done") { dismiss() }
                }
            }
            .task(id: LampExactID("\(isBundled):\(quiz.id)")) {
                let details = await Self.readDetails(id: quiz.id, isBundled: isBundled)
                guard !Task.isCancelled else { return }
                ageGroupLabels = details.groups.map { formatAgeGroup($0) }
                questionCount = details.count
                availableDays = details.days
            }
        }
    }

    @concurrent nonisolated private static func readDetails(
        id: String, isBundled: Bool
    ) async -> (groups: [String], count: Int, days: [Int]) {
        let db: QuizReads = isBundled ? .bundled : ModuleDatabase.shared.quizzes
        return ((try? db.getQuizQuestionAgeGroups(moduleId: id)) ?? [],
                (try? db.getQuizQuestionCount(moduleId: id)) ?? 0,
                (try? db.getQuizDays(moduleId: id)) ?? [])
    }
}

// MARK: - Module Type Extension

extension ModuleType {
    var displayName: String {
        switch self {
        case .translation: return "Translation"
        case .dictionary: return "Dictionary"
        case .commentary: return "Commentary"
        case .book: return "Book"
        case .devotional: return "Writing"
        case .notes: return "Notes"
        case .plan: return "Plan"
        case .highlights: return "Highlights"
        case .quiz: return "Quiz"
        }
    }
}

// MARK: - Markdown Export Document

struct MarkdownExportDocument: FileDocument {
    static var readableContentTypes: [UTType] { [.text, .plainText] }

    let content: String

    init(content: String) {
        self.content = content
    }

    init(configuration: ReadConfiguration) throws {
        if let data = configuration.file.regularFileContents {
            content = String(data: data, encoding: .utf8) ?? ""
        } else {
            content = ""
        }
    }

    func fileWrapper(configuration: WriteConfiguration) throws -> FileWrapper {
        let data = content.data(using: .utf8) ?? Data()
        return FileWrapper(regularFileWithContents: data)
    }
}

// MARK: - Markdown Import Module Selector

struct MarkdownImportModuleSelectorView: View {
    let markdownContent: String
    let modules: [Module]
    var onImport: ((String, ModuleType) -> Void)?
    /// What this device had ended as the sheet opened.
    @State private var since = ModuleDatabase.shared.personalWrites.count

    @Environment(\.dismiss) private var dismiss
    @State private var selectedModuleId: String = ""
    @State private var createNewModule: Bool = false
    @State private var newModuleName: String = ""
    @State private var newModuleType: ModuleType = .notes
    /// Why the module wasn't made, with the text still here to import.
    @State private var refusal: String?

    var database = ModuleDatabase.shared

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    Toggle("Create new module", isOn: $createNewModule)
                } footer: {
                    if let refusal { Text(refusal).foregroundStyle(.red) }
                }

                if createNewModule {
                    Section("New Module") {
                        TextField("Module Name", text: $newModuleName)

                        Picker("Type", selection: $newModuleType) {
                            Text("Notes").tag(ModuleType.notes)
                            Text("Writing").tag(ModuleType.devotional)
                        }
                    }
                } else {
                    Section("Select Module") {
                        if modules.isEmpty {
                            Text("No compatible modules found")
                                .foregroundStyle(.secondary)
                        } else {
                            ForEach(Array(modules.enumerated()), id: \.element.id) { index, module in
                                Button {
                                    selectedModuleId = module.id
                                } label: {
                                    HStack {
                                        VStack(alignment: .leading) {
                                            Text(module.name)
                                                .foregroundColor(.primary)
                                            Text(module.type.displayName)
                                                .font(.caption)
                                                .foregroundStyle(.secondary)
                                        }
                                        Spacer()
                                        if selectedModuleId == module.id {
                                            Image(systemName: "checkmark")
                                                .foregroundColor(.accentColor)
                                        }
                                    }
                                }
                                .listRowSeparator(index == modules.count - 1 ? .hidden : .visible, edges: .bottom)
                            }
                        }
                    }
                }

                Section {
                    Text("Preview: \(markdownContent.prefix(200))...")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }
            .navigationTitle("Import Markdown")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel") {
                        dismiss()
                    }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Import") {
                        Task { await performImport() }
                    }
                    .disabled(!canImport)
                }
            }
        }
        .staysForLinks()
    }

    private var canImport: Bool {
        if createNewModule {
            return !newModuleName.trimmingCharacters(in: .whitespaces).isEmpty
        } else {
            return !selectedModuleId.isEmpty
        }
    }

    private func performImport() async {
        if createNewModule {
            let trimmedName = newModuleName.trimmingCharacters(in: .whitespaces)
            let moduleId = trimmedName
                .lowercased()
                .replacingOccurrences(of: " ", with: "-")
                .replacingOccurrences(of: "[^a-z0-9-]", with: "", options: .regularExpression)

            let module = Module(
                id: moduleId,
                type: newModuleType,
                name: trimmedName,
                description: nil,
                filePath: "\(moduleId).json",
                isEditable: true
            )
            do {
                let createdID = try await NewModule(module: module, since: since).perform(in: database, manager: .shared)
                onImport?(createdID, newModuleType)
            } catch let error as ModuleDatabase.KindNotReady {
                refusal = error.localizedDescription
                return
            } catch {
                print("Failed to create module: \(error)")
            }
        } else if let module = modules.first(where: { $0.id == selectedModuleId }) {
            onImport?(selectedModuleId, module.type)
        }
        dismiss()
    }
}

// MARK: - Commentary Series Row

struct CommentarySeriesRow: View {
    let series: CommentarySeriesGroup
    var missing: MissingModule? = nil

    let onShare: (() -> Void)?
    let onOpen: () -> Void

    var selection: ModuleRowSelection? = nil

    var body: some View {
        ModuleDetailRow(
            onOpen: onOpen, onShare: onShare, shareTitle: "Share Series",
            missing: missing, missingName: nil, selection: selection
        ) {
            ModuleTile(type: .commentary, abbreviation: series.abbreviation)
            ModuleRowText(
                title: series.displayName,
                meta: ["Commentary", series.bookCount == 1 ? "1 book" : "\(series.bookCount) books"],
                isBundled: series.isBundled,
                description: series.publisher ?? series.bookNames
            )
        }
    }
}

// MARK: - Commentary Series Detail View

struct CommentarySeriesDetailView: View {
    let series: CommentarySeriesGroup
    var onDelete: ((CommentaryBook) -> Void)?

    @Environment(\.dismiss) private var dismiss
    @State private var bookToDelete: CommentaryBook? = nil

    var body: some View {
        NavigationStack {
            List {
                // Series metadata header section
                Section {
                    seriesHeaderView
                }

                // Books section
                Section(header: Text("Volumes (\(series.bookCount))")) {
                    ForEach(Array(series.books.enumerated()), id: \.element.id) { index, book in
                        // A series installed as one file holds every volume:
                        // shared from any of them, it goes whole, and says so.
                        let wholeSeries = series.books.filter { LampExactID.same($0.moduleId, book.moduleId) }.count > 1
                        CommentaryBookRow(
                            book: book, bookName: series.bookName(for: book), sharesWholeSeries: wholeSeries,
                            onShare: ModuleSharePresenter.action(
                                moduleID: book.moduleId, type: .commentary,
                                name: wholeSeries ? series.displayName : book.title ?? series.displayName,
                                isBundled: series.isBundled
                            ),
                            onDelete: onDelete != nil ? { bookToDelete = book } : nil
                        )
                        .listRowSeparator(index == series.books.count - 1 ? .hidden : .visible, edges: .bottom)
                    }
                }
            }
            .listStyle(.insetGrouped)
            .navigationTitle(series.displayName)
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button {
                        dismiss()
                    } label: {
                        Image(systemName: "xmark")
                    }
                }
            }
            .confirmationDialog(
                "Delete Commentary Book",
                isPresented: Binding(
                    get: { bookToDelete != nil },
                    set: { if !$0 { bookToDelete = nil } }
                ),
                titleVisibility: .visible
            ) {
                Button("Delete", role: .destructive) {
                    if let book = bookToDelete {
                        onDelete?(book)
                    }
                    bookToDelete = nil
                }
                Button("Cancel", role: .cancel) {
                    bookToDelete = nil
                }
            } message: {
                if let book = bookToDelete {
                    let bookName = series.bookName(for: book)
                    Text("Delete \"\(bookName)\" from \(series.displayName)?\n\nThis will permanently delete this commentary book. This cannot be undone.")
                }
            }
        }
    }

    @ViewBuilder
    private var seriesHeaderView: some View {
        VStack(alignment: .leading, spacing: 12) {
            // Title and abbreviation
            HStack(alignment: .firstTextBaseline, spacing: 8) {
                Text(series.displayName)
                    .font(.title2)
                    .fontWeight(.semibold)
                if let abbrev = series.abbreviation {
                    Text("(\(abbrev))")
                        .font(.title3)
                        .foregroundStyle(.secondary)
                }
            }

            // Badges row
            HStack(spacing: 8) {
                // Source badge
                Text(series.isBundled ? "Built In" : "User")
                    .font(.caption2)
                    .fontWeight(.medium)
                    .foregroundStyle(.white)
                    .padding(.horizontal, 8)
                    .padding(.vertical, 4)
                    .background(series.isBundled ? Color.purple : Color.green)
                    .clipShape(Capsule())

                // Testament badge
                if let testament = series.series?.testament {
                    let testamentLabel = testament == "OT" ? "Old Testament" :
                                         testament == "NT" ? "New Testament" : "Both Testaments"
                    Text(testamentLabel)
                        .font(.caption2)
                        .fontWeight(.medium)
                        .foregroundStyle(.primary)
                        .padding(.horizontal, 8)
                        .padding(.vertical, 4)
                        .background(Color.secondary.opacity(0.2))
                        .clipShape(Capsule())
                }
            }

            // Description
            if let description = series.series?.seriesDescription, !description.isEmpty {
                Text(description)
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
            }

            // Metadata grid
            VStack(alignment: .leading, spacing: 6) {
                if let publisher = series.publisher {
                    SeriesMetadataRow(label: "Publisher", value: publisher)
                }
                if let editor = series.editor {
                    SeriesMetadataRow(label: "Editor", value: editor)
                }
                if let language = series.series?.language {
                    SeriesMetadataRow(label: "Language", value: language.uppercased())
                }
                if let website = series.series?.website {
                    SeriesMetadataRow(label: "Website", value: website)
                }
            }
            .padding(.top, 4)
        }
        .padding(.vertical, 8)
    }
}

// MARK: - Series Metadata Row

struct SeriesMetadataRow: View {
    let label: String
    let value: String

    var body: some View {
        HStack(alignment: .top, spacing: 8) {
            Text(label)
                .font(.caption)
                .foregroundStyle(.tertiary)
                .frame(width: 70, alignment: .trailing)
            Text(value)
                .font(.caption)
                .foregroundStyle(.secondary)
            Spacer()
        }
    }
}

// MARK: - Commentary Book Row

struct CommentaryBookRow: View {
    let book: CommentaryBook
    let bookName: String
    /// The volume is one of a series installed as one file, which Share
    /// sends whole.
    var sharesWholeSeries = false
    var onShare: (() -> Void)? = nil
    var onDelete: (() -> Void)?

    var body: some View {
        HStack {
            VStack(alignment: .leading, spacing: 4) {
                Text(bookName)
                    .font(.headline)

                if let title = book.title {
                    Text(title)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }

                HStack(spacing: 8) {
                    if let author = book.author {
                        Text(author)
                            .font(.caption)
                            .foregroundStyle(.tertiary)
                    }
                    if let year = book.year {
                        Text(String(year))
                            .font(.caption)
                            .foregroundStyle(.tertiary)
                    }
                }
            }

            Spacer()

            if onShare != nil || onDelete != nil {
                Menu {
                    if let onShare {
                        Button {
                            onShare()
                        } label: {
                            Label(sharesWholeSeries ? "Share Series" : "Share", systemImage: "square.and.arrow.up")
                        }
                    }
                    if let onDelete {
                        Button(role: .destructive) {
                            onDelete()
                        } label: {
                            Label("Delete", systemImage: "trash")
                        }
                    }
                } label: {
                    Image(systemName: "ellipsis")
                        .font(.title3)
                        .foregroundColor(Color(uiColor: .label))
                        .padding(8)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.borderless)
            }
        }
        .padding(.vertical, 4)
    }
}

// MARK: - Dictionary Series Row

struct DictionarySeriesRow: View {
    let series: DictionarySeriesGroup
    var missing: MissingModule? = nil
    /// The member that is missing, by name: the rest of the series is there.
    var missingName: String? = nil

    let onShare: (() -> Void)?
    let onOpen: () -> Void

    var selection: ModuleRowSelection? = nil

    var body: some View {
        ModuleDetailRow(
            onOpen: onOpen, onShare: onShare, shareTitle: "Share Series",
            missing: missing, missingName: missingName, selection: selection
        ) {
            ModuleTile(type: .dictionary)
            ModuleRowText(
                title: series.displayName,
                meta: ["Dictionary", series.moduleCount == 1 ? "1 module" : "\(series.moduleCount) modules"],
                isBundled: series.modules.allSatisfy { $0.isBundled },
                description: series.moduleNames
            )
        }
    }
}

// MARK: - Dictionary Series Detail View

struct DictionarySeriesDetailView: View {
    let series: DictionarySeriesGroup
    var onDelete: ((DisplayModule) -> Void)?

    @Environment(\.dismiss) private var dismiss
    @State private var selectedDictionary: DisplayModule?
    @State private var moduleToDelete: DisplayModule? = nil

    var body: some View {
        NavigationStack {
            List {
                ForEach(Array(series.modules.enumerated()), id: \.element.exactID) { index, module in
                    DictionaryModuleRow(module: module, onOpen: { selectedDictionary = module }, onDelete: onDelete == nil ? nil : {
                        moduleToDelete = module
                    })
                    .listRowSeparator(index == series.modules.count - 1 ? .hidden : .visible, edges: .bottom)
                }
            }
            .listStyle(.plain)
            .navigationTitle(series.displayName)
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button {
                        dismiss()
                    } label: {
                        Image(systemName: "xmark")
                    }
                }
            }
            .dictionaryBrowseSheet($selectedDictionary)
            .confirmationDialog(
                "Delete Dictionary",
                isPresented: Binding(
                    get: { moduleToDelete != nil },
                    set: { if !$0 { moduleToDelete = nil } }
                ),
                titleVisibility: .visible
            ) {
                Button("Delete", role: .destructive) {
                    if let module = moduleToDelete {
                        onDelete?(module)
                    }
                    moduleToDelete = nil
                }
                Button("Cancel", role: .cancel) {
                    moduleToDelete = nil
                }
            } message: {
                if let module = moduleToDelete {
                    Text("Delete \"\(module.name)\"?\n\nThis will permanently delete this dictionary and all its entries. This cannot be undone.")
                }
            }
        }
    }
}

// MARK: - Dictionary Module Row (for series detail view)

struct DictionaryModuleRow: View {
    let module: DisplayModule
    let onOpen: () -> Void
    var onDelete: (() -> Void)? = nil

    private var details: some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(module.name)
                .font(.headline)
            HStack(spacing: 6) {
                // Source badge
                Text(module.isBundled ? "Built In" : "User")
                    .font(.caption2)
                    .fontWeight(.medium)
                    .foregroundStyle(.white)
                    .padding(.horizontal, 6)
                    .padding(.vertical, 2)
                    .background(module.isBundled ? Color.purple : Color.green)
                    .clipShape(Capsule())
                if let count = module.entryCount {
                    Text("\(count) entries")
                        .font(.caption)
                        .foregroundStyle(.tertiary)
                }
            }
            if let description = module.description, !description.isEmpty {
                Text(description)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .lineLimit(2)
            }
        }
    }

    var body: some View {
        HStack {
            if module.hasDictionaryArticles {
                Button(action: onOpen) {
                    details.frame(maxWidth: .infinity, alignment: .leading).contentShape(Rectangle())
                }
                .buttonStyle(.plain)
            } else {
                details
                Spacer()
            }

            if !module.isBundled {
                Menu {
                    Button {
                        ModuleSharePresenter.share(
                            moduleID: module.id, type: module.type, name: module.name
                        )
                    } label: {
                        Label("Share", systemImage: "square.and.arrow.up")
                    }
                    if let onDelete {
                        Button(role: .destructive, action: onDelete) {
                            Label("Delete", systemImage: "trash")
                        }
                    }
                } label: {
                    Image(systemName: "ellipsis")
                        .font(.title3)
                        .foregroundColor(Color(uiColor: .label))
                        .padding(8)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.borderless)
            }
        }
        .padding(.vertical, 4)
    }
}

// MARK: - Create Module View

struct CreateModuleView: View {
    var onCreate: ((Module, _ since: Int) -> Void)?
    var onCreateHighlightSet: ((HighlightSet) -> Void)?
    /// What this device had ended as the sheet opened.
    @State private var since = ModuleDatabase.shared.personalWrites.count

    @Environment(\.dismiss) private var dismiss
    @State private var moduleName: String = ""
    @State private var moduleDescription: String = ""
    @State private var moduleType: ModuleType = .notes
    @State private var creation: Task<Void, Never>?
    @State private var creationError: String?
    @State private var selectedTranslationId: String = ""
    @State private var translations: [TranslationModule] = []

    private var canCreate: Bool {
        let hasName = !moduleName.trimmingCharacters(in: .whitespaces).isEmpty
        if moduleType == .highlights {
            return hasName && !selectedTranslationId.isEmpty
        }
        return hasName
    }

    private var selectedTranslationAbbrev: String {
        translations.first { $0.id == selectedTranslationId }?.abbreviation.uppercased() ?? ""
    }

    var body: some View {
        NavigationStack {
            Form {
                if let creationError {
                    Section { Text(creationError) }
                }
                Section("Module Details") {
                    Picker("Type", selection: $moduleType) {
                        Text("Notes").tag(ModuleType.notes)
                        Text("Writing").tag(ModuleType.devotional)
                        Text("Highlights").tag(ModuleType.highlights)
                    }

                    // Show translation picker for highlights
                    if moduleType == .highlights {
                        if translations.isEmpty {
                            Text("Loading translations...")
                                .foregroundStyle(.secondary)
                        } else {
                            Picker("Translation", selection: $selectedTranslationId) {
                                Text("Select a translation").tag("")
                                TranslationLanguageSections(translations: translations) { items in
                                    ForEach(items, id: \.id) { translation in
                                        Text("\(translation.abbreviation) - \(translation.name)")
                                            .tag(translation.id)
                                    }
                                }
                            }
                        }
                    }

                    TextField("Name", text: $moduleName)

                    TextField("Description (optional)", text: $moduleDescription)
                }

                Section {
                    if moduleType == .highlights {
                        Text("Create a new highlight set for the selected translation. You can have multiple highlight sets per translation.")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    } else if moduleType == .devotional {
                        Text("Create a new module to store your own devotional content. You can have multiple modules and switch between them.")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    } else {
                        Text("Create a new module to store your own verse-linked bible study notes. You can have multiple modules and switch between them.")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                }
            }
            .disabled(creation != nil && moduleType == .highlights)
            .navigationTitle("Create Module")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel") {
                        creation?.cancel()
                        dismiss()
                    }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Create") {
                        creation = Task {
                            await createModule()
                            creation = nil
                        }
                    }
                    .disabled(!canCreate || creation != nil)
                }
            }
            .task {
                await loadTranslations()
            }
            .onDisappear { creation?.cancel() }
            .onChange(of: moduleName) { creationError = nil }
            .onChange(of: moduleDescription) { creationError = nil }
            .onChange(of: moduleType) { _, newType in
                creationError = nil
                // Auto-fill name with default format for highlights
                if newType == .highlights && moduleName.isEmpty && !selectedTranslationId.isEmpty {
                    moduleName = "My \(selectedTranslationAbbrev) Highlights"
                }
            }
            .onChange(of: selectedTranslationId) { _, newValue in
                creationError = nil
                // Auto-fill name with default format when translation changes
                if moduleType == .highlights && moduleName.isEmpty && !newValue.isEmpty {
                    moduleName = "My \(selectedTranslationAbbrev) Highlights"
                }
            }
        }
        .staysForLinks(whileUnsaved: !(moduleName + moduleDescription).isEmpty)
    }

    private func loadTranslations() async {
        let listed = await Task.detached(priority: .userInitiated) {
            try? TranslationDatabase.shared.getAllTranslations().sorted { $0.abbreviation < $1.abbreviation }
        }.value
        guard !Task.isCancelled, let listed else { return }
        translations = listed
    }

    struct Draft {
        let type: ModuleType
        let name: String
        let description: String

        @MainActor func checkedModule(database: ModuleDatabase, current: () -> Draft) async throws -> Module {
            let base = name.lowercased()
                .replacingOccurrences(of: " ", with: "-")
                .replacingOccurrences(of: "[^a-z0-9-]", with: "", options: .regularExpression)
            // Core chooses the ID under its own lock. Only metadata from
            // this draft is passed to createEditableModule.
            let id = [.notes, .devotional].contains(type) && database.isClaimed(type)
                ? base : try await database.registry.availableID(base: base)
            try Task.checkCancellation()
            let latest = current()
            guard latest.type == type, LampExactID.same(latest.name, name),
                  LampExactID.same(latest.description, description) else {
                throw CreationError.detailsChanged
            }
            return Module(id: id, type: type, name: name, description: description.isEmpty ? nil : description,
                          filePath: "\(id).json", isEditable: true)
        }
    }

    enum CreationError: LocalizedError {
        case detailsChanged

        var errorDescription: String? {
            "The module details changed. Tap Create again to use the new details."
        }
    }

    private var draft: Draft {
        Draft(type: moduleType, name: moduleName.trimmingCharacters(in: .whitespaces),
              description: moduleDescription.trimmingCharacters(in: .whitespaces))
    }

    private func createModule() async {
        creationError = nil
        let request = draft
        do {
            if request.type == .highlights {
                let set = try await HighlightWrites.shared.makeSet(
                    name: request.name, description: request.description.isEmpty ? nil : request.description,
                    translationId: selectedTranslationId, since: since
                )
                onCreateHighlightSet?(set)
            } else {
                let module = try await request.checkedModule(database: .shared) { draft }
                onCreate?(module, since)
            }
            dismiss()
        } catch PersonalWriteEnded.wiped {
            dismiss()
        } catch {
            guard !Task.isCancelled else { return }
            creationError = "Couldn’t create the module. \(error.localizedDescription)"
        }
    }
}

// MARK: - Import Module Sheet

struct ImportModuleSheet: View {
    let modules: [Module]
    var onRequestLampImport: (() -> Void)?
    var onRequestBibleImport: (() -> Void)?
    var onImportMarkdown: ((String, ModuleType, String, _ since: Int) -> Void)?
    var onImportComplete: (() -> Void)?
    var database = ModuleDatabase.shared
    /// What this device had ended as the sheet opened.
    @State private var since = ModuleDatabase.shared.personalWrites.count

    @Environment(\.dismiss) private var dismiss
    @State private var showingMarkdownImporter: Bool = false
    @State private var importType: ModuleType = .notes
    @State private var selectedModuleId: String = ""
    @State private var showingModuleSelector: Bool = false
    @State private var pendingMarkdownContent: String = ""
    /// Why there is nowhere to import Markdown to.
    @State private var refusal: String?

    private var notesModules: [Module] {
        modules.filter { $0.type == .notes && $0.isEditable }
    }

    private var devotionalModules: [Module] {
        modules.filter { $0.type == .devotional }
    }

    var body: some View {
        NavigationStack {
            List {
                // .lamp module import
                Section {
                    Button {
                        onRequestLampImport?()
                    } label: {
                        HStack {
                            Image(systemName: "doc.zipper")
                                .foregroundStyle(.accent)
                                .frame(width: 24)
                            VStack(alignment: .leading, spacing: 2) {
                                Text("Import .lamp Module")
                                    .foregroundStyle(.primary)
                                Text("Import a .lamp file or a .lampbundle of modules")
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                            }
                        }
                    }
                    .buttonStyle(.plain)
                } header: {
                    Text("Module Package")
                }

                Section {
                    Button {
                        onRequestBibleImport?()
                    } label: {
                        HStack {
                            Image(systemName: "text.book.closed")
                                .foregroundStyle(.accent)
                                .frame(width: 24)
                            VStack(alignment: .leading, spacing: 2) {
                                Text("Import a Bible")
                                    .foregroundStyle(.primary)
                                Text("A USFM, OSIS, XML or SWORD Bible you own, as a file, folder or zip")
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                            }
                        }
                    }
                    .buttonStyle(.plain)
                } header: {
                    Text("Bible")
                } footer: {
                    Text("Lamp converts it into a translation in your library. For a SWORD module, choose its zip or folder; a locked one opens with the key you bought. Import only Bibles you have the right to use.")
                }

                // Markdown import
                Section {
                    Button {
                        chooseMarkdown(for: .notes)
                    } label: {
                        HStack {
                            Image(systemName: "note.text")
                                .foregroundStyle(.accent)
                                .frame(width: 24)
                            VStack(alignment: .leading, spacing: 2) {
                                Text("Import Notes from Markdown")
                                    .foregroundStyle(.primary)
                                Text("Import verse-linked study notes")
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                            }
                        }
                    }
                    .buttonStyle(.plain)

                    Button {
                        chooseMarkdown(for: .devotional)
                    } label: {
                        HStack {
                            Image(systemName: "book.closed")
                                .foregroundStyle(.accent)
                                .frame(width: 24)
                            VStack(alignment: .leading, spacing: 2) {
                                Text("Import Writing from Markdown")
                                    .foregroundStyle(.primary)
                                Text("Import writing entries")
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                            }
                        }
                    }
                    .buttonStyle(.plain)
                } header: {
                    Text("Markdown")
                } footer: {
                    VStack(alignment: .leading, spacing: 8) {
                        Text("Supported formats:")
                            .font(.caption)
                            .fontWeight(.medium)

                        Text("• Single .md file with entries separated by ---")
                            .font(.caption)

                        Text("• Directory of .md files (one entry per file)")
                            .font(.caption)

                        Text("\nNotes should have verse references like [John 3:16]. Writing can include YAML frontmatter for metadata (title, date, tags).")
                            .font(.caption)
                    }
                }
            }
            .navigationTitle("Import Module")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel") {
                        dismiss()
                    }
                }
            }
            .fileImporter(
                isPresented: $showingMarkdownImporter,
                allowedContentTypes: [.text, .plainText, .folder],
                allowsMultipleSelection: false
            ) { result in
                handleMarkdownImport(result)
            }
            .alert("Couldn’t Import", isPresented: Binding(get: { refusal != nil }, set: { if !$0 { refusal = nil } })) {
                Button("OK") {}
            } message: {
                Text(refusal ?? "")
            }
            .lampSheet(isPresented: $showingModuleSelector) {
                MarkdownImportModuleSelectorView(
                    markdownContent: pendingMarkdownContent,
                    modules: importType == .notes ? notesModules : devotionalModules,
                    onImport: { moduleId, moduleType in
                        onImportMarkdown?(moduleId, moduleType, pendingMarkdownContent, since)
                        dismiss()
                    }
                )
            }
        }
    }

    /// My Notes and My Writing are always among the modules once their kind is
    /// set up and the library has been read. With neither, no file is asked for.
    private func chooseMarkdown(for type: ModuleType) {
        importType = type
        guard !(type == .notes ? notesModules : devotionalModules).isEmpty else {
            refusal = database.isClaimed(type) ? "Lamp couldn’t read your library. Close Lamp and open it again."
                : ModuleDatabase.KindNotReady(kind: type).notice(holdingText: false)
            return
        }
        showingMarkdownImporter = true
    }

    private func handleMarkdownImport(_ result: Result<[URL], Error>) {
        switch result {
        case .success(let urls):
            guard let url = urls.first else { return }

            guard url.startAccessingSecurityScopedResource() else {
                print("[ImportModuleSheet] Could not access security scoped resource")
                return
            }
            defer { url.stopAccessingSecurityScopedResource() }

            do {
                var isDirectory: ObjCBool = false
                FileManager.default.fileExists(atPath: url.path, isDirectory: &isDirectory)

                let content: String
                if isDirectory.boolValue {
                    // Read all .md files in directory
                    let files = try FileManager.default.contentsOfDirectory(at: url, includingPropertiesForKeys: nil)
                        .filter { $0.pathExtension.lowercased() == "md" }
                        .sorted { $0.lastPathComponent < $1.lastPathComponent }

                    var combinedContent = ""
                    for file in files {
                        let fileContent = try String(contentsOf: file, encoding: .utf8)
                        if !combinedContent.isEmpty {
                            combinedContent += "\n\n---\n\n"
                        }
                        combinedContent += fileContent
                    }
                    content = combinedContent
                } else {
                    content = try String(contentsOf: url, encoding: .utf8)
                }

                pendingMarkdownContent = content

                showingModuleSelector = true
            } catch {
                print("[ImportModuleSheet] Failed to read markdown: \(error)")
            }

        case .failure(let error):
            print("[ImportModuleSheet] File picker error: \(error)")
        }
    }
}

// MARK: - Module Edit Sheet

struct ModuleEditSheet: View {
    @Environment(\.dismiss) var dismiss
    let module: Module
    var onSave: ((Module) -> Void)?

    @State private var moduleName: String = ""
    @State private var moduleDescription: String = ""

    init(module: Module, onSave: ((Module) -> Void)? = nil) {
        self.module = module
        self.onSave = onSave
        _moduleName = State(initialValue: module.name)
        _moduleDescription = State(initialValue: module.description ?? "")
    }

    private var canSave: Bool {
        !moduleName.trimmingCharacters(in: .whitespaces).isEmpty
    }

    var body: some View {
        NavigationStack {
            Form {
                Section("Module Details") {
                    TextField("Name", text: $moduleName)

                    TextField("Description (optional)", text: $moduleDescription)
                }

                Section {
                    HStack {
                        Text("Type")
                        Spacer()
                        Text(module.type.rawValue.capitalized)
                            .foregroundStyle(.secondary)
                    }

                    HStack {
                        Text("ID")
                        Spacer()
                        Text(module.id)
                            .foregroundStyle(.secondary)
                    }
                }
            }
            .navigationTitle("Edit Module")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel") {
                        dismiss()
                    }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Save") {
                        saveModule()
                    }
                    .disabled(!canSave)
                }
            }
        }
        .staysForLinks(whileUnsaved: moduleName != module.name || moduleDescription != (module.description ?? ""))
    }

    private func saveModule() {
        var updatedModule = module
        updatedModule.name = moduleName.trimmingCharacters(in: .whitespaces)
        updatedModule.description = moduleDescription.trimmingCharacters(in: .whitespaces).isEmpty
            ? nil
            : moduleDescription.trimmingCharacters(in: .whitespaces)
        updatedModule.updatedAt = Int(Date().timeIntervalSince1970)

        print("[ModuleEditSheet] Saving module: id=\(updatedModule.id), name=\(updatedModule.name), description=\(updatedModule.description ?? "nil")")
        onSave?(updatedModule)
        dismiss()
    }
}

#Preview {
    ModuleManagerView()
}

//
//  ModuleSearch.swift
//  Lamp Bible
//
//  Created by Claude on 2024-12-30.
//

// Book, commentary, dictionary and quiz searches still silently skip files
// they cannot open. Only translation searches report these omissions.

import Foundation
import GRDB
import LampCore
import LampModuleKit
import os

// MARK: - Search Result

struct ModuleSearchResult: Identifiable {
    let id: String
    let moduleId: String
    let moduleName: String
    let moduleType: ModuleType
    let title: String
    var snippet: String
    let verseId: Int?
    let rank: Double

    // Extra metadata for display
    var monthDay: String? = nil
    var tags: [String]? = nil
    var strongsKey: String? = nil
    var highlightColor: String? = nil  // Hex color for highlight results
    var highlightStyle: HighlightStyle? = nil  // Style for highlight results
    /// A hit can outlive the database that numbered it.
    var highlight: HighlightEntry?
    /// A highlight's own translation, which its offsets count into.
    var translationId: String? = nil
    /// Whether the result's text holds the query's words together, which
    /// core's merge ranks it by after its title.
    var holdsPhrase = false
    /// A dictionary entry's glosses, which name it as its title does: core's
    /// `LampModuleSearch.glossNames`, so the entries that mean a word lead,
    /// in the same order as on the Mac.
    var glosses: [String] = []
    /// A dictionary entry's transliteration, a name it goes by too, as core
    /// names the Mac's (owner, Nov 2026): a transliteration typed into
    /// Search ranks the same on both.
    var transliteration: String? = nil
    /// A result one kind's search found without its snippet, which carries
    /// a stand-in to rank by: core's result, to cut one for once kept
    /// (`ModuleSearch.snippets`), and whether it came from the bundled
    /// database. A search of every kind has core cut them.
    var unsnipped: (hit: LampModuleSearchResult, bundled: Bool)? = nil
    /// A commentary's front-matter section, which opens by its place: its
    /// id names no unit.
    var frontMatterPlace: CommentaryFrontMatterPlace? = nil
    var articlePlace: DictionaryArticlePlace? = nil
    var bundledLexiconKey: String? = nil
    var quizPosition: QuizSearchPosition? = nil

    // For navigation
    var book: Int? { verseId.map { $0 / 1000000 } }
    var chapter: Int? { verseId.map { ($0 % 1000000) / 1000 } }
    var verse: Int? { verseId.map { $0 % 1000 } }
}

/// A search's results, shared among the kinds that matched, and the kinds
/// that had more than they kept.
struct ModuleSearchPage {
    var results: [ModuleSearchResult]
    var moreIn: Set<ModuleType>
    /// Where Scripture came from, where the search preferred a translation.
    /// `moreIn` stays about that translation's own verses.
    var scripture: SearchScripture? = nil
    var unsearched: [String] = []
    /// Also applies when no verses matched, so there is no Scripture heading.
    var preferredUnsearched = false
}

/// Where a search took Scripture from: the translation it preferred where
/// that had any match, else the one with the most (core's
/// `LampScriptureChoice`), and the others that matched too.
struct SearchScripture: Equatable {
    /// The translation preferred, where it was among those searched.
    let preferred: String?
    let choice: LampScriptureChoice

    /// Whether the verses came from another translation, the preferred one
    /// having none.
    var fellBack: Bool { preferred.map { !LampExactID.same($0, choice.translationID) } ?? false }

    static func omission(_ ids: [String], shortName: (String) -> String) -> String? {
        if ids.contains(TranslationSearchPage.library) {
            let count = ids.filter { $0 != TranslationSearchPage.library }.count
            let library = "Couldn’t search the library"
            return count == 0 ? library : "\(library) and \(count) translation\(count == 1 ? "" : "s")"
        }
        switch ids.count {
        case 0: return nil
        case 1: return "Couldn’t search \(shortName(ids[0]))"
        default: return "\(ids.count) translations couldn’t be searched"
        }
    }

    /// For a heading: "None in BSB" where the verses came from another
    /// translation, and "also in KJV", or "also in 3 other translations",
    /// as the Mac's page of every kind says it. Nil where there is neither.
    func note(shortName: (String) -> String, includingAlsoIn: Bool = true, unsearched: [String] = []) -> String? {
        var parts: [String] = []
        if fellBack, let preferred { parts.append("None in \(shortName(preferred))") }
        if includingAlsoIn {
            switch choice.alsoIn.count {
            case 0: break
            case 1: parts.append("\(parts.isEmpty ? "Also" : "also") in \(shortName(choice.alsoIn[0]))")
            case let count: parts.append("\(parts.isEmpty ? "Also" : "also") in \(count) other translations")
            }
        }
        if let missed = Self.omission(unsearched, shortName: shortName) { parts.append(missed) }
        return parts.isEmpty ? nil : parts.joined(separator: " · ")
    }

    /// A translation's abbreviation where it has one, else its name.
    static func shortName(of id: String) -> String {
        guard let translation = try? TranslationDatabase.shared.getTranslation(id: id) else { return id }
        return translation.abbreviation.isEmpty ? translation.name : translation.abbreviation
    }
}

// MARK: - Search Filter

struct ModuleSearchFilter {
    // Module type filter
    var types: Set<ModuleType> = Set(ModuleType.allCases)

    // Specific module filter (nil = all modules of the type)
    var moduleIds: Set<String>? = nil

    // Include all bundled dictionaries
    var includeBundledDictionaries: Bool = true

    // Devotional filters
    var monthDay: String? = nil  // Format: "01-15" for January 15 (legacy)
    var devotionalDate: String? = nil  // ISO 8601: YYYY-MM-DD
    var tags: Set<String>? = nil
    var categories: Set<String>? = nil

    // Dictionary filters
    var strongsKey: String? = nil  // Filter by Strong's number

    // Translation filters
    var translationIds: Set<String>? = nil  // Specific translations to search
    var bookRange: ClosedRange<Int>? = nil  // Book range (1-39 OT, 40-66 NT)
    /// Scripture from this translation, or from the one with the most
    /// matches where it has none, the same verse not put on the page once
    /// per translation. Not where `translationIds` names those searched.
    var preferredTranslationId: String? = nil

    // Highlight filters
    var highlightColors: Set<String>? = nil  // Filter by highlight color hex values
    /// Whether the colours alone search highlights, without words. Otherwise
    /// they narrow the highlights a search by words finds.
    var highlightColorOnly: Bool = false
    /// Styles and themes' marks, chosen with the colours ("Marked as").
    var highlightStyles: Set<LampHighlightStyle>? = nil
    var highlightThemes: Set<LampHighlightMark>? = nil
    /// Highlights listed by their marks, every one when none is chosen, and
    /// narrowed by words where there are some: Search's Highlights.
    var listsHighlights: Bool = false

    static var `default`: ModuleSearchFilter { ModuleSearchFilter() }
}

// MARK: - Available Module Info

struct SearchableModule: Identifiable {
    let id: String
    let name: String
    let type: ModuleType
    let isBundled: Bool
    let seriesAbbrev: String?  // For commentaries - series abbreviation (e.g., "MHCC")
    let seriesFull: String?    // For commentaries - full series name
    let isHeadwordDictionary: Bool

    init(id: String, name: String, type: ModuleType, isBundled: Bool, seriesAbbrev: String? = nil,
         seriesFull: String? = nil, isHeadwordDictionary: Bool = false) {
        self.id = id
        self.name = name
        self.type = type
        self.isBundled = isBundled
        self.seriesAbbrev = seriesAbbrev
        self.seriesFull = seriesFull
        self.isHeadwordDictionary = isHeadwordDictionary
    }
}

// MARK: - Module Search

class ModuleSearch {
    static let shared = ModuleSearch()

    private let database: ModuleDatabase
    private let translationDb: TranslationDatabase
    private let bundle: BundledModuleDatabase

    init(database: ModuleDatabase = .shared, translationDb: TranslationDatabase = .shared,
         bundle: BundledModuleDatabase = .shared) {
        self.database = database
        self.translationDb = translationDb
        self.bundle = bundle
    }

    /// One ownership snapshot, with the bundle this search reads.
    private var dictionaries: DictionaryReads {
        var reads = database.dictionaries
        reads.bundle = bundle
        return reads
    }

    // MARK: - Available Modules

    /// Get all searchable modules for filter UI
    func getSearchableModules(highlights: HighlightStore.SearchSource? = nil) -> [SearchableModule] {
        var modules: [SearchableModule] = []

        // The bundled lexicons, grouped by language, and the Bible
        // dictionaries that no installed copy replaces.
        let headwords = Set(((try? dictionaries.bundledHeadwords()) ?? []).map(\.moduleId))
        for lexicon in bundle.lexicons() where !lexicon.isHeadword || headwords.contains(lexicon.moduleId) {
            modules.append(SearchableModule(
                id: lexicon.searchId, name: lexicon.name, type: .dictionary,
                isBundled: true, seriesAbbrev: lexicon.isHeadword ? "Dictionaries" : lexicon.language.capitalized,
                isHeadwordDictionary: lexicon.isHeadword
            ))
        }

        // GRDB translations (bundled + user)
        do {
            let translations = try translationDb.getAllTranslations()
            for translation in translations {
                modules.append(SearchableModule(
                    id: translation.id,
                    name: translation.name,
                    type: .translation,
                    isBundled: translation.isBundled,
                    seriesAbbrev: translation.abbreviation
                ))
            }
        } catch {
            print("Failed to get translations: \(error)")
        }

        // User modules from SQLite (excluding highlights - those are added via highlight sets below)
        do {
            let bundledBooks = try BundledModuleDatabase.shared.getBookModules()
            modules.append(contentsOf: bundledBooks.map {
                SearchableModule(id: $0.id, name: $0.title, type: .book, isBundled: true)
            })
        } catch {
            print("Failed to get bundled books: \(error)")
        }

        // The bundled commentaries, the Treasury and the cross-references,
        // which live in the bundled database rather than the user's.
        if BundledModuleDatabase.shared.available {
            do {
                let bundledCommentaries = try BundledModuleDatabase.shared.read { db in
                    try Row.fetchAll(db, sql: "SELECT id, name FROM modules WHERE type = 'commentary' ORDER BY name")
                }
                modules.append(contentsOf: bundledCommentaries.map {
                    SearchableModule(id: $0["id"], name: $0["name"], type: .commentary, isBundled: true)
                })
            } catch {
                print("Failed to get bundled commentaries: \(error)")
            }
        }

        do {
            let userModules = try database.registry.getAllModules(
                omittingUnloadedNotes: true, omittingUnloadedWriting: true
            )

            // Get series info for commentary modules
            let books = try? CommentaryReadRetry.once("search commentary series") {
                try database.commentaries.getAllCommentaryBooks()
            }
            let commentarySeriesInfo = Dictionary(
                (books ?? []).map { (LampExactID($0.moduleId), $0) },
                uniquingKeysWith: { first, _ in first }
            )

            for module in userModules {
                // Skip highlight modules - they're added via highlight sets below
                if module.type == .highlights {
                    continue
                }

                if module.type == .commentary, let seriesInfo = commentarySeriesInfo[LampExactID(module.id)] {
                    modules.append(SearchableModule(
                        id: module.id,
                        name: module.name,
                        type: module.type,
                        isBundled: false,
                        seriesAbbrev: seriesInfo.seriesAbbrev,
                        seriesFull: seriesInfo.seriesFull
                    ))
                } else if module.type == .dictionary {
                    // Group user dictionaries by keyType if available
                    let series = dictionarySeriesFromKeyType(module.keyType)
                    modules.append(SearchableModule(
                        id: module.id,
                        name: module.name,
                        type: module.type,
                        isBundled: false,
                        seriesAbbrev: series,
                        isHeadwordDictionary: LampDictionaryKeyType.isHeadword(module.keyType)
                    ))
                } else {
                    modules.append(SearchableModule(id: module.id, name: module.name, type: module.type, isBundled: false))
                }
            }
        } catch {
            print("Failed to get user modules: \(error)")
        }

        // Reading plans and quizzes, the bundled ones and the user's; a user's
        // copy stands in for a bundled one of the same ID.
        var plans: [LampExactID: SearchableModule] = [:]
        for plan in (try? PlanReads.bundled.getAllPlans()) ?? [] {
            plans[LampExactID(plan.id)] = SearchableModule(id: plan.id, name: plan.name, type: .plan, isBundled: true)
        }
        for plan in (try? database.plans.getAllPlans()) ?? [] {
            plans[LampExactID(plan.id)] = SearchableModule(id: plan.id, name: plan.name, type: .plan, isBundled: false)
        }
        modules.append(contentsOf: plans.values.sorted {
            ($0.name, LampExactID($0.id)) < ($1.name, LampExactID($1.id))
        })
        // Like dictionary filtering, quiz identity follows SQLite's bytes.
        // A canonically equivalent ID must not displace a different quiz.
        var quizzes: [LampExactID: SearchableModule] = [:]
        for quiz in (try? QuizReads.bundled.getAllQuizModules()) ?? [] {
            quizzes[LampExactID(quiz.id)] = SearchableModule(id: quiz.id, name: quiz.name, type: .quiz, isBundled: true)
        }
        for quiz in (try? database.quizzes.getAllQuizModules()) ?? [] {
            quizzes[LampExactID(quiz.id)] = SearchableModule(id: quiz.id, name: quiz.name, type: .quiz, isBundled: false)
        }
        modules.append(contentsOf: quizzes.values.sorted {
            ($0.name, LampExactID($0.id)) < ($1.name, LampExactID($1.id))
        })

        // Highlight sets
        do {
            let highlightSets = try (highlights ?? HighlightStore(database: database).oldSearchSource(includeMarks: false)).sets
            for set in highlightSets {
                modules.append(SearchableModule(
                    id: set.id,
                    name: set.name,
                    type: .highlights,
                    isBundled: false,
                    seriesAbbrev: set.translationId.uppercased()
                ))
            }
        } catch {
            print("Failed to get highlight sets: \(error)")
        }

        return modules
    }

    /// Convert dictionary keyType to a display series name
    private func dictionarySeriesFromKeyType(_ keyType: String?) -> String? {
        guard let keyType = keyType else { return nil }
        switch keyType.lowercased() {
        case "strongs-greek", "greek":
            return "Greek"
        case "strongs-hebrew", "hebrew":
            return "Hebrew"
        default:
            return nil
        }
    }

    @concurrent func getAllDevotionalTags() async -> [String] {
        @Sendable func tags(in db: Database) throws -> Set<String> {
            let sql = "SELECT DISTINCT tags FROM devotional_entries WHERE tags IS NOT NULL AND tags != ''"
            let values = try String.fetchAll(db, sql: sql)
            return Set(values.flatMap { $0.split(separator: ",").map { String($0).trimmingCharacters(in: .whitespaces) } })
        }
        guard database.isClaimed(.devotional) else {
            return (try? database.read(tags).sorted()) ?? []
        }
        var result = Set<String>()
        do {
            for file in try await database.phone.library.searchDatabases(of: .devotional, including: nil) {
                if Task.isCancelled { return [] }
                do {
                    guard let queue = try LampLibrary.openSearchDatabase(at: file.url) else { continue }
                    defer { try? queue.close() }
                    result.formUnion(try await queue.read(tags))
                } catch {
                    Self.logger.warning("Skipped writing tags file: \(PhoneLibrary.errorCase(error), privacy: .public)")
                }
            }
        } catch {
            Self.logger.warning("Skipped writing tags: \(PhoneLibrary.errorCase(error), privacy: .public)")
        }
        return result.sorted()
    }

    /// Get all unique highlight colors used across all highlight sets
    /// Returns default colors plus any custom colors found in highlights
    func getAllHighlightColors(_ source: HighlightStore.SearchSource) -> [HighlightColor] {
        var colors = Set(HighlightColor.defaultColors.map { $0.hex })

        // Add any custom colors from existing highlights
        for hex in source.colors { colors.insert(hex.uppercased()) }

        // Return sorted by default order first, then custom colors
        let defaultHexes = Set(HighlightColor.defaultColors.map { $0.hex })
        let sortedColors = HighlightColor.defaultColors + colors
            .filter { !defaultHexes.contains($0) }
            .sorted()
            .map { HighlightColor(hex: $0) }

        return sortedColors
    }

    // MARK: - Unified Search

    /// Search across all module types with filters
    func search(query: String, filter: ModuleSearchFilter = .default, limit: Int = 50) throws -> [ModuleSearchResult] {
        try searchByKind(query: query, filter: filter, limit: limit).results
    }

    // Synchronous callers can only search kinds that need no actor preparation.
    func searchByKind(query: String, filter: ModuleSearchFilter = .default, limit: Int = 50) throws -> ModuleSearchPage {
        let request = Self.request(query: query, filter: filter)
        guard !needsLibraryNotes(request) else { throw PhoneLibrary.ReadError.notesNotLoaded }
        guard !needsLibraryWriting(request) else { throw PhoneLibrary.ReadError.writingNotLoaded }
        return try gather(query: query, request: request, filter: filter, limit: limit, highlights: nil, personal: [:])
    }

    private func needsLibraryNotes(_ request: LampModuleSearchRequest) -> Bool {
        request.hasWords && request.wants(.notes) && database.isClaimed(.notes)
    }

    private static let logger = Logger(subsystem: "com.neus.Lamp-Bible", category: "ModuleSearch")
    private func needsLibraryWriting(_ request: LampModuleSearchRequest) -> Bool {
        (request.hasWords || !request.devotionalCriteria.isEmpty) && request.wants(.devotional)
            && database.isClaimed(.devotional)
    }

    private struct SkippedFile: Error { let url: URL }

    /// Share the page among the kinds that matched. Prepare the library
    /// before core calls its synchronous database and snippet readers.
    @concurrent func searchByKind(
        query: String, filter: ModuleSearchFilter = .default, limit: Int = 50,
        highlights: HighlightStore.SearchSource? = nil,
        openSearch: @escaping @Sendable (URL) throws -> DatabaseQueue? = { try LampLibrary.openSearchDatabase(at: $0) }
    ) async throws -> ModuleSearchPage {
        let request = Self.request(query: query, filter: filter)
        // An empty list skips a claimed kind. An absent key uses the phone database.
        var files: [ModuleType: [(url: URL, modules: [LampSearchedModule])]] = [:]
        if needsLibraryNotes(request) {
            let selected = filter.moduleIds.map { ids in
                Set(ids.map { NoteMedia.isKeptByVerse($0) ? LampPersonalModule.notes.id : $0 })
            }
            files[.notes] = try await searchFiles(.notes, including: selected)
        }
        if needsLibraryWriting(request) {
            files[.devotional] = try await searchFiles(.devotional, including: WritingStore.searchModuleIDs(filter.moduleIds))
        }
        // Core reads again to cut snippets. Keep the same reader through retries
        // and re-rank without a failed file so no stale hit survives.
        var readers = [URL: DatabaseQueue]()
        defer { for queue in readers.values { try? queue.close() } }
        var skipped = Set<URL>()
        while true {
            try Task.checkCancellation()
            var personal: [ModuleType: [LampModuleSearchDatabase]] = [:]
            for (kind, list) in files {
                personal[kind] = list.enumerated().compactMap { index, file -> LampModuleSearchDatabase? in
                    guard !skipped.contains(file.url) else { return nil }
                    return LampModuleSearchDatabase(id: "\(kind.rawValue):\(index)", modules: file.modules) { body in
                        do {
                            guard let queue = try readers[file.url] ?? openSearch(file.url) else {
                                throw SkippedFile(url: file.url)
                            }
                            readers[file.url] = queue
                            try queue.read(body)
                        } catch {
                            try Self.checkSearchError(error)
                            throw SkippedFile(url: file.url)
                        }
                    }
                }
            }
            do {
                return try gather(query: query, request: request, filter: filter, limit: limit,
                                  highlights: highlights, personal: personal)
            } catch let failed as SkippedFile {
                skipped.insert(failed.url)
                Self.logger.warning("Skipped search file \(failed.url.lastPathComponent, privacy: .private)")
            }
        }
    }

    @concurrent private func searchFiles(
        _ kind: ModuleType, including selected: Set<String>?
    ) async throws -> [(url: URL, modules: [LampSearchedModule])] {
        do {
            return try await database.phone.library.searchDatabases(of: kind, including: selected)
        } catch {
            try Self.checkSearchError(error)
            Self.logger.warning("Skipped \(kind.rawValue, privacy: .public) search: \(PhoneLibrary.errorCase(error), privacy: .public)")
            return []
        }
    }

    private func gather(query: String, request: LampModuleSearchRequest, filter: ModuleSearchFilter,
                        limit: Int, highlights: HighlightStore.SearchSource?,
                        personal: [ModuleType: [LampModuleSearchDatabase]]) throws -> ModuleSearchPage {
        // A failed highlight read belongs in the warning, but only a
        // failed Scripture search can suppress the preferred result and history.
        var missedHighlights = Set<LampExactID>()
        var missed = Set<LampExactID>()
        func unsearched(_ id: String) { missed.insert(LampExactID(id)) }
        var listed: [String]?
        var preferred: String?
        let translations = { () throws -> [String] in
            if let listed { return listed }
            do {
                let inventory = try self.translationDb.translationsForSearch()
                // A filter may still use a previous spelling. Resolve it
                // against unavailable files too, before core sees the list.
                let selected = (request.hasWords ? filter.translationIds : nil) ?? request.moduleIDs
                let wanted = selected.map { Set($0.map { LampExactID(self.translationDb.held($0)) }) }
                func includes(_ id: String) -> Bool { wanted?.contains(LampExactID(id)) ?? true }
                for id in inventory.unsearched where id == TranslationSearchPage.library || includes(id) {
                    unsearched(id)
                }
                if let requested = request.preferredTranslationID {
                    do {
                        if let held = try self.translationDb.resolvedID(requested), includes(held) { preferred = held }
                    } catch {
                        try Self.checkSearchError(error)
                        if includes(requested) {
                            preferred = requested
                            if !inventory.unsearched.contains(TranslationSearchPage.library) { unsearched(requested) }
                        }
                    }
                }
                let ids = inventory.modules.filter {
                    request.hasWords ? filter.translationIds == nil || includes($0.id) : $0.features?.strongs == true
                }.map(\.id)
                listed = ids
                return ids
            } catch {
                try Self.checkSearchError(error)
                unsearched(TranslationSearchPage.library)
                preferred = request.preferredTranslationID.flatMap { request.includes(moduleID: $0) ? $0 : nil }
                listed = []
                return []
            }
        }
        // One more from each kind than the page holds, so that a kind with
        // more than it keeps says so even when it is the only one to match.
        let perKind = limit + 1
        guard let found = try LampModuleSearch.gather(
            request, perKind: perKind,
            from: sources(query: query, request: request, filter: filter, personal: personal, highlights: highlights,
                          translations: translations, unsearched: unsearched,
                          missedHighlight: { missedHighlights.insert(LampExactID($0)) })
        ) else { return ModuleSearchPage(results: [], moreIn: []) }
        var page = try Self.rankedPage(found, limit: limit, perKind: perKind)
        try orderSharedHits(.book, in: &page, from: found)
        try orderSharedHits(.commentary, in: &page, from: found)
        page.unsearched = missed.union(missedHighlights).sorted().map(\.string)
        let searched = preferred.flatMap { id in
            listed?.contains(where: { LampExactID.same($0, id) }) == true ? id : nil
        }
        if let preferred {
            page.preferredUnsearched = missed.contains(LampExactID(preferred))
                || (searched == nil && missed.contains(LampExactID(TranslationSearchPage.library)))
        }
        page.scripture = found.scripture.map {
            SearchScripture(preferred: page.preferredUnsearched ? nil : searched, choice: $0)
        }
        return page
    }

    /// Core breaks equal ranks and turns in discovery order. The shared
    /// index discovers tied modules by rowid, the files by title and ID. Give core
    /// the latter order within the shared index's bounded set of hits.
    private func orderSharedHits(
        _ kind: ModuleType, in page: inout ModuleSearchPage, from found: LampModuleSearchGathering<ModuleSearchResult>
    ) throws {
        let slots = page.results.indices.filter { page.results[$0].unsnipped != nil && page.results[$0].moduleType == kind }
        guard !slots.isEmpty else { return }
        defer {
            for index in slots { page.results[index].unsnipped = nil }
        }
        let hits = found.results.filter { $0.moduleType == kind && $0.unsnipped != nil }
        guard let first = hits.first, hits.contains(where: { !LampExactID.same($0.moduleId, first.moduleId) })
        else { return }
        let ordered = hits.sorted {
            (LampExactID($0.moduleName), LampExactID($0.moduleId)) < (LampExactID($1.moduleName), LampExactID($1.moduleId))
        }
        let shape = Self.resultShape
        let query = found.request.parsedQuery
        let kept = LampModuleSearch.ranked(
            ordered, by: query, limit: slots.count,
            named: shape.named, shown: shape.shown, holdingPhrase: shape.holdsPhrase,
            from: { ($0.moduleType.rawValue, LampModuleSearch.turnStream(module: $0.moduleId, frontMatter: $0.frontMatterPlace != nil)) }
        )
        let filled = try sharedSnippets(for: kept, using: slots.map { page.results[$0] }, query: query)
        for (index, hit) in zip(slots, filled) {
            page.results[index] = hit
        }
    }

    /// Only a tie crossing the page boundary needs a snippet that core
    /// hasn't already cut. A section ID names a hit within its own book.
    func sharedSnippets(
        for kept: [ModuleSearchResult], using page: [ModuleSearchResult], query: LampSearchQuery
    ) throws -> [ModuleSearchResult] {
        struct Key: Hashable {
            let module: LampExactID
            let section: LampExactID

            init(_ result: ModuleSearchResult) {
                module = LampExactID(result.moduleId)
                section = LampExactID(result.id)
            }
        }
        var snippets: [Key: String] = [:]
        for result in page { snippets[Key(result)] = result.snippet }
        let missing = kept.filter { snippets[Key($0)] == nil }.compactMap { $0.unsnipped?.hit }
        if !missing.isEmpty {
            try Task.checkCancellation()
            for hit in try database.read({ try Self.snippets(for: missing, in: $0, query: query) }) {
                let result = hit.kind == .commentary ? Self.commentaryResult(hit) : Self.bookResult(hit)
                snippets[Key(result)] = hit.snippet
            }
        }
        return kept.map { hit in
            var result = hit
            result.snippet = snippets[Key(hit)] ?? hit.snippet
            return result
        }
    }

    /// What core's search is asked for `filter`. The phone's own searches
    /// take the modules chosen and the colours from the filter; the request
    /// says what core decides by.
    static func request(query: String, filter: ModuleSearchFilter) -> LampModuleSearchRequest {
        let words = LampSearchQuery(query)
        let hasWords = !words.isEmpty && !words.plainText.isEmpty
        return LampModuleSearchRequest(
            query: query,
            kinds: filter.types,
            // A search by words takes the translations named ahead of the
            // modules chosen, as the phone always has: the request's modules
            // are only what core narrows Scripture by, and the translations
            // listed are already the named ones.
            moduleIDs: hasWords && filter.translationIds != nil
                ? filter.moduleIds.map { $0.union(filter.translationIds ?? []) }
                : filter.moduleIds,
            bookRange: filter.bookRange,
            strongsKey: filter.strongsKey,
            // Colours alone search highlights only where the filter asks for
            // that. With words, they narrow the highlights found, which the
            // highlight search reads from the filter itself.
            highlightColors: filter.highlightColorOnly || filter.listsHighlights ? filter.highlightColors : nil,
            highlightStyles: filter.listsHighlights ? filter.highlightStyles : nil,
            highlightThemes: filter.listsHighlights ? filter.highlightThemes : nil,
            listsHighlights: filter.listsHighlights,
            devotionalCriteria: LampDevotionalSearchCriteria(
                date: filter.devotionalDate,
                monthDay: filter.monthDay,
                tags: filter.tags,
                categories: filter.categories
            ),
            // The translations named are searched together.
            preferredTranslationID: filter.translationIds == nil ? filter.preferredTranslationId : nil,
            // A commentary's front matter is found with its units, as on the
            // Mac, and opens by its place.
            includesCommentaryFrontMatter: true,
            includesDictionaryArticles: true
        )
    }

    /// The phone's modules as core's search reads them: the user's database
    /// and the bundled one, each with its modules of a kind, and the phone's
    /// own searches of verses, dictionaries, plans and highlights. `query`
    /// is as typed.
    func sources(
        query: String,
        request: LampModuleSearchRequest,
        filter: ModuleSearchFilter,
        personal: [ModuleType: [LampModuleSearchDatabase]],
        highlights: HighlightStore.SearchSource?,
        translations: @escaping () throws -> [String],
        unsearched: @escaping (String) -> Void,
        missedHighlight: @escaping (String) -> Void
    ) -> LampModuleSearchSources<ModuleSearchResult> {
        let bundled = bundle
        let commentaries = self.database.commentaries
        let books = self.database.books
        let dictionaries = self.dictionaries
        func database(_ id: String, of kind: ModuleType) -> LampModuleSearchDatabase {
            LampModuleSearchDatabase(
                id: id,
                modules: { db in try Self.searchedModules(of: kind, in: db, filter: filter) },
                read: { body in try id == "bundled" ? bundled.read(body) : self.database.read(body) }
            )
        }
        return LampModuleSearchSources(
            shape: Self.resultShape,
            databases: { kind in
                if let files = personal[kind] { return files }
                // Even a request that needed no writing index must never open frozen rows.
                if kind == .devotional, self.database.isClaimed(.devotional) { return [] }
                if kind == .dictionary { return try dictionaries.searchDatabases(filter: filter) }
                // The user's, then the bundled one where it holds the kind.
                var databases: [LampModuleSearchDatabase]
                switch kind {
                case .book: databases = try books.searchDatabases(filter: filter)
                case .commentary: databases = try commentaries.searchDatabases(filter: filter)
                case .quiz: databases = try self.userQuizDatabases(filter: filter)
                default: databases = [database("user", of: kind)]
                }
                let inBundle = switch kind {
                case .commentary, .quiz: bundled.available
                case .book: bundled.hasBookModulesTable()
                default: false
                }
                if inBundle { databases.append(database("bundled", of: kind)) }
                return databases
            },
            results: { hits, kind, database, db in
                try Self.results(from: hits, kind: kind, in: db, source: database.id)
            },
            translations: translations,
            verses: { ids, limit in
                let selected = try ids ?? translations()
                if request.hasWords {
                    return try self.searchTranslations(query: query, ids: selected, filter: filter,
                                                       limit: limit, unsearched: unsearched)
                }
                return try self.searchTranslationsByStrongs(ids: selected, filter: filter,
                                                            limit: limit, unsearched: unsearched)
            },
            dictionaries: { limit in
                var results = try dictionaries.searchEntries(
                    query: request.hasWords ? request.parsedQuery : nil, filter: filter, limit: limit
                )
                if filter.includeBundledDictionaries {
                    results += try self.searchBundledDictionaries(query: query, filter: filter, limit: limit,
                                                                  headwords: dictionaries.bundledHeadwords())
                }
                return results
            },
            plans: { limit in try self.searchPlans(query: query, filter: filter, limit: limit) },
            highlights: { limit in try self.searchHighlights(source: highlights, query: query, filter: filter, limit: limit, unsearched: missedHighlight) }
        )
    }

    /// A search takes one ownership snapshot. Never include the old quiz
    /// rows alongside the files staged from them.
    func userQuizDatabases(filter: ModuleSearchFilter) throws -> [LampModuleSearchDatabase] {
        let modules = { (db: Database) in try Self.searchedModules(of: .quiz, in: db, filter: filter) }
        guard database.isClaimed(.quiz) else {
            return [LampModuleSearchDatabase(id: "user", modules: modules, read: { try self.database.read($0) })]
        }
        let phone = database.phone
        return try phone.installedModules().filter { $0.module.kind == .quiz }.map { file in
            let id = file.module.id
            return LampModuleSearchDatabase(id: "quiz:\(id)", modules: modules) { body in
                // Core gathers and validates results inside body. Propagate its
                // errors outside the fallback for an unreadable file.
                let gathered = try phone.readForListing(moduleID: id, kind: .quiz) { db in
                    Result { try body(db) }
                } ifUnavailable: {
                    // Core requires a read. An empty database has no quiz headers.
                    try DatabaseQueue().read(body)
                    return .success(())
                }
                try gathered.get()
            }
        }
    }

    /// The translations a search covers, in the order the phone lists them:
    /// for words, the ones the filter names, if it names any; for a Strong's
    /// key, those tagged with Strong's numbers.
    /// Cancellation and an illegal call on main aren't missing translations.
    private static func checkSearchError(_ error: Error) throws {
        try Task.checkCancellation()
        if error is CancellationError || error as? PhoneLibrary.ReadError == .mainThread { throw error }
    }

    /// What core's search needs of the phone's results, ranked as they were
    /// before core gathered them.
    static var resultShape: LampModuleSearchResultShape<ModuleSearchResult> {
        LampModuleSearchResultShape(
            kind: \.moduleType,
            module: \.moduleId,
            // A quiz result's title is its question, which shows it rather
            // than names it.
            named: { $0.moduleType == .quiz ? [] : [$0.title] + [$0.transliteration].compactMap { $0 } + $0.glosses },
            shown: { $0.moduleType == .quiz ? [$0.title, $0.snippet] : [$0.snippet] },
            holdsPhrase: \.holdsPhrase,
            withSnippet: { result, snippet in
                var result = result
                result.snippet = snippet
                return result
            },
            entryKey: \.strongsKey
        )
    }

    /// The modules of `kind` in one of the phone's databases a search covers.
    static func searchedModules(of kind: ModuleType, in db: Database, filter: ModuleSearchFilter) throws -> [LampSearchedModule] {
        let rows: [Row]
        switch kind {
        case .dictionary:
            // The dictionary sources already carry their own header.
            return []
        case .book:
            return try BookReads.searchedModules(in: db, filter: filter)
        case .quiz:
            // Match the searchable list and dictionary branch byte for byte.
            let chosen = filter.moduleIds.map { Set($0.map(LampExactID.init)) }
            return try QuizReads.searchedModules(in: db).filter { chosen?.contains(LampExactID($0.id)) != false }
        default:
            rows = try Row.fetchAll(
                db, sql: "SELECT id, name FROM modules WHERE type = ? ORDER BY name", arguments: [kind.rawValue]
            )
        }
        let chosen = filter.moduleIds.map { Set($0.map(LampExactID.init)) }
        return rows.map { LampSearchedModule(id: $0["id"], name: $0["name"]) }
            .filter { chosen?.contains(LampExactID($0.id)) != false }
    }

    /// Core's results from one of the phone's databases as the phone shows
    /// them, read while it is open.
    static func results(
        from hits: [LampModuleSearchResult],
        kind: ModuleType,
        in db: Database,
        source: String
    ) throws -> [ModuleSearchResult] {
        switch kind {
        case .dictionary:
            hits.map { hit in
                ModuleSearchResult(
                    id: hit.id, moduleId: hit.moduleID, moduleName: hit.moduleName, moduleType: .dictionary,
                    title: hit.title, snippet: hit.snippet, verseId: nil, rank: 0,
                    strongsKey: hit.entryKey, holdsPhrase: hit.holdsPhrase,
                    articlePlace: hit.opensDictionaryArticle ? hit.place.flatMap(DictionaryArticlePlace.init) : nil
                )
            }
        case .commentary: hits.map { hit in
            var result = commentaryResult(hit, seriesFile: source.hasPrefix("commentary-series:"))
            if source == "user" { result.unsnipped = (hit, false) }
            return result
        }
        case .book: hits.map { hit in
            var result = bookResult(hit)
            if source == "user" { result.unsnipped = (hit, false) }
            return result
        }
        case .notes: hits.map { noteResult($0) }
        case .devotional: try devotionalResults(from: hits, in: db, library: source != "user")
        case .quiz where source.hasPrefix("quiz:"):
            try installedQuizResults(hits, in: db, source: source)
        default: hits.map { quizResult($0, source: source) }
        }
    }

    /// Core's results found without their snippets, with them, cut by each
    /// kind's own reader from one database.
    static func snippets(
        for hits: [LampModuleSearchResult],
        in db: Database,
        query: LampSearchQuery
    ) throws -> [LampModuleSearchResult] {
        try Dictionary(grouping: hits, by: \.kind).flatMap { kind, hits in
            switch kind {
            case .dictionary: try LampModuleSearch.dictionaryArticleSnippets(for: hits, in: db, query: query)
            case .commentary: try LampModuleSearch.commentarySnippets(for: hits, in: db, query: query)
            case .book: try LampModuleSearch.bookSnippets(for: hits, in: db, query: query)
            case .notes: try LampModuleSearch.noteSnippets(for: hits, in: db, query: query)
            case .devotional: try LampModuleSearch.devotionalSnippets(for: hits, in: db, query: query)
            default: hits
            }
        }
    }


    // MARK: - Type-Specific Search

    static func bookResult(_ hit: LampModuleSearchResult) -> ModuleSearchResult {
        ModuleSearchResult(
            // The section, as the book opens at it.
            id: String(decoding: hit.id.utf8.dropFirst("book:\(hit.moduleID):".utf8.count), as: UTF8.self),
            moduleId: hit.moduleID,
            moduleName: hit.moduleName,
            moduleType: .book,
            title: hit.subtitle.map { "\(hit.title): \($0)" } ?? hit.title,
            snippet: hit.snippet,
            verseId: hit.startReference,
            rank: 0,
            holdsPhrase: hit.holdsPhrase
        )
    }

    static func dictionaryResults(
        _ hits: [LampDictionarySearchHit], name: String, query: LampSearchQuery
    ) -> [ModuleSearchResult] {
        let searchTerms = query.terms.map { $0.text.lowercased() }
        // The text at any level that holds a search term, else the first
        // there is (an outline may open with a heading that says nothing):
        // of the texts the entry's sheet draws, so what the hit shows is
        // there to find when it is opened.
        func definition(_ sensesJSON: String?) -> String? {
            let texts = DictionarySense.outline(DictionarySense.senses(fromJSON: sensesJSON))
                .flatMap { [$0.displayedShortDefinition()?.plainText, $0.definitionText, $0.gloss] }
                .compactMap { $0 }.filter { !$0.isEmpty }
            return texts.first { text in searchTerms.contains { text.lowercased().contains($0) } } ?? texts.first
        }
        return hits.map { hit in
            let snippet = definition(hit.sensesJSON) ?? ""
            return ModuleSearchResult(
                id: hit.entryID,
                moduleId: hit.moduleID,
                moduleName: name,
                moduleType: .dictionary,
                title: "\(hit.lemma) (\(hit.key))",
                snippet: snippet,
                verseId: nil,
                rank: 0,
                strongsKey: hit.key,
                holdsPhrase: query.holdsPhrase(snippet),
                glosses: LampModuleSearch.glossNames(of: LampDictionarySense.everySense(fromJSON: hit.sensesJSON)),
                transliteration: hit.transliteration
            )
        }
    }

    /// Search bundled dictionaries via GRDB BundledModuleDatabase
    private func searchBundledDictionaries(
        query: String, filter: ModuleSearchFilter, limit: Int, headwords: [BundledModuleDatabase.Lexicon]
    ) -> [ModuleSearchResult] {
        let bundledDb = bundle
        var results: [ModuleSearchResult] = []

        // The database matches every term, in any sense, and hands back each
        // entry's definitions as plain text; what is left here is to rank
        // each entry and show where it matched.
        let parsedQuery = LampSearchQuery(query)
        func snippet(_ text: String) -> String {
            parsedQuery.markedSnippet(Self.snippetSource(text, for: parsedQuery), limit: 200)
        }
        let searchAll = filter.moduleIds == nil

        for lexicon in bundledDb.lexicons() where searchAll || filter.moduleIds?.contains(where: { LampExactID.same($0, lexicon.searchId) }) == true {
            // A headword dictionary isn't asked for a Strong's number.
            if let key = filter.strongsKey, !lexicon.answers(key) { continue }
            if lexicon.isHeadword, !headwords.contains(lexicon) { continue }
            // Use LRM (Left-to-Right Mark) to prevent RTL reordering of a Hebrew key.
            let keyMark = lexicon.language == "hebrew" ? "\u{200E}" : ""
            do {
                if lexicon.isHeadword {
                    // An entry found by its name or senses. Core drops it
                    // where its article was found too.
                    for hit in try bundledDb.searchDictionaryEntries(query: query, moduleId: lexicon.moduleId, limit: limit) {
                        results.append(ModuleSearchResult(
                            id: "\(lexicon.searchId)-\(hit.key)",
                            moduleId: lexicon.searchId,
                            moduleName: lexicon.name,
                            moduleType: .dictionary,
                            title: hit.lemma,
                            snippet: snippet(hit.text),
                            verseId: nil,
                            rank: parsedQuery.textRank(in: [hit.lemma, hit.text]),
                            strongsKey: hit.key,
                            holdsPhrase: parsedQuery.holdsPhrase(hit.text),
                            glosses: hit.glosses,
                            transliteration: hit.transliteration,
                            articlePlace: DictionaryArticlePlace(moduleID: lexicon.moduleId, key: hit.key)
                        ))
                    }
                } else if lexicon.isKeyedByStrongs {
                    let hits: [BundledModuleDatabase.DictionaryHit]
                    if let key = filter.strongsKey {
                        // Key-only search
                        hits = try bundledDb.getDictionaryEntry(moduleId: lexicon.moduleId, key: key).map { entry in
                            [BundledModuleDatabase.DictionaryHit(
                                key: entry.key,
                                lemma: entry.lemma,
                                transliteration: entry.transliteration,
                                text: DictionarySearchText.text(fromSensesJSON: entry.sensesJson),
                                glosses: LampModuleSearch.glossNames(of: LampDictionarySense.everySense(fromJSON: entry.sensesJson))
                            )]
                        } ?? []
                    } else {
                        hits = try bundledDb.searchDictionaryEntries(query: query, moduleId: lexicon.moduleId, limit: limit)
                    }

                    for hit in hits.prefix(limit) {
                        results.append(ModuleSearchResult(
                            id: "\(lexicon.searchId)-\(hit.key)",
                            moduleId: lexicon.searchId,
                            moduleName: lexicon.name,
                            moduleType: .dictionary,
                            title: "\(hit.lemma) \(keyMark)(\(hit.key))",
                            snippet: snippet(hit.text),
                            verseId: nil,
                            rank: parsedQuery.textRank(in: [hit.key, hit.lemma, hit.text, hit.transliteration ?? ""]),
                            strongsKey: hit.key,
                            holdsPhrase: parsedQuery.holdsPhrase(hit.text),
                            glosses: hit.glosses,
                            transliteration: hit.transliteration,
                            bundledLexiconKey: lexicon.lexiconKey
                        ))
                    }
                } else if let key = filter.strongsKey {
                    // A lexicon keyed by its own numbers, as BDB, is found by
                    // one of them (BDB58), or by a Strong's number through the
                    // bundle's mappings.
                    if let entry = try bundledDb.getDictionaryEntry(moduleId: lexicon.moduleId, key: key.uppercased()) {
                        // Find Strong's number for this entry via reverse lookup
                        let strongsIds = try bundledDb.getReverseLexiconMappings(targetKey: entry.key)
                        let strongsNum = strongsIds.first ?? ""
                        let displayKey = strongsNum.isEmpty ? key.uppercased() : strongsNum
                        let first = entry.senses.first
                        let senseDef = first?.definitionText ?? first?.gloss ?? ""
                        results.append(ModuleSearchResult(
                            id: "\(lexicon.searchId)-\(entry.key)",
                            moduleId: lexicon.searchId,
                            moduleName: lexicon.name,
                            moduleType: .dictionary,
                            title: "\(entry.lemma) \(keyMark)(\(displayKey))",
                            snippet: String(senseDef.prefix(200)),
                            verseId: nil,
                            rank: 10.0,
                            strongsKey: strongsNum.isEmpty ? entry.key : strongsNum,
                            bundledLexiconKey: lexicon.lexiconKey
                        ))
                    } else {
                        var entries: [DictionaryEntry] = []
                        for mappedKey in try bundledDb.getLexiconMappings(sourceKey: key) {
                            if let entry = try bundledDb.getDictionaryEntry(moduleId: lexicon.moduleId, key: mappedKey) {
                                entries.append(entry)
                            }
                        }
                        if let firstEntry = entries.first {
                            let title = entries.count > 1
                                ? "\(firstEntry.lemma) \(keyMark)(\(key)) +\(entries.count - 1) more"
                                : "\(firstEntry.lemma) \(keyMark)(\(key))"
                            let first = firstEntry.senses.first
                            let senseDef = first?.definitionText ?? first?.gloss ?? ""
                            results.append(ModuleSearchResult(
                                id: "\(lexicon.searchId)-\(key)",
                                moduleId: lexicon.searchId,
                                moduleName: lexicon.name,
                                moduleType: .dictionary,
                                title: title,
                                snippet: String(senseDef.prefix(200)),
                                verseId: nil,
                                rank: 10.0,
                                strongsKey: key,
                                bundledLexiconKey: lexicon.lexiconKey
                            ))
                        }
                    }
                } else {
                    // Text search
                    let hits = try bundledDb.searchDictionaryEntries(query: query, moduleId: lexicon.moduleId, limit: limit)
                    var seenKeys = Set<String>()
                    for hit in hits where seenKeys.insert(hit.key).inserted {
                        // Find Strong's number for this entry via reverse lookup
                        let strongsIds = try bundledDb.getReverseLexiconMappings(targetKey: hit.key)
                        let strongsNum = strongsIds.first ?? ""

                        results.append(ModuleSearchResult(
                            id: "\(lexicon.searchId)-\(hit.key)",
                            moduleId: lexicon.searchId,
                            moduleName: lexicon.name,
                            moduleType: .dictionary,
                            title: hit.lemma,
                            snippet: snippet(hit.text),
                            verseId: nil,
                            rank: parsedQuery.textRank(in: [hit.lemma, hit.text]),
                            strongsKey: strongsNum.isEmpty ? hit.key : strongsNum,
                            holdsPhrase: parsedQuery.holdsPhrase(hit.text),
                            glosses: hit.glosses,
                            transliteration: hit.transliteration,
                            bundledLexiconKey: lexicon.lexiconKey
                        ))
                    }
                }
            } catch {
                print("Error searching \(lexicon.shortName): \(error)")
            }
        }

        return results
    }

    /// `text` cut to a stretch around the first place a query word falls,
    /// for `markedSnippet` to cut again and mark. Its cost grows with the
    /// text, and a BDB entry runs to pages: marking whole ones took a fifth of
    /// a second a search. The stretch is wider than the snippet, so core
    /// still makes its own cut and ellipses.
    static func snippetSource(_ text: String, for query: LampSearchQuery, radius: Int = 400) -> String {
        guard text.utf16.count > radius * 2 else { return text }
        let first = query.plainText.split(whereSeparator: \.isWhitespace)
            .compactMap { text.range(of: $0, options: [.caseInsensitive, .diacriticInsensitive])?.lowerBound }
            .min() ?? text.startIndex
        let start = text.index(first, offsetBy: -radius, limitedBy: text.startIndex) ?? text.startIndex
        let end = text.index(first, offsetBy: radius, limitedBy: text.endIndex) ?? text.endIndex
        return String(text[start..<end])
    }

    /// One database's commentaries searched by core, as the Mac searches its
    /// own: which units match, which come first and what their snippets show.
    static func commentaryResults(
        in db: Database,
        query: LampSearchQuery,
        filter: ModuleSearchFilter,
        limit: Int,
        snippets: Bool = true,
        bundled: Bool = false
    ) throws -> [ModuleSearchResult] {
        let modules = try searchedModules(of: .commentary, in: db, filter: filter)
        return try LampModuleSearch.commentary(in: db, modules: modules, query: query, limit: limit, snippets: snippets).map { hit in
            var result = commentaryResult(hit)
            result.unsnipped = snippets ? nil : (hit, bundled)
            return result
        }
    }

    static func commentaryResult(_ hit: LampModuleSearchResult, seriesFile: Bool = false) -> ModuleSearchResult {
        // A front-matter section: by its place, under core's id, which no
        // unit shares.
        if case .commentaryFrontMatter(let moduleID, let book, let sectionID, _) = hit.place {
            var result = ModuleSearchResult(
                id: hit.id,
                moduleId: hit.moduleID,
                moduleName: hit.moduleName,
                moduleType: .commentary,
                title: hit.title,
                snippet: hit.snippet,
                verseId: nil,
                rank: 0,
                holdsPhrase: hit.holdsPhrase
            )
            result.frontMatterPlace = CommentaryFrontMatterPlace(moduleID: moduleID, bookNumber: book, sectionID: sectionID)
            return result
        }
        return ModuleSearchResult(
            // The unit, as the commentary sheet opens it.
            id: (seriesFile ? hit.moduleID + ":" : "") + String(decoding:
                hit.id.utf8.dropFirst("commentary:\(hit.moduleID):".utf8.count), as: UTF8.self),
            moduleId: hit.moduleID,
            moduleName: hit.moduleName,
            moduleType: .commentary,
            title: hit.title,
            snippet: hit.snippet,
            verseId: hit.startReference,
            rank: 0,
            holdsPhrase: hit.holdsPhrase
        )
    }

    /// The phone's writings searched by core, as the Mac searches its own,
    /// by the words and the date, tags and kind the filter asks for.
    static func devotionalResults(
        in db: Database,
        query: LampSearchQuery,
        filter: ModuleSearchFilter,
        limit: Int,
        snippets: Bool = true
    ) throws -> [ModuleSearchResult] {
        let modules = try searchedModules(of: .devotional, in: db, filter: filter)
        let criteria = LampDevotionalSearchCriteria(
            date: filter.devotionalDate,
            monthDay: filter.monthDay,
            tags: filter.tags,
            categories: filter.categories
        )
        let hits = try LampModuleSearch.devotionals(
            in: db, modules: modules, query: query, criteria: criteria, limit: limit, snippets: snippets
        )
        // One for each hit, in its order.
        return zip(try devotionalResults(from: hits, in: db), hits).map { result, hit in
            var result = result
            result.unsnipped = snippets ? nil : (hit, false)
            return result
        }
    }

    /// Core's writings with the subtitle, date and tags the list shows,
    /// which core's results don't carry, read from `db`.
    static func devotionalResults(from hits: [LampModuleSearchResult], in db: Database, library: Bool = false) throws -> [ModuleSearchResult] {
        guard !hits.isEmpty else { return [] }
        let ids = hits.map { String($0.id.dropFirst("devotional:\($0.moduleID):".count)) }
        struct Key: Hashable {
            let module: LampExactID
            let writing: LampExactID
        }
        let details = Dictionary(
            try Row.fetchAll(db, sql: """
                SELECT module_id, id, subtitle, date, tags FROM devotional_entries
                WHERE id IN (\(ids.map { _ in "?" }.joined(separator: ", ")))
                """, arguments: StatementArguments(ids)).map { row in
                    (Key(module: LampExactID(row["module_id"]), writing: LampExactID(row["id"])), row)
                },
            uniquingKeysWith: { first, _ in first }
        )
        return zip(hits, ids).map { hit, id in
            let detail = details[Key(module: LampExactID(hit.moduleID), writing: LampExactID(id))]
            let subtitle: String? = detail?["subtitle"]
            let tags: String? = detail?["tags"]
            return ModuleSearchResult(
                id: id,
                moduleId: library && LampExactID.same(hit.moduleID, LampPersonalModule.writing.id)
                    ? WritingCollection.id : hit.moduleID,
                moduleName: hit.moduleName,
                moduleType: .devotional,
                title: subtitle.map { "\(hit.title): \($0)" } ?? hit.title,
                snippet: hit.snippet,
                verseId: nil,
                rank: 0,
                monthDay: detail?["date"],
                tags: tags?.split(separator: ",").map { String($0).trimmingCharacters(in: .whitespaces) },
                holdsPhrase: hit.holdsPhrase
            )
        }
    }

    static func noteResult(_ hit: LampModuleSearchResult) -> ModuleSearchResult {
        let title: String
        if let reference = hit.startReference, LampNotesAndHighlights.isVerseLabel(hit.title),
           hit.title == "v.\(reference % 1_000)" || hit.title.hasPrefix("vv.\(reference % 1_000)-") {
            title = LampBibleReferenceFormatter.describeRange(from: reference, to: reference)
        } else {
            title = hit.title
        }
        return ModuleSearchResult(
            // The note, as its sheet opens it.
            id: String(hit.id.dropFirst("notes:\(hit.moduleID):".count)),
            moduleId: hit.moduleID,
            moduleName: hit.moduleName,
            moduleType: .notes,
            title: title,
            snippet: hit.snippet,
            verseId: hit.startReference,
            rank: 0,
            holdsPhrase: hit.holdsPhrase
        )
    }

    /// Takes the query as typed, not the prepared FTS one: the translation
    /// searchers build their own from the same core grammar. Unpicking a
    /// prepared query to hand it on was what made a two-word verse search
    /// behave as a phrase search while every other kind of result ANDed.
    private func searchTranslations(
        query: String, ids: [String], filter: ModuleSearchFilter, limit: Int, unsearched: (String) -> Void
    ) throws -> [ModuleSearchResult] {
        let parsedQuery = LampSearchQuery(query)
        // Core may ask for one translation or the entire filtered list.
        // Isolate even query failures to the translation that failed.
        var hits: [TranslationSearchResult] = []
        for id in ids {
            do {
                let page = try translationDb.searchAllTranslations(
                    query: query, translationIds: [id], bookRange: filter.bookRange, limit: limit
                )
                page.unsearched.forEach(unsearched)
                hits += page.results
            } catch {
                try Self.checkSearchError(error)
                unsearched(id)
            }
        }
        return TranslationDatabase.share(hits, limit: limit).map { result in
            // Get book name from GRDB (or use number if not found)
            let bookName = BookOsisCache.shared.displayName(for: result.book)

            let displayTitle = "\(bookName) \(result.chapter):\(result.verse)"

            return ModuleSearchResult(
                id: result.id,
                moduleId: result.translationId,
                moduleName: result.translationAbbrev,
                moduleType: .translation,
                title: displayTitle,
                snippet: result.snippet,
                verseId: result.ref,
                rank: result.rank,
                holdsPhrase: parsedQuery.holdsPhrase(
                    result.snippet.replacingOccurrences(of: "<mark>", with: "")
                        .replacingOccurrences(of: "</mark>", with: "")
                )
            )
        }
    }

    /// Search translations by Strong's number
    private func searchTranslationsByStrongs(
        ids: [String], filter: ModuleSearchFilter, limit: Int, unsearched: (String) -> Void
    ) throws -> [ModuleSearchResult] {
        guard let strongsKey = filter.strongsKey, !ids.isEmpty else { return [] }
        var results: [ModuleSearchResult] = []
        let limitPerTranslation = max(5, limit / ids.count)

        for id in ids {
            try Task.checkCancellation()
            let searchResults: [TranslationSearchResult]
            do {
                searchResults = try translationDb.searchVersesByStrongs(
                    translationId: id, strongsNum: strongsKey, bookRange: filter.bookRange, limit: limitPerTranslation
                )
            } catch {
                try Self.checkSearchError(error)
                unsearched(id)
                continue
            }

            for result in searchResults {
                let bookName = BookOsisCache.shared.displayName(for: result.book)
                let displayTitle = "\(bookName) \(result.chapter):\(result.verse)"

                results.append(ModuleSearchResult(
                    id: "\(result.translationId)-\(result.ref)",
                    moduleId: result.translationId,
                    moduleName: result.translationAbbrev,
                    moduleType: .translation,
                    title: displayTitle,
                    snippet: result.snippet,
                    verseId: result.ref,
                    rank: result.rank,
                    strongsKey: strongsKey
                ))
            }

            if results.count >= limit { break }
        }

        return Array(results.prefix(limit))
    }


    // MARK: - Plans and Quizzes

    /// Reading plans by their name, author and descriptions, the bundled ones
    /// and the user's, searched by core as the Mac searches its own.
    private func searchPlans(query: String, filter: ModuleSearchFilter, limit: Int) throws -> [ModuleSearchResult] {
        var plans: [LampExactID: Plan] = [:]
        for plan in (try? PlanReads.bundled.getAllPlans()) ?? [] { plans[LampExactID(plan.id)] = plan }
        for plan in try database.plans.getAllPlans() { plans[LampExactID(plan.id)] = plan }
        let chosen = filter.moduleIds.map { Set($0.map(LampExactID.init)) }
        let searched = plans.values
            .filter { chosen?.contains(LampExactID($0.id)) != false }
            .sorted { ($0.name, LampExactID($0.id)) < ($1.name, LampExactID($1.id)) }
        return LampModuleSearch.plans(
            searched.map { plan in
                LampSearchedPlan(
                    id: plan.id, name: plan.name, description: plan.planDescription,
                    fullDescription: plan.fullDescription, author: plan.author, duration: plan.duration
                )
            },
            query: LampSearchQuery(query), limit: limit
        ).map { hit in
            ModuleSearchResult(
                id: hit.id,
                moduleId: hit.moduleID,
                moduleName: hit.subtitle ?? "Reading Plan",
                moduleType: .plan,
                title: hit.title,
                snippet: hit.snippet,
                verseId: nil,
                rank: 0,
                holdsPhrase: hit.holdsPhrase
            )
        }
    }

    private static func installedQuizResults(
        _ hits: [LampModuleSearchResult], in db: Database, source: String
    ) throws -> [ModuleSearchResult] {
        let ids = hits.map { $0.id.split(separator: ":", omittingEmptySubsequences: false).last.flatMap { Int64($0) } }
        let positions = try QuizReads.searchPositions(in: db, rowIDs: ids.compactMap { $0 })
        return zip(hits, ids).map { hit, id in
            var result = quizResult(hit, source: source)
            result.quizPosition = id.flatMap { positions[$0] }
            return result
        }
    }

    /// Core breaks equal ranks and turns in discovery order. Its database
    /// limit also affects how it divides a page between kinds. Before the
    /// claim the user's quizzes contributed one reading-ordered prefix.
    /// Restore it from this one gather, with the bundled hits still beside it.
    static func rankedPage(
        _ found: LampModuleSearchGathering<ModuleSearchResult>, limit: Int, perKind: Int
    ) throws -> ModuleSearchPage {
        let all = found.results
        let installed = all.compactMap { hit in hit.quizPosition.map { ($0, hit) } }
        guard let first = installed.first, installed.contains(where: { !LampExactID.same($0.1.moduleId, first.1.moduleId) })
        else {
            let page = try found.rankedByKind(limit: limit)
            return ModuleSearchPage(results: page.results, moreIn: page.moreIn)
        }

        try Task.checkCancellation()
        let ordered = installed.sorted {
            ($0.0, LampExactID($0.1.moduleId)) < ($1.0, LampExactID($1.1.moduleId))
        }.prefix(max(1, perKind)).map(\.1)
        let quizzes = ordered + all.filter { $0.moduleType == .quiz && $0.quizPosition == nil }
        let others = all.filter { $0.moduleType != .quiz }
        let share = LampModuleSearch.sharedByKind(others + quizzes, limit: limit, kind: \.moduleType.rawValue)
        let slots = Dictionary(grouping: share.results, by: \.moduleType)
        let shape = resultShape
        let ranked = LampModuleSearch.ranked(
            quizzes, by: found.request.parsedQuery, limit: slots[.quiz]?.count ?? 0,
            named: shape.named, shown: shape.shown, holdingPhrase: shape.holdsPhrase,
            from: { ($0.moduleType.rawValue, $0.moduleId) }
        )
        var byKind: [ModuleType: [ModuleSearchResult]] = [:]
        if !others.isEmpty {
            // Only a remainder slot can move between kinds when a count
            // above the page limit changes. Allow one extra round so core
            // fills the deferred snippets for every slot we will keep.
            let extra = installed.count > ordered.count ? ModuleType.allCases.count : 0
            let page = try found.rankedByKind(limit: limit + extra)
            byKind = Dictionary(grouping: page.results, by: \.moduleType)
        }
        byKind[.quiz] = ranked
        let results = LampModuleSearch.kindOrder.flatMap { kind in
            (byKind[kind] ?? []).prefix(slots[kind]?.count ?? 0)
        }
        return ModuleSearchPage(results: results, moreIn: Set(share.moreIn.compactMap(ModuleType.init(rawValue:))))
    }

    static func quizResult(_ hit: LampModuleSearchResult, source: String) -> ModuleSearchResult {
        ModuleSearchResult(
            // Keep core's module and row ID, even for the shared stores.
            id: "quiz:\(source.hasPrefix("quiz:") ? "installed" : source):" + hit.id.dropFirst("quiz:".count),
            moduleId: hit.moduleID,
            moduleName: hit.moduleName,
            moduleType: .quiz,
            title: hit.title,
            snippet: hit.snippet,
            verseId: hit.startReference,
            rank: 0,
            holdsPhrase: hit.holdsPhrase
        )
    }

    // MARK: - Highlight Search

    /// Search highlights - either by verse text or by color only
    private func searchHighlights(
        source: HighlightStore.SearchSource?, query: String, filter: ModuleSearchFilter, limit: Int,
        unsearched: (String) -> Void
    ) throws -> [ModuleSearchResult] {
        let snapshot = try source ?? HighlightStore(database: database).oldSearchSource()
        guard !snapshot.failed else {
            unsearched(TranslationSearchPage.library)
            return []
        }
        var setsToSearch = snapshot.sets
        if let moduleIds = filter.moduleIds {
            let wanted = Set(moduleIds.map(LampExactID.init))
            setsToSearch = setsToSearch.filter { wanted.contains(LampExactID($0.id)) }
        }

        // Filter by translation IDs (for color search filtering by translation)
        if let translationIds = filter.translationIds {
            // A set records its translation's first ID ("BSBs"): either
            // spelling is the same translation.
            setsToSearch = setsToSearch.filter { set in
                translationIds.contains { LampTranslationID.sameTranslation($0, set.translationId) }
            }
        }

        guard !setsToSearch.isEmpty else { return [] }

        // Chosen and ordered by core, as the Mac's are: each set's newest
        // first, of the colours, books and words asked for, the sets taking
        // turns. A text search is ranked by the merge after; a search by
        // colour alone keeps this order.
        let searchQuery = LampSearchQuery(query)
        let hasTextQuery = !searchQuery.isEmpty && !searchQuery.plainText.isEmpty
        let sets = setsToSearch.map { (id: $0.id, highlights: snapshot.marks[LampExactID($0.id)] ?? []) }
        let names = Dictionary(uniqueKeysWithValues: setsToSearch.map { (LampExactID($0.id), $0.name) })
        let hits = try LampModuleSearch.highlights(
            in: sets, query: hasTextQuery ? searchQuery : nil, colors: filter.highlightColors,
            styles: filter.highlightStyles, themes: filter.highlightThemes,
            bookRange: filter.bookRange, limit: limit
        ) { translationId, references in
            do {
                return try translationDb.getVerseTexts(translationId: translationId, refs: references)
            } catch {
                try Self.checkSearchError(error)
                unsearched(translationDb.held(translationId))
                return [:]
            }
        }
        return hits.enumerated().map { place, hit in
            let highlight = hit.highlight
            let bookName = BookOsisCache.shared.displayName(for: highlight.reference / 1_000_000)
            let chapter = (highlight.reference % 1_000_000) / 1000
            let verse = highlight.reference % 1000
            var result = ModuleSearchResult(
                id: "highlight-\(hit.setID)-\(highlight.id)",
                moduleId: hit.setID,
                moduleName: names[LampExactID(hit.setID)] ?? hit.setID,
                moduleType: .highlights,
                title: "\(bookName) \(chapter):\(verse)",
                // The verse, its highlighted words marked for styling, as core
                // shows a highlight found by words or by its marks.
                snippet: LampHighlightSearch.markedVerse(
                    text: hit.text, startOffset: highlight.startOffset, endOffset: highlight.endOffset, context: 80
                ),
                verseId: highlight.reference,
                // Core's order, the best highest.
                rank: -Double(place)
            )
            result.highlightColor = LampHighlightSearch.normalizedColor(highlight.color)
            result.highlightStyle = HighlightStyle(highlight.style)
            var entry = HighlightEntry(highlight)
            if let stored = snapshot.unknownStyles[highlight.id] { entry.style = stored }
            result.highlight = entry
            // Stored as the translation's first ID: as installed.
            result.translationId = translationDb.held(highlight.translationID)
            result.holdsPhrase = hit.holdsPhrase
            return result
        }
    }
}

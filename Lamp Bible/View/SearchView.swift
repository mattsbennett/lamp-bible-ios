//
//  SearchView.swift
//  Lamp Bible
//
//  Created by Claude on 2024-12-28.
//

// A verse preview still draws text or nothing when its passage can't be
// read, as in ToolPanelView, ReadingsView and ReaderView.

import Combine
import SwiftUI
import LampCore
import GRDB
import LampModuleKit

enum SearchScope: String, CaseIterable {
    case bible = "Bible"
    case modules = "Modules"

    var icon: String {
        switch self {
        case .bible: return "book.closed"
        case .modules: return "folder"
        }
    }
}

enum SearchContextAmount: Int, CaseIterable {
    case oneVerse = 1
    case threeVerses = 3
    case chapter = 0

    var label: String {
        switch self {
        case .oneVerse: return "1 Verse"
        case .threeVerses: return "3 Verses"
        case .chapter: return "Chapter"
        }
    }
}

enum SearchMode: String, CaseIterable, Codable {
    case text = "Text"
    case strongs = "Strong's"

    var icon: String {
        switch self {
        case .text: return "textformat"
        case .strongs: return "number"
        }
    }

    var placeholder: String {
        switch self {
        case .text: return "Search verses..."
        case .strongs: return "H430, G2316, TH8804..."
        }
    }
}

/// Search mode for module search
enum ModuleSearchMode: String, CaseIterable, Codable {
    case text = "text"
    case strongsKey = "key"
    case highlightColor = "color"

    var displayName: String {
        switch self {
        case .text: return "Text"
        case .strongsKey: return "Strong's Key"
        case .highlightColor: return "Highlights"
        }
    }

    var icon: String {
        switch self {
        case .text: return "textformat"
        case .strongsKey: return "number"
        case .highlightColor: return "highlighter"
        }
    }

    var placeholder: String {
        switch self {
        case .text: return "Search modules..."
        case .strongsKey: return "H430, G2316..."
        case .highlightColor: return "Words in highlighted verses..."
        }
    }
}

/// A Bible search as the phone kept it before core's history, read once to
/// move it there.
struct SearchHistoryEntry: Codable, Equatable {
    let query: String
    let mode: SearchMode
    let translationId: String?  // GRDB translation ID
}

/// Manages search state to persist across navigation
class SearchStateManager: ObservableObject {
    static let shared = SearchStateManager()
    private var wiped: AnyCancellable?

    init() {
        // Kept while Search is closed, words and all.
        wiped = NotificationCenter.default.publisher(for: .personalDataWiped).sink { [weak self] _ in
            MainActor.assumeIsolated {
                self?.moduleSearchResults.removeAll { [.notes, .devotional, .highlights].contains($0.moduleType) }
            }
        }
    }

    // Bible search state
    @Published var bibleSearchText: String = ""
    @Published var bibleSearchResults: [SearchResult] = []
    @Published var bibleResultLimit: Int = 100
    @Published var bibleTotalResultCount: Int = 0
    /// Where the verses came from when the translation searched had none:
    /// the translation with the most matches. Nil for its own.
    @Published var bibleScripture: SearchScripture? = nil
    /// A normal hit has no fallback scripture to name its translation.
    var bibleTranslationID: String?
    /// The translation a replayed search was made in, and the one read in its
    /// place while it isn't here. The search is still kept as its own.
    private(set) var bibleStandIn: (asked: String, read: String)?
    @Published var bibleSearchFailed = false
    @Published var bibleUnsearched: [String] = []
    @Published var bibleResultsVisible: Bool = false
    var bibleScrollToId: Int? = nil  // Not @Published - only read on appear

    // Module search state
    @Published var moduleSearchText: String = ""
    @Published var moduleSearchResults: [ModuleSearchResult] = []
    @Published var moduleResultLimit: Int = SearchStateManager.modulePage
    @Published var moduleTotalResultCount: Int = 0
    /// The types that had more results than the page shared among them kept.
    @Published var moduleMoreIn: Set<ModuleType> = []
    /// The one type shown, from its header's More, until the next search.
    @Published var moduleTypeFocus: ModuleType? = nil
    /// Where the page of every kind took Scripture from: the reading
    /// translation, or the one with the most matches where it had none.
    @Published var moduleScripture: SearchScripture? = nil
    @Published var moduleSearchFailed = false
    @Published var moduleUnsearched: [String] = []
    @Published var moduleResultsVisible: Bool = false
    var moduleScrollToId: String? = nil  // Not @Published - only read on appear

    // Shared state
    @Published var isSearching: Bool = false
    /// Asked for by the notes' All Highlights: Search opened on every
    /// highlight. The reader opens Search for it; Search takes it on appearing.
    @Published var showsAllHighlights: Bool = false
    /// The books searched, nil for all: verses in the Bible scope, and
    /// verses and highlights among the modules, as the Mac narrows them.
    @Published var bookRange: ClosedRange<Int>? = nil

    /// A standalone search can resume a different translation. A sheet
    /// searches the translation its host supplies.
    func resumeTranslation(host: String?, installed: [String]) -> String? {
        guard bibleResultsVisible, let id = bibleTranslationID else { return nil }
        guard installed.contains(where: { LampExactID.same($0, id) }),
              host == nil || LampExactID.same(host, id) else {
            clearBibleResults()
            return nil
        }
        return id
    }

    /// Replays a search made in `id`: the translation to read for it.
    func replay(_ id: String, reading: (String) -> String) -> String {
        let read = reading(id)
        bibleStandIn = LampTranslationID.sameTranslation(id, read) ? nil : (id, read)
        return read
    }

    /// The translation a search read in `id` is kept under.
    func asked(for id: String) -> String {
        guard let bibleStandIn, LampExactID.same(bibleStandIn.read, id) else { return id }
        return bibleStandIn.asked
    }

    /// The reader chose what to search.
    func endStandIn() { bibleStandIn = nil }

    /// Words the reader typed or cleared make a search of its own, in the
    /// translation shown. A field also gives back the words it was given.
    func typeBibleSearch(_ text: String) {
        guard text != bibleSearchText else { return }
        endStandIn()
        bibleSearchText = text
    }

    func cancelPendingSearch() {
        guard isSearching else { return }
        isSearching = false
        bibleResultsVisible = false
        moduleResultsVisible = false
    }

    func clearBibleResults() {
        bibleTranslationID = nil
        bibleSearchResults = []
        bibleTotalResultCount = 0
        bibleScripture = nil
        bibleSearchFailed = false
        bibleUnsearched = []
        bibleResultsVisible = false
        bibleScrollToId = nil
    }

    /// A module search's first page, shared among the types that matched:
    /// a few of each, a screen or two, each with More for the rest.
    static let modulePage = 30
    /// One type's page, from its More.
    static let moduleTypePage = 100

    func clearModuleResults() {
        moduleSearchResults = []
        moduleTotalResultCount = 0
        moduleMoreIn = []
        moduleTypeFocus = nil
        moduleScripture = nil
        moduleSearchFailed = false
        moduleUnsearched = []
        moduleResultLimit = Self.modulePage
        moduleResultsVisible = false
        moduleScrollToId = nil
    }

    /// Takes a highlight found away, then its results: its set can hold the
    /// same mark twice, and both go. One that can't be removed throws, and
    /// its result stays.
    @MainActor func removeHighlight(_ result: ModuleSearchResult, through writes: HighlightWrites) async throws {
        guard let entry = result.highlight, try await writes.removeSearchHit(entry, setId: result.moduleId) else {
            throw HighlightError.highlightNotFound
        }
        // A refresh can have given the same mark another row number.
        let left = moduleSearchResults.filter { $0.highlight?.key != entry.key }
        withAnimation {
            // Below 0 it says that more were found than shown.
            if moduleTotalResultCount > 0 { moduleTotalResultCount -= moduleSearchResults.count - left.count }
            moduleSearchResults = left
        }
    }
}

/// A module search as the phone kept it before core's history, read once to
/// move it there.
struct ModuleSearchHistoryEntry: Codable, Equatable {
    let query: String
    let searchMode: ModuleSearchMode
    let moduleIds: Set<String>?
    let tags: Set<String>
}

/// The phone's search history, one list for both scopes as core keeps the
/// Mac's, each entry with the filters it ran with. Kept on this device only.
enum SearchHistoryStore {
    /// Other translations can be missing from a completed search. Its
    /// subject must have answered, even if another kind supplied the hits.
    static func historyCount(_ count: Int?, preferredUnsearched: Bool = false) -> Int? {
        guard !preferredUnsearched, let count, count > 0 else { return nil }
        return count
    }

    static func stillCurrent(_ submitted: LampSearchHistory.Entry, _ current: LampSearchHistory.Entry) -> Bool {
        LampExactID.same(submitted.id, current.id) && LampExactID.same(submitted.query, current.query)
    }

    static let key = "unifiedSearchHistory"
    static let legacyBibleKey = "searchHistory"
    static let legacyModuleKey = "moduleSearchHistory"

    /// A search of the Bible scope, as against modules confined to a kind.
    static func isBibleSearch(_ entry: LampSearchHistory.Entry) -> Bool {
        entry.kinds == [.translation]
    }

    /// Moves the two lists the phone kept before into the one, then drops
    /// them, so a cleared history stays cleared.
    static func migrateLegacy(in defaults: UserDefaults = .standard) {
        let bible = defaults.data(forKey: legacyBibleKey)
        let module = defaults.data(forKey: legacyModuleKey)
        guard bible != nil || module != nil else { return }
        let existing = LampSearchHistory.decoded(from: defaults.data(forKey: key) ?? Data()).entries
        var history = LampSearchHistory()
        // Oldest first, since each one recorded goes to the top.
        for entry in (existing + legacyEntries(bible: bible ?? Data(), module: module ?? Data())).reversed() {
            history.record(entry, resultCount: 1)
        }
        defaults.set(history.encoded(), forKey: key)
        defaults.removeObject(forKey: legacyBibleKey)
        defaults.removeObject(forKey: legacyModuleKey)
    }

    /// The old entries, newest first. Neither list kept times, so the two are
    /// taken in turn, and given times a second apart to keep that order.
    static func legacyEntries(bible: Data, module: Data, now: Date = Date()) -> [LampSearchHistory.Entry] {
        let bibleEntries: [SearchHistoryEntry] = (try? JSONDecoder().decode([SearchHistoryEntry].self, from: bible))
            ?? ((try? JSONDecoder().decode([String].self, from: bible)) ?? []).map {
                SearchHistoryEntry(query: $0, mode: .text, translationId: nil)
            }
        let moduleEntries = (try? JSONDecoder().decode([ModuleSearchHistoryEntry].self, from: module)) ?? []

        let fromBible = bibleEntries.map { old -> LampSearchHistory.Entry in
            switch old.mode {
            case .text:
                return LampSearchHistory.Entry(query: old.query, kinds: [.translation], translationID: old.translationId)
            case .strongs:
                return LampSearchHistory.Entry(
                    query: "", kinds: [.translation], translationID: old.translationId,
                    strongsKey: LampStrongsKey.typedKey(old.query) ?? old.query
                )
            }
        }
        let fromModules = moduleEntries.map { old -> LampSearchHistory.Entry in
            let ids = old.moduleIds?.isEmpty == false ? old.moduleIds : nil
            switch old.searchMode {
            case .text:
                return LampSearchHistory.Entry(
                    query: old.query, moduleIDs: ids,
                    devotionalCriteria: old.tags.isEmpty ? nil : LampDevotionalSearchCriteria(tags: old.tags)
                )
            case .strongsKey:
                return LampSearchHistory.Entry(
                    query: "", kinds: [.dictionary, .translation], moduleIDs: ids,
                    strongsKey: LampStrongsKey.typedKey(old.query) ?? old.query.uppercased()
                )
            case .highlightColor:
                return LampSearchHistory.Entry(query: old.query, kinds: [.highlights], moduleIDs: ids)
            }
        }

        var merged: [LampSearchHistory.Entry] = []
        for index in 0..<max(fromBible.count, fromModules.count) {
            if index < fromBible.count { merged.append(fromBible[index]) }
            if index < fromModules.count { merged.append(fromModules[index]) }
        }
        return merged.enumerated().map { offset, entry in
            var dated = entry
            dated.searchedAt = now.addingTimeInterval(-Double(offset))
            return dated
        }
    }
}

/// The books a search covers, for its menu and its summary.
enum SearchBookRange {
    static let oldTestament = 1...39
    static let newTestament = 40...66

    static func name(of range: ClosedRange<Int>?) -> String {
        switch range {
        case nil: return "All Books"
        case oldTestament?: return "Old Testament"
        case newTestament?: return "New Testament"
        case let range?:
            let first = BookOsisCache.shared.displayName(for: range.lowerBound)
            guard range.count > 1 else { return first }
            return "\(first)–\(BookOsisCache.shared.displayName(for: range.upperBound))"
        }
    }

    /// For a title: nothing when every book is searched.
    static func shortName(of range: ClosedRange<Int>?) -> String? {
        switch range {
        case nil: return nil
        case oldTestament?: return "OT"
        case newTestament?: return "NT"
        default: return name(of: range)
        }
    }
}

extension ModuleSearchResult {
    /// An entry found through its senses can still belong to a Bible dictionary.
    func isLexiconHit(in modules: [SearchableModule]) -> Bool {
        if bundledLexiconKey != nil { return true }
        let source = modules.first { $0.type == .dictionary && (!$0.isBundled || $0.isHeadwordDictionary) && LampExactID.same($0.id, moduleId) }
        return source.map { !$0.isHeadwordDictionary } ?? (strongsKey.flatMap(LampStrongsKey.typedKey) != nil)
    }

    func lexiconLookup(query: String) -> PhoneWordLookup? {
        guard let strongsKey else { return nil }
        // A Hebrew title puts a left-to-right mark before its key.
        let word = title.replacingOccurrences(of: "\u{200E}", with: "")
            .components(separatedBy: " (").first ?? title
        return PhoneWordLookup(
            word: AnnotatedWord(text: word, strongs: [strongsKey], morphology: nil, isAnnotated: true),
            lexicon: bundledLexiconKey ?? "user-\(moduleId)", query: query
        )
    }
}

struct SearchView: View {
    // Optional bindings for sheet presentation mode
    var isPresentedBinding: Binding<Bool>?
    var requestScrollToVerseIdBinding: Binding<Int?>?
    var requestScrollAnimatedBinding: Binding<Bool>?

    // GRDB translation ID - if set, will use GRDB for searches
    var providedTranslationId: String?
    /// In a sheet, the translation the reader it was opened over shows,
    /// where the host searches another (a lexicon's search): a verse is
    /// mapped into it. Nil: the search's.
    var hostReaderTranslationId: String? = nil

    var initialSearchText: String = ""
    var initialSearchMode: SearchMode? = nil  // If set, overrides persisted mode on appear
    var initialSearchScope: SearchScope? = nil  // If set, overrides persisted scope on appear
    var fontSize: Int = 18

    @Environment(\.dismiss) private var dismiss

    @Environment(AppNavigator.self) private var navigator: AppNavigator?
    @State private var settings: UserSettings?
    @State private var defaultTranslationId = ""
    @State private var translations: [TranslationModule] = []
    @State private var aliases: [String: String] = [:]
    @State private var names: (id: LampExactID, books: [Int: String])?

    private var translationId: String {
        providedTranslationId ?? selectedTranslationIdString ?? defaultTranslationId
    }

    private func heldTranslation(_ id: String) -> String {
        aliases[id] ?? id
    }

    private func translation(for id: String) -> TranslationModule? {
        let held = heldTranslation(id)
        return translations.first { LampExactID.same($0.id, held) }
    }

    // Translation abbreviation for display
    private var translationAbbreviation: String {
        translation(for: translationId)?.abbreviation ?? translationId
    }

    // Convenience initializer for sheet presentation (GRDB version)
    init(
        isPresented: Binding<Bool>,
        translationId: String,
        requestScrollToVerseId: Binding<Int?>,
        requestScrollAnimated: Binding<Bool>,
        initialSearchText: String = "",
        initialSearchMode: SearchMode? = nil,
        initialSearchScope: SearchScope? = nil,
        fontSize: Int = 18,
        readerTranslationId: String? = nil
    ) {
        self.isPresentedBinding = isPresented
        self.providedTranslationId = translationId
        self.hostReaderTranslationId = readerTranslationId
        self.requestScrollToVerseIdBinding = requestScrollToVerseId
        self.requestScrollAnimatedBinding = requestScrollAnimated
        self.initialSearchText = initialSearchText
        self.initialSearchMode = initialSearchMode
        self.initialSearchScope = initialSearchScope
        self.fontSize = fontSize
    }

    // Convenience initializer for navigation destination (standalone)
    init(initialSearchText: String = "", initialSearchMode: SearchMode? = nil, initialSearchScope: SearchScope? = nil, fontSize: Int = 18) {
        self.isPresentedBinding = nil
        self.providedTranslationId = nil
        self.requestScrollToVerseIdBinding = nil
        self.requestScrollAnimatedBinding = nil
        self.initialSearchText = initialSearchText
        self.initialSearchMode = initialSearchMode
        self.initialSearchScope = initialSearchScope
        self.fontSize = fontSize
    }

    // Shared state manager for persistence across navigation
    @ObservedObject private var stateManager = SearchStateManager.shared

    @State private var searchTask: Task<Void, Never>?
    @State private var selectedTranslationIdString: String? = nil  // For standalone mode translation selection (GRDB String ID)
    @AppStorage("searchContextAmount") private var contextAmount: SearchContextAmount = .oneVerse
    @AppStorage(SearchHistoryStore.key) private var searchHistoryData: Data = Data()
    @AppStorage("searchMode") private var searchMode: SearchMode = .text
    @AppStorage("searchScope") private var searchScope: SearchScope = .bible
    // Convenience accessors for current scope's state
    private var bibleSearchText: String {
        get { stateManager.bibleSearchText }
        nonmutating set { stateManager.bibleSearchText = newValue }
    }
    private var moduleSearchText: String {
        get { stateManager.moduleSearchText }
        nonmutating set { stateManager.moduleSearchText = newValue }
    }
    private var searchResults: [SearchResult] {
        get { stateManager.bibleSearchResults }
        nonmutating set { stateManager.bibleSearchResults = newValue }
    }
    private var moduleSearchResults: [ModuleSearchResult] {
        get { stateManager.moduleSearchResults }
        nonmutating set { stateManager.moduleSearchResults = newValue }
    }
    private var moduleMoreIn: Set<ModuleType> {
        get { stateManager.moduleMoreIn }
        nonmutating set { stateManager.moduleMoreIn = newValue }
    }
    private var moduleTypeFocus: ModuleType? {
        get { stateManager.moduleTypeFocus }
        nonmutating set { stateManager.moduleTypeFocus = newValue }
    }
    private var isSearching: Bool {
        get { stateManager.isSearching }
        nonmutating set { stateManager.isSearching = newValue }
    }
    private var resultLimit: Int {
        get { searchScope == .modules ? stateManager.moduleResultLimit : stateManager.bibleResultLimit }
        nonmutating set {
            if searchScope == .modules {
                stateManager.moduleResultLimit = newValue
            } else {
                stateManager.bibleResultLimit = newValue
            }
        }
    }
    private var totalResultCount: Int {
        get { searchScope == .modules ? stateManager.moduleTotalResultCount : stateManager.bibleTotalResultCount }
        nonmutating set {
            if searchScope == .modules {
                stateManager.moduleTotalResultCount = newValue
            } else {
                stateManager.bibleTotalResultCount = newValue
            }
        }
    }
    private var resultsVisible: Bool {
        get { searchScope == .modules ? stateManager.moduleResultsVisible : stateManager.bibleResultsVisible }
        nonmutating set {
            if searchScope == .modules {
                stateManager.moduleResultsVisible = newValue
            } else {
                stateManager.bibleResultsVisible = newValue
            }
        }
    }

    // Whether we're in standalone mode (can select translation)
    private var isStandaloneMode: Bool {
        providedTranslationId == nil
    }

    // Computed binding for current scope's search text
    private var searchText: Binding<String> {
        Binding(
            get: { searchScope == .modules ? moduleSearchText : bibleSearchText },
            set: { newValue in
                if searchScope == .modules {
                    moduleSearchText = newValue
                } else {
                    stateManager.typeBibleSearch(newValue)
                }
            }
        )
    }

    private var currentSearchText: String {
        searchScope == .modules ? moduleSearchText : bibleSearchText
    }

    // All available translations for picker (excluding hidden)
    private var availableTranslations: [TranslationModule] {
        LampModuleSelection.visible(translations, hiddenIDs: parseHiddenTranslationIds(settings?.hiddenTranslations ?? ""),
                                    preferredIDs: [], id: \.id).sorted { $0.name < $1.name }
    }

    // Module search
    private let moduleSearch = ModuleSearch.shared

    // Module search filters
    @State private var showModuleFilters: Bool = false
    @State private var filterModuleIds: Set<String>? = nil
    @State private var moduleSearchMode: ModuleSearchMode = .text
    @State private var filterTags: Set<String> = []
    @State private var availableModules: [SearchableModule] = []
    /// Bumped by each restore from history, so one overtaken while it reads
    /// the modules doesn't apply its filters over the newer.
    @State private var restoreGeneration = 0
    @State private var availableTags: [String] = []
    @State private var availableHighlightColors: [HighlightColor] = []
    @State private var filterLoadGeneration = 0

    // Highlight color search
    @State private var filterHighlightColors: Set<String> = []  // For text search color filtering
    @State private var selectedSearchColors: Set<String> = []  // Colors selected in color search mode
    /// Styles and themes chosen with the colours: Highlights' "Marked as".
    @State private var selectedSearchStyles: Set<LampHighlightStyle> = []
    @State private var selectedSearchThemes: Set<LampHighlightMark> = []
    @State private var markChoices = HighlightMarkChoices()
    @State private var colorSearchTranslationId: String? = nil  // Filter by translation in color search mode

    // Module result sheets
    @State private var selectedArticle: DictionaryArticlePlace?
    @Environment(\.readerLexicon) private var readerLexicon
    @State private var selectedLexiconEntry: PhoneWordLookup?
    @State private var selectedDevotional: ModuleSearchResult? = nil
    @State private var selectedNote: ModuleSearchResult? = nil
    @State private var selectedCommentary: ModuleSearchResult? = nil
    /// A commentary's front-matter section a result opens, in the link sheet.
    @State private var selectedCommentaryPage: CommentaryLinkPage? = nil
    @State private var selectedBookSection: ModuleSearchResult? = nil
    @State private var analysisItem: StrongsAnalysisItem? = nil
    @State private var selectedPlan: ModuleSearchResult? = nil
    @State private var selectedQuiz: ModuleSearchResult? = nil
    @State private var selectedHighlight: ModuleSearchResult? = nil
    /// Why a highlight wasn't removed. Not the highlights' own notice, which
    /// the reader beneath shows.
    @State private var removalFailure: String?
    @State private var selectedTranslation: ModuleSearchResult? = nil

    private var moduleSearchPlaceholder: String {
        if searchScope == .modules {
            return moduleSearchMode.placeholder
        }
        return searchMode.placeholder
    }

    /// Whether the current translation carries Strong's tags, as its features
    /// say: read, not searched for, since `"strongs": false` names the word too.
    private var translationHasStrongsAnnotations: Bool? {
        guard let translation = translation(for: translationId) else {
            return nil
        }
        return translation.features?.strongs == true
    }

    /// Count of active module search filters
    private var moduleFilterCount: Int {
        var count = 0
        if filterModuleIds != nil { count += 1 }
        if !filterTags.isEmpty { count += 1 }
        if moduleSearchMode == .text && !filterHighlightColors.isEmpty { count += 1 }
        if moduleSearchMode == .highlightColor && colorSearchTranslationId != nil { count += 1 }
        return count
    }

    private var searchHistory: LampSearchHistory {
        LampSearchHistory.decoded(from: searchHistoryData)
    }

    private var bookRange: ClosedRange<Int>? {
        get { stateManager.bookRange }
        nonmutating set { stateManager.bookRange = newValue }
    }

    /// The search on screen, with every filter that shaped it.
    private var currentHistoryEntry: LampSearchHistory.Entry {
        let query = currentSearchText.trimmingCharacters(in: .whitespacesAndNewlines)
        if searchScope == .bible {
            let isStrongs = searchMode == .strongs
            return LampSearchHistory.Entry(
                query: isStrongs ? "" : query,
                kinds: [.translation],
                translationID: isStandaloneMode ? stateManager.asked(for: translationId) : translationId,
                bookRange: bookRange,
                strongsKey: isStrongs ? (LampStrongsKey.typedKey(query) ?? LampStrongsKey.normalized(query)) : nil
            )
        }
        switch moduleSearchMode {
        case .text:
            return LampSearchHistory.Entry(
                query: query,
                moduleIDs: filterModuleIds,
                bookRange: bookRange,
                highlightColors: filterHighlightColors.isEmpty ? nil : filterHighlightColors,
                devotionalCriteria: filterTags.isEmpty ? nil : LampDevotionalSearchCriteria(tags: filterTags)
            )
        case .strongsKey:
            return LampSearchHistory.Entry(
                query: "",
                kinds: [.dictionary, .translation],
                moduleIDs: filterModuleIds,
                strongsKey: LampStrongsKey.typedKey(query) ?? query.uppercased()
            )
        case .highlightColor:
            // Core keeps a search with words; a list by marks alone isn't
            // a search to go back to.
            return LampSearchHistory.Entry(
                query: query,
                kinds: [.highlights],
                moduleIDs: filterModuleIds,
                translationID: colorSearchTranslationId,
                bookRange: bookRange,
                highlightColors: selectedSearchColors.isEmpty ? nil : selectedSearchColors,
                highlightStyles: selectedSearchStyles,
                highlightThemes: selectedSearchThemes
            )
        }
    }

    /// Keeps the search on screen; core decides whether it is worth keeping.
    private func recordSearch(_ submitted: LampSearchHistory.Entry, resultCount: Int) {
        var history = searchHistory
        if history.record(submitted, resultCount: resultCount) {
            searchHistoryData = history.encoded()
        }
    }

    /// Puts back the scope and every filter a search ran with, then runs it.
    private func restore(_ entry: LampSearchHistory.Entry) {
        restoreGeneration += 1
        bookRange = entry.bookRange
        if SearchHistoryStore.isBibleSearch(entry) {
            searchScope = .bible
            if isStandaloneMode, let translationId = entry.translationID {
                // Remembered as it was then: as read now.
                selectedTranslationIdString = stateManager.replay(
                    translationId, reading: TranslationDatabase.shared.reading
                )
            }
            searchMode = entry.strongsKey == nil ? .text : .strongs
            bibleSearchText = entry.strongsKey ?? entry.query
        } else {
            searchScope = .modules
            if entry.kinds == [.highlights] {
                moduleSearchMode = .highlightColor
                selectedSearchColors = entry.highlightColors ?? []
                selectedSearchStyles = entry.highlightStyles ?? []
                selectedSearchThemes = entry.highlightThemes ?? []
                colorSearchTranslationId = entry.translationID.map(heldTranslation)
                moduleSearchText = entry.query
            } else if let key = entry.strongsKey {
                moduleSearchMode = .strongsKey
                moduleSearchText = key
            } else {
                moduleSearchMode = .text
                filterTags = entry.devotionalCriteria?.tags ?? []
                filterHighlightColors = entry.highlightColors ?? []
                moduleSearchText = entry.query
            }
        }
        // A module still here by its exact ID stays: a dictionary called
        // "BSB" is not BSBs. A translation no longer here by that spelling is
        // the one installed now. Set before the mode's own handler trims the
        // filter to what's installed, so nothing it keeps is lost.
        func resolved(_ ids: Set<String>, known: Set<String>) -> Set<String> {
            Set(ids.map { known.contains($0) ? $0 : heldTranslation($0) })
        }
        guard !SearchHistoryStore.isBibleSearch(entry) else {
            DispatchQueue.main.async { submitSearch() }
            return
        }
        guard let remembered = entry.moduleIDs else {
            filterModuleIds = nil
            DispatchQueue.main.async { submitSearch() }
            return
        }
        if !availableModules.isEmpty {
            filterModuleIds = resolved(remembered, known: Set(availableModules.map(\.id)))
            DispatchQueue.main.async { submitSearch() }
            return
        }
        // The filter's list not loaded yet: every searchable module, read off
        // the main thread. A restore overtaken meanwhile stands down.
        let generation = restoreGeneration
        let restoredText = moduleSearchText
        let restoredScope = searchScope
        let restoredMode = moduleSearchMode
        Task { @MainActor in
            let known = await Task.detached(priority: .userInitiated) {
                let source = await Self.highlightSource(includeMarks: false)
                return Set(ModuleSearch.shared.getSearchableModules(highlights: source).map(\.id))
            }.value
            guard generation == restoreGeneration, moduleSearchText == restoredText,
                  searchScope == restoredScope, moduleSearchMode == restoredMode else { return }
            filterModuleIds = resolved(remembered, known: known)
            submitSearch()
        }
    }

    /// What a remembered search covered, for its line in the menu.
    private func historySummary(_ entry: LampSearchHistory.Entry) -> String {
        var parts: [String] = []
        if SearchHistoryStore.isBibleSearch(entry) {
            if let id = entry.translationID,
               let translation = translation(for: id) {
                parts.append(translation.abbreviation)
            }
            if entry.strongsKey != nil { parts.append("Strong's") }
        } else {
            if entry.strongsKey != nil {
                parts.append("Strong's Key")
            } else if entry.kinds == [.highlights] {
                parts.append("Highlights")
            } else {
                parts.append("Modules")
            }
            if let ids = entry.moduleIDs, !ids.isEmpty {
                parts.append(ids.count == 1 ? "1 module" : "\(ids.count) modules")
            }
            if let tags = entry.devotionalCriteria?.tags, !tags.isEmpty {
                parts.append(tags.count == 1 ? "1 tag" : "\(tags.count) tags")
            }
        }
        if let range = entry.bookRange {
            parts.append(SearchBookRange.name(of: range))
        }
        return parts.joined(separator: " · ")
    }

    /// The books searched; choosing one runs the search again.
    @ViewBuilder
    private var bookRangeMenu: some View {
        Menu {
            Picker("Books", selection: Binding(get: { bookRange }, set: { bookRange = $0 })) {
                Text(SearchBookRange.name(of: nil)).tag(ClosedRange<Int>?.none)
                Text(SearchBookRange.name(of: SearchBookRange.oldTestament)).tag(Optional(SearchBookRange.oldTestament))
                Text(SearchBookRange.name(of: SearchBookRange.newTestament)).tag(Optional(SearchBookRange.newTestament))
            }
            Menu("One Book") {
                ForEach(1...66, id: \.self) { book in
                    Button {
                        bookRange = book...book
                    } label: {
                        if bookRange == book...book {
                            Label(BookOsisCache.shared.displayName(for: book), systemImage: "checkmark")
                        } else {
                            Text(BookOsisCache.shared.displayName(for: book))
                        }
                    }
                }
            }
        } label: {
            Label(
                searchScope == .modules
                    ? "Verses and Highlights In: \(SearchBookRange.name(of: bookRange))"
                    : "Books: \(SearchBookRange.name(of: bookRange))",
                systemImage: "books.vertical"
            )
        }
    }

    var body: some View {
        ZStack {
            if settings != nil {
                searchContent
            } else {
                ProgressView()
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .lampScreenBar { searchHeader }
        .task {
            let loaded = await Task.detached {
                let translations = (try? TranslationDatabase.shared.getAllTranslations()) ?? []
                let renamed = Set(LampTranslationID.renamed.keys).union(LampTranslationID.renamed.values)
                let aliases = Dictionary(uniqueKeysWithValues: renamed.map { ($0, TranslationDatabase.shared.held($0)) })
                let settings = UserDatabase.shared.getSettings()
                return (settings, translations, aliases, settings.readerTranslation)
            }.value
            guard !Task.isCancelled else { return }
            translations = loaded.1
            aliases = loaded.2
            defaultTranslationId = loaded.3
            selectedTranslationIdString = stateManager.resumeTranslation(
                host: providedTranslationId, installed: loaded.1.map(\.id)
            )
            if isStandaloneMode, selectedTranslationIdString == nil { stateManager.endStandIn() }
            settings = loaded.0
        }
        .task(id: LampExactID(translationId)) {
            let id = translationId
            guard !id.isEmpty else { return }
            let books = await Task.detached {
                TranslationDatabase.shared.ownBookNames(translationId: id)
            }.value
            guard !Task.isCancelled else { return }
            names = (LampExactID(id), books)
        }
    }

    private var searchContent: some View {
        VStack(spacing: 0) {
            textSearchBar
            if isHighlightsScope {
                highlightMarksBar
            }

            // Module search filters
            if searchScope == .modules && showModuleFilters {
                moduleFilterSection
            }

            Divider()

            searchOffers

            // Content - frame ensures consistent sizing during state transitions
            Group {
                // Something to search for: words, or Highlights, which
                // lists every highlight with nothing typed
                let hasValidInput = !currentSearchText.isEmpty || isHighlightsScope
                if !hasValidInput {
                    emptySearchState
                } else if isSearching {
                    loadingState
                } else if !resultsVisible {
                    // Prompt to submit search
                    readyToSearchState
                } else if searchScope == .modules ? stateManager.moduleSearchFailed : stateManager.bibleSearchFailed {
                    ContentUnavailableView("Search Failed", systemImage: "exclamationmark.triangle",
                                           description: Text("Lamp couldn’t finish the search. Please try again."))
                } else if searchScope == .modules {
                    if moduleSearchResults.isEmpty {
                        moduleNoResultsState
                    } else {
                        moduleResultsList
                    }
                } else if searchResults.isEmpty {
                    noResultsState
                } else {
                    resultsList
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            // Here rather than on a list: the offer above the results
            // opens it when there are none.
            .lampSheet(item: $analysisItem) { item in
                StrongsAnalysisSheet(
                    key: item.key,
                    translationId: translationId,
                    bookRange: bookRange,
                    reader: analysisReader
                )
            }
        }
        .onChange(of: bibleSearchText) {
            guard searchScope == .bible else { return }
            resultsVisible = false
            leaveStrongsModeIfNoKey()
        }
        .onChange(of: stateManager.bookRange) {
            if !currentSearchText.isEmpty && resultsVisible {
                submitSearch()
            }
        }
        .onChange(of: moduleSearchText) {
            guard searchScope == .modules else { return }
            resultsVisible = false
            showEveryModuleType()
            // Without words, Highlights lists them all again.
            if isHighlightsScope && moduleSearchText.isEmpty {
                submitSearch()
            }
        }
        .onChange(of: searchMode) {
            // Clear results and auto-submit when switching modes with text
            searchResults = []
            totalResultCount = 0
            if !currentSearchText.isEmpty {
                submitSearch()
            } else {
                resultsVisible = false
            }
        }
        .onChange(of: moduleSearchMode) {
            // Clear module filter if selected modules aren't valid for new mode
            if let selectedIds = filterModuleIds {
                let validIds = Set(filteredAvailableModules.map { $0.id })
                let filteredSelection = selectedIds.intersection(validIds)
                filterModuleIds = filteredSelection.isEmpty ? nil : filteredSelection
            }
            // Clear results when switching module search modes
            moduleSearchResults = []
            totalResultCount = 0
            resultsVisible = false
            showEveryModuleType()
            if isHighlightsScope { submitSearch() }
        }
        .onChange(of: searchScope) {
            // Clear results when switching scope - don't auto-search, let user see their previous text
            searchResults = []
            moduleSearchResults = []
            totalResultCount = 0
            resultsVisible = false
            showEveryModuleType()
            if isHighlightsScope { submitSearch() }
        }
        .onAppear {
            SearchHistoryStore.migrateLegacy()

            // Load available modules, tags, and colors for filters
            loadFilterOptions()

            // Override scope if specified (e.g., from lexicon Strong's search)
            if let scope = initialSearchScope {
                searchScope = scope
            }
            if stateManager.showsAllHighlights {
                stateManager.showsAllHighlights = false
                // All of them: nothing an earlier search narrowed by
                moduleSearchText = ""
                bookRange = nil
                colorSearchTranslationId = nil
                selectedSearchColors = []
                selectedSearchStyles = []
                selectedSearchThemes = []
                showHighlights()
            }

            // Use initial search text if provided - submit immediately
            if !initialSearchText.isEmpty {
                searchText.wrappedValue = initialSearchText
                // Use provided mode if specified, otherwise auto-detect
                if let mode = initialSearchMode {
                    searchMode = mode
                } else {
                    detectInitialStrongsSearch()
                }
                // Auto-detect key search for module scope (Strong's/BDB IDs)
                if searchScope == .modules {
                    autoDetectInitialKeySearch()
                }
                // Use async to ensure submitSearch runs after state updates
                DispatchQueue.main.async {
                    submitSearch()
                }
            }
            // Otherwise, previous results are already preserved in stateManager
        }
        .onReceive(NotificationCenter.default.publisher(for: .personalDataWiped)) { _ in
            selectedNote = nil
            selectedDevotional = nil
            // One under way may have read what went.
            if searchScope == .modules, stateManager.moduleResultsVisible { submitSearch() }
        }
        .alert("Couldn’t Remove the Highlight", isPresented: Binding(
            get: { removalFailure != nil },
            set: { if !$0 { removalFailure = nil } }
        )) {
            Button("OK", role: .cancel) {}
        } message: {
            Text(removalFailure ?? "")
        }
        .onDisappear {
            searchTask?.cancel()
            stateManager.cancelPendingSearch()
            // A restore still reading the modules stands down too.
            restoreGeneration += 1
        }
    }

    private var scopeMenu: some View {
        Menu {
            // Scope selection
            ForEach(SearchScope.allCases, id: \.self) { scope in
                Button {
                    if scope == .modules && isHighlightsScope {
                        moduleSearchMode = .text
                    }
                    searchScope = scope
                } label: {
                    if scope == searchScope && !isHighlightsScope {
                        Label(scope.rawValue, systemImage: "checkmark")
                    } else {
                        Label(scope.rawValue, systemImage: scope.icon)
                    }
                }
            }
            // Highlights is the Modules scope's list of them,
            // offered as a scope of its own as the Mac has it.
            Button {
                showHighlights()
            } label: {
                Label(ModuleSearchMode.highlightColor.displayName,
                      systemImage: isHighlightsScope ? "checkmark" : ModuleSearchMode.highlightColor.icon)
            }

            // Translation selection (only in standalone mode for Bible scope)
            if isStandaloneMode && searchScope == .bible {
                Divider()
                Menu {
                    TranslationLanguageSections(translations: availableTranslations) { items in
                        ForEach(items, id: \.id) { trans in
                            Button {
                                selectedTranslationIdString = trans.id
                                stateManager.endStandIn()
                                // Clear results when changing translation
                                searchResults = []
                                resultsVisible = false
                            } label: {
                                if trans.id == translationId {
                                    Label(trans.name, systemImage: "checkmark")
                                } else {
                                    Text(trans.name)
                                }
                            }
                        }
                    }
                } label: {
                    Label("Translation: \(translationAbbreviation)", systemImage: "book.closed")
                }
            }

            Divider()
            bookRangeMenu
        } label: {
            VStack(spacing: 0) {
                Text("Search").font(.system(size: 14, weight: .bold))
                HStack(spacing: 4) {
                    Image(systemName: isHighlightsScope ? ModuleSearchMode.highlightColor.icon : searchScope.icon)
                    Text(isHighlightsScope ? ModuleSearchMode.highlightColor.displayName
                         : searchScope == .bible ? translationAbbreviation : searchScope.rawValue)
                    if let books = SearchBookRange.shortName(of: bookRange) {
                        Text("· \(books)").foregroundStyle(.secondary)
                    }
                    Image(systemName: "chevron.down").foregroundStyle(.secondary)
                }
                .font(.caption2)
            }
            .padding(.horizontal, 16)
            .frame(height: 44)
        }
        .menuIndicator(.hidden)
    }

    private var searchHeader: some View {
        LampScreenHeader(close: isStandaloneMode ? nil : dismissView) {
            scopeMenu
        } actions: {
            // Filter button with badge (modules only)
            if searchScope == .modules {
                Button {
                    withAnimation(.easeInOut(duration: 0.2)) {
                        showModuleFilters.toggle()
                    }
                } label: {
                    HStack(spacing: 0) {
                        Image(systemName: showModuleFilters ? "line.3.horizontal.decrease.circle.fill" : "line.3.horizontal.decrease.circle")
                        if moduleFilterCount > 0 {
                            Text("\(moduleFilterCount)")
                                .font(.system(size: 10, weight: .bold))
                                .foregroundColor(.white)
                                .frame(minWidth: 14, minHeight: 14)
                                .background(Color.accentColor)
                                .clipShape(Circle())
                                .offset(x: -6, y: -8)
                        }
                    }
                }
                .frame(width: 44, height: 44)
                .accessibilityLabel("Module Filters")
                .accessibilityValue(String(moduleFilterCount))
                .modifier(HeaderGlass(shape: Circle()))
            }
            LampHeaderMore {
                // Context amount setting (only for Bible scope)
                if searchScope == .bible {
                    Menu {
                        Picker("Context", selection: $contextAmount) {
                            ForEach(SearchContextAmount.allCases, id: \.self) { amount in
                                Text(amount.label).tag(amount)
                            }
                        }
                    } label: {
                        Label("Preview Context", systemImage: "rectangle.expand.vertical")
                    }

                    Divider()
                }

                // One history for both scopes; choosing an entry
                // returns to the scope it ran in.
                if !searchHistory.entries.isEmpty {
                    Menu {
                        ForEach(searchHistory.entries) { entry in
                            Button {
                                restore(entry)
                            } label: {
                                Label {
                                    Text(entry.strongsKey ?? entry.query)
                                    Text(historySummary(entry))
                                } icon: {
                                    Image(systemName: SearchHistoryStore.isBibleSearch(entry)
                                        ? SearchScope.bible.icon : SearchScope.modules.icon)
                                }
                            }
                        }

                        Divider()

                        Button(role: .destructive) {
                            searchHistoryData = LampSearchHistory().encoded()
                        } label: {
                            Label("Clear History", systemImage: "trash")
                        }
                    } label: {
                        Label("Recent Searches", systemImage: "clock.arrow.circlepath")
                    }
                } else {
                    Label("No Recent Searches", systemImage: "clock.arrow.circlepath")
                        .foregroundStyle(.secondary)
                }
            }
        }
    }

    @concurrent private nonisolated static func highlightSource(includeMarks: Bool) async -> HighlightStore.SearchSource {
        do { return try await HighlightStore(database: .shared).searchSource(includeMarks: includeMarks) }
        catch { return .init(failed: true) }
    }

    /// Load modules, tags, themes and distinct colours off the main actor.
    /// The filters keep what they had until the new lists arrive, and a load
    /// that a later one overtakes drops its result.
    private func loadFilterOptions() {
        filterLoadGeneration &+= 1
        let generation = filterLoadGeneration
        let moduleSearch = moduleSearch
        Task {
            let (modules, tags, colors, marks, translations) = await Task.detached(priority: .userInitiated) {
                let source = await Self.highlightSource(includeMarks: false)
                let translations = (try? TranslationDatabase.shared.getAllTranslations()) ?? []
                return (
                    moduleSearch.getSearchableModules(highlights: source),
                    await moduleSearch.getAllDevotionalTags(),
                    moduleSearch.getAllHighlightColors(source),
                    HighlightMarkChoices.load(source),
                    translations.filter { translation in
                        source.sets.contains { LampTranslationID.sameTranslation($0.translationId, translation.id) }
                    }
                )
            }.value
            guard generation == filterLoadGeneration else { return }
            availableModules = modules
            availableTags = tags
            availableHighlightColors = colors
            markChoices = marks
            highlightTranslations = translations
        }
    }

    // MARK: - Text Search Bar

    /// Standard text/key search bar
    private var textSearchBar: some View {
        HStack(spacing: 8) {
            // Search mode selector
            if searchScope == .modules {
                Menu {
                    ForEach(ModuleSearchMode.allCases, id: \.self) { mode in
                        Button {
                            moduleSearchMode = mode
                            moduleSearchResults = []
                            totalResultCount = 0
                        } label: {
                            Label(mode.displayName, systemImage: mode.icon)
                        }
                    }
                } label: {
                    SearchModeMenuLabel(systemImage: moduleSearchMode.icon)
                }
                .accessibilityLabel("Search mode")
                .accessibilityValue(moduleSearchMode.displayName)
                .tint(Color.secondary)
            } else if translationHasStrongsAnnotations == true {
                // Bible search mode selector (only if translation supports Strong's)
                Menu {
                    ForEach(SearchMode.allCases, id: \.self) { mode in
                        Button {
                            searchMode = mode
                        } label: {
                            Label(mode.rawValue, systemImage: mode.icon)
                        }
                    }
                } label: {
                    SearchModeMenuLabel(systemImage: searchMode.icon)
                }
                .accessibilityLabel("Search mode")
                .accessibilityValue(searchMode.rawValue)
                .tint(Color.secondary)
            } else {
                Image(systemName: "magnifyingglass")
                    .foregroundStyle(.secondary)
            }

            TextField(moduleSearchPlaceholder, text: searchText)
                .textInputAutocapitalization(.never)
                .autocorrectionDisabled()
                .keyboardType(searchBarKeyboardType)
                .submitLabel(.search)
                .onSubmit {
                    submitSearch()
                }

            if !currentSearchText.isEmpty {
                Button {
                    searchText.wrappedValue = ""
                    if searchScope == .bible {
                        stateManager.clearBibleResults()
                    } else {
                        stateManager.clearModuleResults()
                    }
                } label: {
                    Image(systemName: "xmark.circle.fill")
                        .foregroundStyle(.secondary)
                }
                .buttonStyle(.plain)
            }
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 10)
        .background(Color(UIColor.secondarySystemBackground), in: Capsule())
        .padding(.horizontal)
        .padding(.top, 8)
        .padding(.bottom, 8)
    }

    private var searchBarKeyboardType: UIKeyboardType {
        if searchScope == .bible && searchMode == .strongs {
            return .asciiCapable
        } else if moduleSearchMode == .strongsKey {
            return .asciiCapable
        }
        return .default
    }

    // MARK: - Highlights

    /// Search's Highlights: the Modules scope's list of them.
    private var isHighlightsScope: Bool {
        searchScope == .modules && moduleSearchMode == .highlightColor
    }

    /// Opens Highlights, which lists every highlight at once.
    private func showHighlights() {
        let wasShown = isHighlightsScope
        searchScope = .modules
        moduleSearchMode = .highlightColor
        // Nothing changed for the handlers to list them: list them here.
        if wasShown { submitSearch() }
    }

    private var hasHighlightMarks: Bool {
        !selectedSearchColors.isEmpty || !selectedSearchStyles.isEmpty || !selectedSearchThemes.isEmpty
    }

    /// What the menu's label says is chosen.
    private var highlightMarksSummary: String {
        let names = markChoices.themes.filter { selectedSearchThemes.contains($0.mark) }.map(\.name)
            + markChoices.colors.filter { selectedSearchColors.contains($0.hex) }.map(\.name)
            + HighlightStyle.allCases.filter { selectedSearchStyles.contains($0.core) }.map(\.displayName)
        switch names.count {
        case 0: return "Anything"
        case 1, 2: return names.joined(separator: ", ")
        default: return "\(names.count) marks"
        }
    }

    /// Highlights' "Marked as": themes, colours and styles chosen together,
    /// as the Mac's picker offers them. Colours and styles narrow each other;
    /// a theme's highlights are found besides (core's
    /// `LampHighlightSearch.matches`). Each choice lists again.
    private var highlightMarksBar: some View {
        HStack(spacing: 8) {
            Menu {
                if !markChoices.themes.isEmpty {
                    Section("Themes") {
                        ForEach(markChoices.themes) { theme in
                            Toggle(isOn: markBinding(theme.mark, in: $selectedSearchThemes)) {
                                Label {
                                    Text(theme.name)
                                } icon: {
                                    Image(uiImage: HighlightMarkSwatch.image(
                                        color: HighlightColor(hex: theme.mark.color), style: HighlightStyle(theme.mark.style)
                                    ))
                                }
                            }
                        }
                    }
                }
                Section("Colors") {
                    ForEach(markChoices.colors) { color in
                        Toggle(isOn: markBinding(color.hex, in: $selectedSearchColors)) {
                            Label {
                                Text(color.name)
                            } icon: {
                                Image(uiImage: HighlightMarkSwatch.image(color: color, style: .highlight))
                            }
                        }
                    }
                }
                Section("Styles") {
                    ForEach(HighlightStyle.allCases, id: \.self) { style in
                        Toggle(isOn: markBinding(style.core, in: $selectedSearchStyles)) {
                            Label {
                                Text(style.displayName)
                            } icon: {
                                Image(uiImage: HighlightMarkSwatch.image(color: HighlightColor(hex: "8E8E93"), style: style))
                            }
                        }
                    }
                }
            } label: {
                HStack(spacing: 4) {
                    Text("Marked as")
                        .foregroundStyle(.secondary)
                    Text(highlightMarksSummary)
                        .lineLimit(1)
                    Image(systemName: "chevron.up.chevron.down")
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                }
            }
            // Several can be chosen without opening it again.
            .menuActionDismissBehavior(.disabled)
            .tint(.primary)

            Spacer(minLength: 0)

            if hasHighlightMarks {
                Button("Clear") {
                    selectedSearchColors = []
                    selectedSearchStyles = []
                    selectedSearchThemes = []
                    submitSearch()
                }
            }
        }
        .font(.subheadline)
        .padding(.horizontal, 20)
        .padding(.bottom, 8)
    }

    /// A mark's place in the chosen ones, which lists again when changed.
    private func markBinding<Mark: Hashable>(_ mark: Mark, in marks: Binding<Set<Mark>>) -> Binding<Bool> {
        Binding(
            get: { marks.wrappedValue.contains(mark) },
            set: { isOn in
                if isOn { marks.wrappedValue.insert(mark) } else { marks.wrappedValue.remove(mark) }
                submitSearch()
            }
        )
    }

    /// Translations that have highlight sets
    @State private var highlightTranslations: [TranslationModule] = []

    // MARK: - Module Filter Section

    /// Modules available for filtering based on current search mode
    private var filteredAvailableModules: [SearchableModule] {
        switch moduleSearchMode {
        case .text:
            return availableModules
        case .strongsKey:
            // Only dictionaries and translations support Strong's key search
            return availableModules.filter { $0.type == .dictionary || $0.type == .translation }
        case .highlightColor:
            // No module filter for highlight color mode (use translation filter instead)
            return []
        }
    }

    private var moduleFilterSection: some View {
        VStack(alignment: .leading, spacing: 12) {
            // Module picker for filtering specific modules (not shown in highlight color mode)
            if !filteredAvailableModules.isEmpty {
                HStack {
                    ModuleFilterPicker(
                        availableModules: filteredAvailableModules,
                        selectedModuleIds: $filterModuleIds,
                        onChanged: {
                            if !currentSearchText.isEmpty {
                                DispatchQueue.main.async { submitSearch() }
                            }
                        }
                    )
                    Spacer()
                }
                .padding(.horizontal)
            }

            // Devotional-specific: Tags filter (only in text mode)
            if moduleSearchMode == .text && !availableTags.isEmpty {
                VStack(alignment: .leading, spacing: 4) {
                    Text("Tags")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .padding(.horizontal)

                    ScrollView(.horizontal, showsIndicators: false) {
                        HStack(spacing: 6) {
                            ForEach(availableTags, id: \.self) { tag in
                                FilterChip(
                                    title: tag,
                                    isSelected: filterTags.contains(tag)
                                ) {
                                    if filterTags.contains(tag) {
                                        filterTags.remove(tag)
                                    } else {
                                        filterTags.insert(tag)
                                    }
                                    if !currentSearchText.isEmpty {
                                        DispatchQueue.main.async { submitSearch() }
                                    }
                                }
                            }
                        }
                        .padding(.horizontal)
                    }
                }
            }

            // Highlight color filter (only in text mode)
            if moduleSearchMode == .text && !availableHighlightColors.isEmpty {
                VStack(alignment: .leading, spacing: 4) {
                    Text("Filter by Highlight Color")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .padding(.horizontal)

                    ScrollView(.horizontal, showsIndicators: false) {
                        HStack(spacing: 8) {
                            ForEach(availableHighlightColors, id: \.hex) { color in
                                Button {
                                    if filterHighlightColors.contains(color.hex) {
                                        filterHighlightColors.remove(color.hex)
                                    } else {
                                        filterHighlightColors.insert(color.hex)
                                    }
                                    if !currentSearchText.isEmpty {
                                        DispatchQueue.main.async { submitSearch() }
                                    }
                                } label: {
                                    Circle()
                                        .fill(color.color)
                                        .frame(width: 28, height: 28)
                                        .overlay {
                                            if filterHighlightColors.contains(color.hex) {
                                                Image(systemName: "checkmark")
                                                    .font(.caption.bold())
                                                    .foregroundStyle(.white)
                                            }
                                        }
                                        .overlay {
                                            Circle()
                                                .strokeBorder(filterHighlightColors.contains(color.hex) ? Color.primary : Color.clear, lineWidth: 2)
                                        }
                                }
                            }
                        }
                        .padding(.horizontal)
                    }
                }
            }

            // Translation filter for color search mode
            if moduleSearchMode == .highlightColor && highlightTranslations.count > 1 {
                VStack(alignment: .leading, spacing: 4) {
                    Text("Translation")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .padding(.horizontal)

                    ScrollView(.horizontal, showsIndicators: false) {
                        HStack(spacing: 6) {
                            ForEach(highlightTranslations, id: \.id) { translation in
                                FilterChip(
                                    title: translation.abbreviation.uppercased(),
                                    isSelected: colorSearchTranslationId == translation.id
                                ) {
                                    if colorSearchTranslationId == translation.id {
                                        colorSearchTranslationId = nil
                                    } else {
                                        colorSearchTranslationId = translation.id
                                    }
                                    DispatchQueue.main.async { submitSearch() }
                                }
                            }
                        }
                        .padding(.horizontal)
                    }
                }
            }
        }
        .padding(.vertical, 8)
    }

    // MARK: - View States

    private var emptySearchState: some View {
        let (title, icon, description): (String, String, String) = {
            if searchScope == .modules {
                switch moduleSearchMode {
                case .text:
                    return ("Search Modules", "folder.badge.questionmark", "Search notes, commentaries, devotionals, and dictionaries")
                case .strongsKey:
                    return ("Strong's Key Search", "number", "Enter a Strong's number (H430, G2316)")
                case .highlightColor:
                    return ("Highlights", "highlighter", "Every highlight, by what it is marked as")
                }
            } else {
                if searchMode == .strongs {
                    return ("Strong's Search", "number", "Enter a Strong's number (H430, G2316, TH8804)")
                } else {
                    return ("Search the Bible", "magnifyingglass", "Enter at least 2 characters to search")
                }
            }
        }()
        return ContentUnavailableView(
            title,
            systemImage: icon,
            description: Text(description)
        )
    }

    @ViewBuilder
    private var moduleNoResultsState: some View {
        if let note = SearchScripture.omission(stateManager.moduleUnsearched, shortName: SearchScripture.shortName(of:)) {
            ContentUnavailableView("Search Incomplete", systemImage: "exclamationmark.triangle", description: Text(note))
        } else {
            moduleNoResultsMessage
        }
    }

    private var moduleNoResultsMessage: some View {
        let description: String = {
            if moduleSearchMode == .highlightColor {
                if !currentSearchText.isEmpty {
                    return "No highlighted verses found matching \"\(currentSearchText)\""
                }
                return hasHighlightMarks ? "No highlights are marked that way" : "Nothing has been highlighted yet"
            } else {
                return "No modules found matching \"\(currentSearchText)\""
            }
        }()
        return ContentUnavailableView(
            "No Module Results",
            systemImage: "folder.badge.questionmark",
            description: Text(description)
        )
    }

    /// Group results by module type for sectioned display
    private var groupedModuleResults: [(type: ModuleType, results: [ModuleSearchResult])] {
        let grouped = Dictionary(grouping: moduleSearchResults) { $0.moduleType }
        // In the order the Mac shows them: the Bible first, then the
        // reader's own, then reference works.
        return LampModuleSearch.shelfOrder.compactMap { type in
            if let results = grouped[type], !results.isEmpty {
                return (type: type, results: results)
            }
            return nil
        }
    }

    private var moduleResultsList: some View {
        List {
            // Header with total count, and the way back from one type to all
            Section {
                EmptyView()
            } header: {
                HStack {
                    if moduleTypeFocus != nil {
                        Button {
                            showEveryModuleType(searching: true)
                        } label: {
                            Label("All Results", systemImage: "chevron.left")
                        }
                        Spacer()
                    }
                    if totalResultCount < 0 {
                        Text("\(-totalResultCount)+ results")
                    } else {
                        Text("\(totalResultCount) results")
                    }
                }
            }

            // There may be no Scripture section at all, or only highlights.
            if !moduleSearchResults.contains(where: { $0.moduleType == .translation }),
               let note = SearchScripture.omission(stateManager.moduleUnsearched, shortName: SearchScripture.shortName(of:)) {
                Text(note).font(.footnote).foregroundStyle(.secondary)
            }

            // Grouped results by module type
            ForEach(groupedModuleResults, id: \.type) { group in
                Section {
                    ForEach(group.results) { result in
                        moduleResultRow(result, isLast: result.id == group.results.last?.id)
                    }
                } header: {
                    VStack(alignment: .leading, spacing: 2) {
                        HStack {
                            Text(group.type.displayName)
                            Spacer()
                            // A type cut to its share counts only what's shown.
                            if !moduleMoreIn.contains(group.type) {
                                Text("\(group.results.count)")
                                    .foregroundStyle(.secondary)
                            }
                            if offersMore(of: group.type) {
                                Button {
                                    showModuleType(group.type)
                                } label: {
                                    HStack(spacing: 3) {
                                        Text("More")
                                        Image(systemName: "chevron.right")
                                            .imageScale(.small)
                                    }
                                }
                                .accessibilityLabel("More \(group.type.displayName)")
                            }
                        }
                        if group.type == .translation, let note = scriptureNote {
                            Text(note)
                                .font(.caption)
                                .foregroundStyle(.secondary)
                                .textCase(nil)
                        }
                    }
                }
            }

            // One type's next page; among several, each type's More instead.
            if !offersMoreByType && !moduleMoreIn.isEmpty {
                Button {
                    loadMoreResults()
                } label: {
                    Text("Load More Results")
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 12)
                }
                .modifier(ConditionalGlassButtonStyle())
                .listRowBackground(Color.clear)
                .listRowSeparator(.hidden)
                .listRowInsets(EdgeInsets(top: 8, leading: 16, bottom: 8, trailing: 16))
            }
        }
        .listStyle(.plain)
        .dictionaryArticleSheet(
            $selectedArticle, translationID: translationId, readerTranslationID: resultsReader(shown: nil).translationID
        ) { verse in
            let reader = resultsReader(shown: nil)
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.3) { reader.open(verse) }
        }
        .lampSheet(item: $selectedLexiconEntry) { lookup in
            lookup.view(translationID: translationId)
        }
        .lampSheet(item: $selectedDevotional) { result in
            DevotionalEntrySheet(moduleId: result.moduleId, entryId: result.id, searchQuery: currentSearchText)
        }
        .lampSheet(item: $selectedNote) { result in
            NoteEntrySheet(moduleId: result.moduleId, entryId: result.id, verseId: result.verseId, searchQuery: currentSearchText)
        }
        .lampSheet(item: $selectedCommentary) { result in
            CommentaryEntrySheet(
                moduleId: result.moduleId, entryId: result.id, verseId: result.verseId,
                searchQuery: currentSearchText, translationId: translationId, reader: resultsReader(shown: nil)
            )
        }
        .lampSheet(item: $selectedCommentaryPage) { page in
            // Its passages open in the reader a result opens, mapped into
            // that reader's numbering.
            let reader = resultsReader(shown: nil)
            CommentaryLinkSheet(
                root: page,
                translationID: translationId,
                readerTranslationID: reader.translationID,
                onNavigateToVerse: { verseId in
                    DispatchQueue.main.asyncAfter(deadline: .now() + 0.3) {
                        reader.open(verseId)
                    }
                }
            )
        }
        .lampSheet(item: $selectedPlan) { result in
            PlanSearchResultSheet(planId: result.moduleId)
        }
        .lampSheet(item: $selectedQuiz) { result in
            QuizSearchResultSheet(resultId: result.id) { verseId in
                selectedQuiz = nil
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.3) {
                    navigateToHighlightedVerse(verseId)
                }
            }
        }
        .lampCover(item: $selectedBookSection) { result in
            BookModuleView(moduleId: result.moduleId, initialSectionId: result.id)
        }
        .lampSheet(item: $selectedHighlight) { result in
            HighlightPreviewSheet(
                result: result,
                onNavigate: { verseId in
                    selectedHighlight = nil
                    DispatchQueue.main.asyncAfter(deadline: .now() + 0.3) {
                        // In the highlight's own translation, the one it marks.
                        navigateToVerse(verseId, translationId: result.translationId ?? translationId)
                    }
                }
            )
        }
        .lampSheet(item: $selectedTranslation) { result in
            TranslationSearchPreviewSheet(
                result: result,
                onNavigate: { verseId in
                    selectedTranslation = nil
                    DispatchQueue.main.asyncAfter(deadline: .now() + 0.3) {
                        navigateToVerse(verseId, translationId: result.moduleId)
                    }
                }
            )
        }
    }

    private func moduleResultRow(_ result: ModuleSearchResult, isLast: Bool) -> some View {
        ModuleSearchResultRow(
            result: result,
            searchQuery: currentSearchText,
            fontSize: fontSize,
            onNavigate: {
                handleModuleResultTap(result)
            }
        )
        .id(result.id)
        .listRowSeparator(isLast ? .hidden : .visible, edges: .bottom)
        .swipeActions(edge: .trailing) {
            if result.moduleType == .highlights, result.highlight != nil {
                Button(role: .destructive) {
                    deleteHighlight(result)
                } label: {
                    Label("Remove", systemImage: "trash")
                }
            }
        }
    }

    private func deleteHighlight(_ result: ModuleSearchResult) {
        Task {
            do {
                try await stateManager.removeHighlight(result, through: .shared)
                // The page is read again: a search under way may have read the
                // mark before it went, and others may have been found than shown.
                guard searchScope == .modules, stateManager.moduleResultsVisible || isSearching else { return }
                let isLoading = isSearching
                searchTask?.cancel()
                searchTask = Task { await performSearchAsync(showLoadingState: isLoading) }
            } catch {
                removalFailure = error.localizedDescription
            }
        }
    }

    private func handleModuleResultTap(_ result: ModuleSearchResult) {
        switch result.moduleType {
        case .translation:
            selectedTranslation = result
        case .dictionary:
            if let place = result.articlePlace {
                selectedArticle = place
            } else if var lookup = result.lexiconLookup(query: currentSearchText) {
                lookup.isHeadword = !result.isLexiconHit(in: availableModules)
                lookup.sourceTranslationID = translationId
                readerLexicon.open(lookup, leaving: StudySheetExit(dismissView)) { selectedLexiconEntry = lookup }
            }
        case .devotional:
            selectedDevotional = result
        case .notes:
            selectedNote = result
        case .commentary:
            if let place = result.frontMatterPlace {
                selectedCommentaryPage = .frontMatter(place)
            } else {
                selectedCommentary = result
            }
        case .book:
            if isStandaloneMode {
                navigator?.open(.book(LampExactID(result.moduleId), section: LampExactID(result.id)))
            } else {
                selectedBookSection = result
            }
        case .plan:
            selectedPlan = result
        case .highlights:
            selectedHighlight = result
        case .quiz:
            selectedQuiz = result
        }
    }

    private var loadingState: some View {
        VStack {
            Spacer()
            ProgressView()
                .padding()
            Text("Searching...")
                .foregroundStyle(.secondary)
            Spacer()
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    @ViewBuilder
    private var noResultsState: some View {
        if let note = SearchScripture.omission(stateManager.bibleUnsearched, shortName: SearchScripture.shortName(of:)) {
            ContentUnavailableView("Search Incomplete", systemImage: "exclamationmark.triangle", description: Text(note))
        } else {
            noResultsMessage
        }
    }

    private var noResultsMessage: some View {
        ContentUnavailableView(
            "No Results",
            systemImage: "doc.text.magnifyingglass",
            description: Text(noResultsDescription)
        )
    }

    private var noResultsDescription: String {
        if searchMode == .strongs {
            if translationHasStrongsAnnotations != false {
                return "No verses found with Strong's number \"\(currentSearchText.uppercased())\"."
            } else {
                return "\(translationAbbreviation) does not include Strong's annotations. Switch to a Strong's-annotated translation to search by Strong's numbers."
            }
        } else if let books = bookRange {
            return "No verses in \(SearchBookRange.name(of: books)) found matching \"\(currentSearchText)\"."
        } else {
            return "No verses found matching \"\(currentSearchText)\"."
        }
    }

    private var readyToSearchState: some View {
        ContentUnavailableView(
            "Search Modules",
            systemImage: "magnifyingglass",
            description: Text("Search for \"\(currentSearchText)\"")
        )
    }

    private var resultsList: some View {
        // Another translation's verses where this one had none, shown and
        // opened in it.
        let scripture = stateManager.bibleScripture
        return BibleResultsListView(
            searchResults: searchResults,
            currentSearchText: currentSearchText,
            searchMode: searchMode,
            fontSize: fontSize,
            translationId: scripture?.choice.translationID ?? translationId,
            scripture: scripture,
            totalResultCount: totalResultCount,
            resultLimit: resultLimit,
            stateManager: stateManager,
            reader: resultsReader(shown: scripture?.choice.translationID),
            onLoadMore: loadMoreResults,
            onAnalyze: searchMode == .strongs && !searchResults.isEmpty
                ? { analysisItem = StrongsAnalysisItem(key: LampStrongsKey.normalized(currentSearchText)) }
                : nil
        )
    }

    /// Rows above the results for what the words name besides a search: a
    /// passage to open, and in a Bible with Strong's tags, a key to search
    /// or analyse. The search still runs beneath them, since "John 3" is also
    /// a phrase and "G26" may be meant as text.
    @ViewBuilder
    private var searchOffers: some View {
        let query = currentSearchText.trimmingCharacters(in: .whitespacesAndNewlines)
        // The translation's own book names are read ahead of the English
        // ones, so "Juan 3:16" opens John 3:16 in the RV1909, and the offer
        // names the passage as that translation does.
        let bookNames = names?.id == LampExactID(translationId) ? names?.books ?? [:] : [:]
        let reference = LampSearchQuery(query).reference(bookNames: bookNames)
        let strongsKey = searchScope == .bible && searchMode == .text && translationHasStrongsAnnotations == true
            ? LampStrongsKey.typedKey(query) : nil
        if reference != nil || strongsKey != nil {
            VStack(spacing: 0) {
                if let reference {
                    SearchOfferRow(
                        icon: "book",
                        title: "Go to \(reference.description(bookNames: bookNames))",
                        subtitle: "Open the passage in the reader"
                    ) {
                        navigateToHighlightedVerse(reference.startReference)
                    }
                }
                if let strongsKey {
                    if reference != nil { Divider().padding(.leading, 52) }
                    SearchOfferRow(
                        icon: SearchMode.strongs.icon,
                        title: "Search Strong's \(strongsKey)",
                        subtitle: "The verses in \(translationAbbreviation) that translate it"
                    ) {
                        searchMode = .strongs
                    }
                    Divider().padding(.leading, 52)
                    SearchOfferRow(
                        icon: "chart.pie",
                        title: "Analyse \(strongsKey)",
                        subtitle: "Where it's found and how it's translated"
                    ) {
                        analysisItem = StrongsAnalysisItem(key: strongsKey)
                    }
                }
            }
            Divider()
        }
    }

    // MARK: - Search Logic

    /// Submit search - shows results and saves to history
    private func submitSearch() {
        searchTask?.cancel()
        resultsVisible = true

        searchTask = Task {
            guard !Task.isCancelled else { return }
            await performSearchAsync()
        }
        // Note: Search state is automatically preserved in stateManager
    }

    /// Async search dispatcher
    private func performSearchAsync(showLoadingState: Bool = true) async {
        // Handle module search separately
        if searchScope == .modules {
            await performModuleSearchAsync(showLoadingState: showLoadingState)
            return
        }

        await performBibleSearchAsync(showLoadingState: showLoadingState)
    }

    /// Searches the translation off the main thread, and shows what it found
    /// only if no newer search has replaced it meanwhile.
    @MainActor
    private func performBibleSearchAsync(showLoadingState: Bool = true) async {
        let query = bibleSearchText.trimmingCharacters(in: .whitespacesAndNewlines).uppercased()

        stateManager.bibleSearchFailed = false
        stateManager.bibleUnsearched = []
        guard searchMode == .strongs ? isValidStrongsQuery(query) : query.count >= 2 else {
            searchResults = []
            totalResultCount = 0
            stateManager.bibleScripture = nil
            isSearching = false
            return
        }

        if showLoadingState {
            isSearching = true
            // Clear saved scroll position so re-submitting doesn't restore
            stateManager.bibleScrollToId = nil
        }

        let isStrongs = searchMode == .strongs
        let translationId = translationId
        let bookRange = bookRange
        let shown = resultLimit
        let submitted = currentHistoryEntry
        let read = Task.detached(priority: .userInitiated) {
            try BibleSearch.run(
                query: query, strongs: isStrongs, translationId: translationId, bookRange: bookRange, shown: shown
            )
        }
        let outcome = await withTaskCancellationHandler { await read.result } onCancel: { read.cancel() }
        guard !Task.isCancelled else { return }
        isSearching = false
        guard SearchHistoryStore.stillCurrent(submitted, currentHistoryEntry) else {
            resultsVisible = false
            return
        }
        stateManager.bibleTranslationID = translationId
        switch outcome {
        case .success(let found):
            totalResultCount = found.total
            searchResults = found.results
            stateManager.bibleScripture = found.scripture
            stateManager.bibleUnsearched = found.unsearched
            if showLoadingState, let count = SearchHistoryStore.historyCount(found.total) {
                recordSearch(submitted, resultCount: count)
            }
        case .failure:
            stateManager.bibleSearchFailed = true
            searchResults = []
            stateManager.bibleScripture = nil
            totalResultCount = 0
        }
    }

    /// Searches the modules off the main thread, and shows what it found only
    /// if no newer search has replaced it meanwhile.
    @MainActor
    private func performModuleSearchAsync(showLoadingState: Bool = true) async {
        let query = moduleSearchText.trimmingCharacters(in: .whitespacesAndNewlines)

        // Build filter based on search mode
        var filter = ModuleSearchFilter()
        filter.moduleIds = filterModuleIds
        filter.bookRange = bookRange

        switch moduleSearchMode {
        case .text:
            // Text search - search all module types
            filter.types = Set(ModuleType.searchableTypes)
            // Tags filter for devotionals
            if !filterTags.isEmpty {
                filter.tags = filterTags
            }
            // Color filter for highlights
            if !filterHighlightColors.isEmpty {
                filter.highlightColors = filterHighlightColors
            }
            filter.highlightColorOnly = false

        case .strongsKey:
            // Strong's key search - only dictionaries and translations with Strong's support
            filter.types = [.dictionary, .translation]
            // Normalised as the dictionaries store it ("G0026" is G26); a
            // BDB ID is none of core's, and kept as typed.
            let key = LampStrongsKey.typedKey(query) ?? query.uppercased()
            if !key.isEmpty {
                filter.strongsKey = key
            }

        case .highlightColor:
            // Every highlight of the marks chosen, of all when none are,
            // narrowed by any words typed
            filter.types = [.highlights]
            filter.listsHighlights = true
            if !selectedSearchColors.isEmpty {
                filter.highlightColors = selectedSearchColors
            }
            if !selectedSearchStyles.isEmpty {
                filter.highlightStyles = selectedSearchStyles
            }
            if !selectedSearchThemes.isEmpty {
                filter.highlightThemes = selectedSearchThemes
            }
            // Filter by translation if specified
            if let translationId = colorSearchTranslationId {
                filter.translationIds = [translationId]
            }
        }
        if let moduleTypeFocus {
            filter.types.formIntersection([moduleTypeFocus])
        }
        // Scripture from the reading translation, as the Mac's page of every
        // kind takes it; Scripture's own page, from its More, has them all.
        if moduleTypeFocus != .translation {
            filter.preferredTranslationId = translationId
        }

        // Validation
        let hasQuery = query.count >= 2
        let hasKeyFilter = filter.strongsKey != nil
        let listsHighlights = filter.listsHighlights

        stateManager.moduleSearchFailed = false
        stateManager.moduleUnsearched = []
        guard hasQuery || hasKeyFilter || listsHighlights else {
            isSearching = false
            moduleSearchResults = []
            stateManager.moduleScripture = nil
            totalResultCount = 0
            return
        }

        if showLoadingState {
            isSearching = true
        }

        // Highlights take words of one letter too: they narrow, not search.
        let searchQuery = moduleSearchMode == .strongsKey ? "" : query
        let moduleSearch = moduleSearch
        let limit = resultLimit
        let filterToSearch = filter
        let submitted = currentHistoryEntry
        let read = Task.detached(priority: .userInitiated) {
            let source = filterToSearch.types.contains(.highlights) ? await Self.highlightSource(includeMarks: true) : nil
            do {
                return Result<ModuleSearchPage, Error>.success(try await moduleSearch.searchByKind(
                    query: searchQuery, filter: filterToSearch, limit: limit, highlights: source
                ))
            } catch { return .failure(error) }
        }
        let outcome = await withTaskCancellationHandler { await read.value } onCancel: { read.cancel() }
        guard !Task.isCancelled else { return }
        isSearching = false
        guard SearchHistoryStore.stillCurrent(submitted, currentHistoryEntry),
              filterToSearch.preferredTranslationId.map({ LampExactID.same($0, translationId) }) != false else {
            resultsVisible = false
            return
        }
        do {
            let page = try outcome.get()
            // Use negative count to signal "more available" (e.g., -100 means "100+")
            totalResultCount = page.moreIn.isEmpty ? page.results.count : -page.results.count
            moduleSearchResults = page.results
            moduleMoreIn = page.moreIn
            stateManager.moduleScripture = page.scripture

            stateManager.moduleUnsearched = page.unsearched
            if let count = SearchHistoryStore.historyCount(page.results.count, preferredUnsearched: page.preferredUnsearched) {
                recordSearch(submitted, resultCount: count)
            }
        } catch {
            stateManager.moduleSearchFailed = true
            print("Module search failed: \(error)")
            moduleSearchResults = []
            moduleMoreIn = []
            stateManager.moduleScripture = nil
            totalResultCount = 0
        }
    }

    // MARK: - Strong's Search Helpers

    /// Auto-detect if user is typing a Strong's number and switch mode if appropriate (Bible scope only)
    /// Leaves Strong's mode once the box holds neither a key nor the start of
    /// one. Typing a key never switches into it: "G26" may be meant as text,
    /// so the key is offered above the results instead, as the Mac offers it.
    private func leaveStrongsModeIfNoKey() {
        let query = bibleSearchText.trimmingCharacters(in: .whitespacesAndNewlines).uppercased()
        guard searchMode == .strongs, !query.isEmpty, !isValidStrongsQuery(query) else { return }
        let looksLikePartialStrongs = query.range(of: "^(H|G|TH)\\d*$", options: .regularExpression) != nil
        if !looksLikePartialStrongs {
            searchMode = .text
        }
    }

    /// Opened with a key and no mode, from a key tapped elsewhere: that is a
    /// Strong's search, where the translation has the tags.
    private func detectInitialStrongsSearch() {
        let query = bibleSearchText.trimmingCharacters(in: .whitespacesAndNewlines)
        if isValidStrongsQuery(query) && translationHasStrongsAnnotations == true {
            searchMode = .strongs
        }
    }

    /// Auto-detect key search mode for initial search text (called only on appear)
    private func autoDetectInitialKeySearch() {
        let query = moduleSearchText.trimmingCharacters(in: .whitespacesAndNewlines).uppercased()
        let looksLikeStrongsNumber = isValidStrongsQuery(query)
        let looksLikeBDBId = isValidBDBQuery(query)

        if looksLikeStrongsNumber || looksLikeBDBId {
            moduleSearchMode = .strongsKey
        }
    }

    /// Whether the query is a Strong's key alone, as core reads one: H, G or
    /// TH, digits, and at most one letter, so "H1234a" counts as the Mac has it.
    private func isValidStrongsQuery(_ query: String) -> Bool {
        LampStrongsKey.typedKey(query) != nil
    }

    /// Validates that the query looks like a BDB ID (BDB prefix followed by digits)
    private func isValidBDBQuery(_ query: String) -> Bool {
        let pattern = "^BDB\\d+$"
        return query.range(of: pattern, options: .regularExpression) != nil
    }

    /// Whether each type with more offers it from its header: among several
    /// types, each cut to its share. One type, alone or chosen, pages instead.
    private var offersMoreByType: Bool {
        moduleTypeFocus == nil && groupedModuleResults.count > 1
    }

    /// Whether a type's header offers More: a type cut to its share, and
    /// Scripture from one translation where others matched too, whose own
    /// page has every translation's verses.
    private func offersMore(of type: ModuleType) -> Bool {
        if moduleMoreIn.contains(type) && offersMoreByType { return true }
        return type == .translation && moduleTypeFocus == nil
            && stateManager.moduleScripture?.choice.alsoIn.isEmpty == false
    }

    /// Under Scripture's heading on the page of every kind, where its verses
    /// came from one translation: "None in BSB" where that is not the
    /// reading translation, and "also in KJV" or "also in 3 other
    /// translations".
    private var scriptureNote: String? {
        let missed = stateManager.moduleUnsearched
        if moduleTypeFocus == nil, let scripture = stateManager.moduleScripture {
            return scripture.note(shortName: SearchScripture.shortName(of:), unsearched: missed)
        }
        return SearchScripture.omission(missed, shortName: SearchScripture.shortName(of:))
    }

    /// Shows one type's results alone, a page of them, from its header's
    /// More: the page shared among several kept only each type's best.
    private func showModuleType(_ type: ModuleType) {
        moduleTypeFocus = type
        stateManager.moduleResultLimit = SearchStateManager.moduleTypePage
        submitSearch()
    }

    /// Back to every type, from the first page: for a new search, or again
    /// for this one.
    private func showEveryModuleType(searching: Bool = false) {
        guard moduleTypeFocus != nil || stateManager.moduleResultLimit != SearchStateManager.modulePage else { return }
        moduleTypeFocus = nil
        stateManager.moduleResultLimit = SearchStateManager.modulePage
        if searching {
            submitSearch()
        }
    }

    /// Searches for verses containing the exact Strong's number with proper boundary matching
    private func loadMoreResults() {
        resultLimit += 100
        // Kept, so a new search cancels it as it would any other.
        searchTask?.cancel()
        searchTask = Task {
            // Don't show loading state for load more to preserve scroll position
            await performSearchAsync(showLoadingState: false)
        }
    }

    // MARK: - Navigation

    private func dismissView() {
        if let binding = isPresentedBinding {
            binding.wrappedValue = false
        } else {
            dismiss()
        }
    }

    /// The reader a result opens in: standalone, a reader of its own in the
    /// translation the verses were shown in (`shown`, where they came from
    /// another translation than the one searched); in a sheet, the reader
    /// it was opened over, in its translation, which a verse shown in
    /// another is mapped into.
    private func resultsReader(shown: String?) -> ReaderDestination {
        let translation = Self.readerTranslation(
            standalone: isStandaloneMode, shown: shown, searched: translationId, hostReader: hostReaderTranslationId
        )
        if isStandaloneMode {
            return ReaderDestination(translationID: translation) { verse in
                navigateToVerse(verse, translationId: translation)
            }
        }
        return ReaderDestination(translationID: translation, open: navigateToHighlightedVerse)
    }

    /// The reader a verse opens in from the analysis: the one this search
    /// opens (standalone, in the search's translation) or was opened over.
    private var analysisReader: ReaderDestination {
        ReaderDestination(
            translationID: Self.readerTranslation(
                standalone: isStandaloneMode, shown: nil, searched: translationId, hostReader: hostReaderTranslationId
            ),
            open: navigateToHighlightedVerse
        )
    }

    /// The translation the reader a verse opens in shows. Standalone, the
    /// search opens a reader of its own in the translation the verses were
    /// shown in (`shown`, when they came from another than the one
    /// searched), else the one searched. In a sheet, the reader it was
    /// opened over: the host's word for it, else the one searched, which
    /// is the reader's own where the reader opened the search.
    static func readerTranslation(standalone: Bool, shown: String?, searched: String, hostReader: String?) -> String {
        if standalone { return shown ?? searched }
        return hostReader ?? searched
    }

    /// Navigate to a highlighted verse by verseId
    private func navigateToHighlightedVerse(_ verseId: Int) {
        if isStandaloneMode {
            navigator?.open(.passage(.init(verseID: verseId, translationID: LampExactID(translationId))))
        } else {
            if let scrollBinding = requestScrollToVerseIdBinding,
               let animatedBinding = requestScrollAnimatedBinding {
                animatedBinding.wrappedValue = false
                scrollBinding.wrappedValue = verseId
            }
            dismissView()
        }
    }

    private func navigateToVerse(_ verseId: Int, translationId: String) {
        if isStandaloneMode {
            navigator?.open(.passage(.init(verseID: verseId, translationID: LampExactID(translationId))))
        } else {
            // In sheet mode, just scroll to the verse (can't change translation from here)
            if let scrollBinding = requestScrollToVerseIdBinding,
               let animatedBinding = requestScrollAnimatedBinding {
                animatedBinding.wrappedValue = false
                scrollBinding.wrappedValue = verseId
            }
            dismissView()
        }
    }
}

// MARK: - Verse Preview

/// A verse opened from a list of hits, over the list: the verse with its hits
/// marked, as much context as chosen, and a button to open it in the reader.
/// Search and the Strong's analysis open their verses in it; the context
/// chosen here is search's own setting.
struct VersePreviewSheet: View {
    let title: String
    let verseId: Int
    let translationId: String
    let highlightQuery: String
    let highlightMode: SearchMode
    /// The host's reader, where Open in Reader goes. Nil where there is none.
    let reader: ReaderDestination?
    /// The verse the reader opens from, in the numbering it is in: the verse
    /// shown, unless the host says otherwise, as a Septuagint row opens from
    /// its Hebrew reference rather than the verse it previews.
    var source: ReaderSource? = nil

    @Environment(\.dismiss) private var dismiss
    @AppStorage("searchContextAmount") private var contextAmount: SearchContextAmount = .oneVerse
    /// Where Open in Reader goes, read for the key it was read for.
    @State private var readerStart: (key: StartKey, start: Int?)?

    /// A verse, in the numbering it is in, and the reader it opens in.
    struct StartKey: Equatable, Sendable {
        let source: ReaderSource
        let readerTranslationID: String
    }

    private var startKey: StartKey? {
        reader.map {
            StartKey(
                source: source ?? ReaderSource(reference: verseId, translationID: translationId),
                readerTranslationID: $0.translationID
            )
        }
    }

    /// The verse Open in Reader opens, once found in the reader's
    /// translation: nil, and no button, while it is read and where the
    /// reader has nowhere to show it, so the preview stays open to read.
    nonisolated static func openStart(_ read: (key: StartKey, start: Int?)?, for key: StartKey?) -> Int? {
        guard let key, let read, read.key == key else { return nil }
        return read.start
    }

    /// Reads where the verse opens in the host's reader, off the main
    /// actor, as a child of the view's task, kept only for its key.
    private func loadReaderStart() async {
        guard let key = startKey else { return }
        let start = await ReaderDestination.start(of: key.source, in: key.readerTranslationID)
        guard !Task.isCancelled, key == startKey else { return }
        readerStart = (key, start)
    }

    /// Open in Reader, where there is somewhere to go.
    private var open: (() -> Void)? {
        guard let reader, let start = Self.openStart(readerStart, for: startKey) else { return nil }
        return {
            dismiss()
            reader.open(start)
        }
    }

    var body: some View {
        NavigationStack {
            ScrollView {
                VerseSheetContent(
                    title: title,
                    verseId: verseId,
                    endVerseId: nil,
                    translationId: translationId,
                    onNavigate: open,
                    contextAmount: contextAmount,
                    highlightQuery: highlightQuery,
                    highlightMode: highlightMode
                )
                .padding()
            }
            .navigationTitle(title)
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button {
                        dismiss()
                    } label: {
                        Image(systemName: "xmark")
                    }
                }
                ToolbarItemGroup(placement: .primaryAction) {
                    Menu {
                        Picker("Context", selection: $contextAmount) {
                            ForEach(SearchContextAmount.allCases, id: \.self) { amount in
                                Text(amount.label).tag(amount)
                            }
                        }
                    } label: {
                        Label("Context", systemImage: "rectangle.expand.vertical")
                    }
                    if let open {
                        Button(action: open) {
                            Label("Open in Reader", systemImage: "arrow.up.right")
                        }
                    }
                }
            }
        }
        .task(id: startKey) { await loadReaderStart() }
        .presentationDetents([.fraction(0.4), .medium, .large])
        .presentationDragIndicator(.visible)
        .presentationContentInteraction(.scrolls)
    }
}

/// A verse to preview, by reference.
struct VersePreviewReference: Identifiable {
    let id: Int
}

// MARK: - Search Result Row

struct SearchResultRow: View {
    let result: SearchResult
    let searchQuery: String
    let searchMode: SearchMode
    let fontSize: Int
    let translationId: String
    /// The host's reader, which the result opens in from its preview.
    let reader: ReaderDestination?

    @State private var showingSheet: Bool = false

    private var sheetTitle: String {
        result.referenceText
    }

    /// Scale factor for relative sizing (module results use ~17pt headline, ~15pt subheadline)
    private var scaleFactor: CGFloat {
        CGFloat(fontSize) / 18.0  // Base font size is 18
    }

    var body: some View {
        Button {
            showingSheet = true
        } label: {
            VStack(alignment: .leading, spacing: 6) {
                // Reference as headline
                Text(result.referenceText)
                    .font(.system(size: 17 * scaleFactor, weight: .semibold))
                    .foregroundColor(.primary)

                // Text snippet as subheadline
                // Scripture in the reader's serif, the reference in the UI face.
                listContextText
                    .font(.system(size: 16 * scaleFactor, design: .serif))
                    .foregroundStyle(LampTheme.readerText)
                    .lineSpacing(2)
            }
            .padding(.vertical, 4)
            .frame(maxWidth: .infinity, alignment: .leading)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .lampSheet(isPresented: $showingSheet) {
            VersePreviewSheet(
                title: sheetTitle,
                verseId: result.id,
                translationId: translationId,
                highlightQuery: searchQuery,
                highlightMode: searchMode,
                reader: reader
            )
        }
    }

    /// The verse cut to about 120 characters around its first hit, every hit
    /// marked as the search matched it: each word of a text search where it
    /// matched (`LampSearchQuery.markedSnippet`), or each word tagged with the
    /// key, a comma-joined tag's included (`LampStrongsSearch.markedText`).
    private var listContextText: Text {
        let marked: String
        if searchMode == .strongs {
            let key = LampStrongsKey.typedKey(searchQuery) ?? LampStrongsKey.normalized(searchQuery)
            marked = LampStrongsSearch.markedText(result.text, annotationsJSON: result.rawText, key: key)
        } else {
            marked = LampSearchQuery(searchQuery).markedSnippet(result.text, limit: 120)
        }
        return Self.snippetText(fromMarked: marked, limit: 120)
    }

    /// The search list and its verse sheet both draw core's `<mark>` spans.
    static func markedSegments(_ marked: String) -> [(text: String, isMark: Bool)] {
        var segments: [(text: String, isMark: Bool)] = []
        var rest = Substring(marked)
        while let open = rest.range(of: "<mark>") {
            segments.append((String(rest[..<open.lowerBound]), false))
            rest = rest[open.upperBound...]
            if let close = rest.range(of: "</mark>") {
                segments.append((String(rest[..<close.lowerBound]), true))
                rest = rest[close.upperBound...]
            } else {
                segments.append((String(rest), true))
                rest = ""
            }
        }
        segments.append((String(rest), false))
        return segments
    }

    /// `<mark>`ed text as a `Text`, the marks as find matches, cut to
    /// about `limit` characters starting a little before the first mark.
    static func snippetText(fromMarked marked: String, limit: Int) -> Text {
        let segments = markedSegments(marked)
        let length = segments.reduce(0) { $0 + $1.text.count }
        var windowStart = 0
        var windowEnd = length
        if length > limit {
            var offset = 0
            var firstMark = 0
            for segment in segments {
                if segment.isMark { firstMark = offset; break }
                offset += segment.text.count
            }
            windowStart = min(max(firstMark - limit / 3, 0), length - limit)
            windowEnd = windowStart + limit
        }

        var text = Text(windowStart > 0 ? "…" : "")
        var offset = 0
        for segment in segments {
            let lower = max(windowStart - offset, 0)
            let upper = min(windowEnd - offset, segment.text.count)
            if lower < upper {
                let characters = Array(segment.text)
                let piece = String(characters[lower..<upper])
                text = text + (segment.isMark ? Text.findMatch(piece) : Text(piece))
            }
            offset += segment.text.count
        }
        return windowEnd < length ? text + Text("…") : text
    }

}

// MARK: - Module Search Result Row

struct ModuleSearchResultRow: View {
    let result: ModuleSearchResult
    var searchQuery: String = ""  // For fallback highlighting when no <mark> tags
    var fontSize: Int = 18
    var onNavigate: (() -> Void)? = nil

    /// Scale factor for relative sizing
    private var scaleFactor: CGFloat {
        CGFloat(fontSize) / 18.0  // Base font size is 18
    }

    private var typeColor: Color {
        switch result.moduleType {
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

    /// White reads on every badge but the yellow one.
    private var typeTextColor: Color {
        result.moduleType == .highlights ? .black : .white
    }

    private var verseReference: String? {
        guard let book = result.book, let chapter = result.chapter, let verse = result.verse else {
            return nil
        }
        // Look up book name
        let bookName = BookOsisCache.shared.displayName(for: book)
        // Verse 0 means chapter-level (e.g., chapter intro notes), don't show ":0"
        if verse == 0 {
            return "\(bookName) \(chapter)"
        }
        return "\(bookName) \(chapter):\(verse)"
    }

    /// Parse snippet with <mark> tags into highlighted AttributedString, truncated around first match
    private var highlightedSnippet: AttributedString {
        var snippet = result.snippet
            // Strip reference annotations but keep mark tags
            .replacingOccurrences(of: "⟦", with: "")
            .replacingOccurrences(of: "⟧", with: "")
            .replacingOccurrences(of: "⟨", with: "")
            .replacingOccurrences(of: "⟩", with: "")

        // If no mark tags and we have a search query, add marks around query matches
        if !snippet.contains("<mark>") && !searchQuery.isEmpty {
            snippet = addMarksForQuery(snippet, query: searchQuery)
        }

        // Find first mark position for centering
        let firstMarkRange = snippet.range(of: "<mark>")
        let cleanText = snippet
            .replacingOccurrences(of: "<mark>", with: "")
            .replacingOccurrences(of: "</mark>", with: "")

        // Calculate character offset of first match in clean text
        let matchOffset: Int
        if let markRange = firstMarkRange {
            let textBeforeMark = String(snippet[..<markRange.lowerBound])
            matchOffset = textBeforeMark
                .replacingOccurrences(of: "<mark>", with: "")
                .replacingOccurrences(of: "</mark>", with: "")
                .count
        } else {
            matchOffset = 0
        }

        // Truncate around match (150 chars total, centered on match)
        let maxLength = 150
        let truncatedText: String
        let addLeadingEllipsis: Bool
        let addTrailingEllipsis: Bool

        if cleanText.count <= maxLength {
            truncatedText = cleanText
            addLeadingEllipsis = false
            addTrailingEllipsis = false
        } else {
            let halfWindow = maxLength / 2
            let startOffset = max(0, matchOffset - halfWindow)
            let endOffset = min(cleanText.count, startOffset + maxLength)
            let adjustedStart = max(0, endOffset - maxLength)

            let startIndex = cleanText.index(cleanText.startIndex, offsetBy: adjustedStart)
            let endIndex = cleanText.index(cleanText.startIndex, offsetBy: endOffset)
            truncatedText = String(cleanText[startIndex..<endIndex])
            addLeadingEllipsis = adjustedStart > 0
            addTrailingEllipsis = endOffset < cleanText.count
        }

        // Now build attributed string with highlighting
        // Re-parse the original snippet to find mark positions within our truncated window
        var attributedResult = AttributedString()

        if addLeadingEllipsis {
            var ellipsis = AttributedString("… ")
            ellipsis.foregroundColor = .secondary
            attributedResult.append(ellipsis)
        }

        // Parse marks from original snippet and map to truncated text
        var segments: [(text: String, isHighlighted: Bool)] = []
        var remaining = snippet
        while !remaining.isEmpty {
            if let markStart = remaining.range(of: "<mark>") {
                // Text before mark
                let before = String(remaining[..<markStart.lowerBound])
                if !before.isEmpty {
                    segments.append((before, false))
                }
                remaining = String(remaining[markStart.upperBound...])

                // Find closing mark
                if let markEnd = remaining.range(of: "</mark>") {
                    let marked = String(remaining[..<markEnd.lowerBound])
                    segments.append((marked, true))
                    remaining = String(remaining[markEnd.upperBound...])
                } else {
                    // No closing tag, treat rest as marked
                    segments.append((remaining, true))
                    remaining = ""
                }
            } else {
                // No more marks
                segments.append((remaining, false))
                remaining = ""
            }
        }

        // Build attributed string from segments, tracking position in clean text
        var charCount = 0
        let truncateStart = addLeadingEllipsis ? (cleanText.count > maxLength ? max(0, matchOffset - maxLength / 2) : 0) : 0
        let truncateEnd = truncateStart + truncatedText.count

        for segment in segments {
            let segmentStart = charCount
            let segmentEnd = charCount + segment.text.count

            // Check if this segment overlaps with our truncated window
            if segmentEnd > truncateStart && segmentStart < truncateEnd {
                let overlapStart = max(segmentStart, truncateStart) - segmentStart
                let overlapEnd = min(segmentEnd, truncateEnd) - segmentStart

                let startIdx = segment.text.index(segment.text.startIndex, offsetBy: overlapStart)
                let endIdx = segment.text.index(segment.text.startIndex, offsetBy: overlapEnd)
                let visibleText = String(segment.text[startIdx..<endIdx])

                if !visibleText.isEmpty {
                    var attrText = AttributedString(visibleText)
                    if segment.isHighlighted {
                        // For highlight results, show actual highlight styling
                        if result.moduleType == .highlights,
                           let colorHex = result.highlightColor {
                            let highlightColor = HighlightColor(hex: colorHex)
                            let style = result.highlightStyle ?? .highlight

                            attrText.foregroundColor = .primary

                            // As the reader draws it, not in the search's
                            // yellow: its own colour and style.
                            switch style {
                            case .highlight:
                                attrText.backgroundColor = highlightColor.readerFill
                            case .underlineSolid:
                                attrText.underlineStyle = Text.LineStyle(pattern: .solid, color: highlightColor.color)
                            case .underlineDashed:
                                attrText.underlineStyle = Text.LineStyle(pattern: .dash, color: highlightColor.color)
                            case .underlineDotted:
                                attrText.underlineStyle = Text.LineStyle(pattern: .dot, color: highlightColor.color)
                            }
                        } else {
                            // A searched word, as `Text.findMatch` marks it
                            attrText.backgroundColor = Color.lampFindMatch
                            attrText.foregroundColor = Color.lampOnFindMatch
                            attrText.font = .system(size: 15 * scaleFactor, weight: .bold)
                        }
                    } else {
                        attrText.foregroundColor = LampTheme.readerText
                    }
                    attributedResult.append(attrText)
                }
            }

            charCount += segment.text.count
        }

        if addTrailingEllipsis {
            var ellipsis = AttributedString(" …")
            ellipsis.foregroundColor = .secondary
            attributedResult.append(ellipsis)
        }

        return attributedResult
    }

    /// Add <mark> tags around query matches for fallback highlighting
    private func addMarksForQuery(_ text: String, query: String) -> String {
        // Clean query: remove quotes and wildcards
        let cleanQuery = query
            .replacingOccurrences(of: "\"", with: "")
            .replacingOccurrences(of: "*", with: "")
            .trimmingCharacters(in: .whitespaces)

        guard !cleanQuery.isEmpty else { return text }

        // Split into individual terms and search for each
        let terms = cleanQuery.components(separatedBy: .whitespaces).filter { !$0.isEmpty }
        guard !terms.isEmpty else { return text }

        var result = text

        // Mark each term separately (process longer terms first to avoid nested marks)
        for term in terms.sorted(by: { $0.count > $1.count }) {
            var searchStart = result.startIndex
            while let range = result.range(of: term, options: .caseInsensitive, range: searchStart..<result.endIndex) {
                // Check if already inside a mark tag
                let beforeRange = result[result.startIndex..<range.lowerBound]
                let lastMarkOpen = beforeRange.range(of: "<mark>", options: .backwards)
                let lastMarkClose = beforeRange.range(of: "</mark>", options: .backwards)

                let isInsideMark: Bool
                if let openPos = lastMarkOpen?.lowerBound {
                    if let closePos = lastMarkClose?.lowerBound {
                        isInsideMark = openPos > closePos
                    } else {
                        isInsideMark = true
                    }
                } else {
                    isInsideMark = false
                }

                if !isInsideMark {
                    let matchedText = String(result[range])
                    result.replaceSubrange(range, with: "<mark>\(matchedText)</mark>")
                    let offset = "<mark>".count + matchedText.count + "</mark>".count
                    if let newStart = result.index(range.lowerBound, offsetBy: offset, limitedBy: result.endIndex) {
                        searchStart = newStart
                    } else {
                        break
                    }
                } else {
                    // Already marked, skip past this occurrence
                    if let newStart = result.index(range.upperBound, offsetBy: 0, limitedBy: result.endIndex) {
                        searchStart = newStart
                    } else {
                        break
                    }
                }
            }
        }
        return result
    }

    var body: some View {
        Button {
            onNavigate?()
        } label: {
            VStack(alignment: .leading, spacing: 6) {
                // Module type and name
                HStack(spacing: 6) {
                    Text(result.moduleType.displayName)
                        .font(.system(size: 11 * scaleFactor, weight: .medium))
                        .foregroundColor(typeTextColor)
                        .padding(.horizontal, 6)
                        .padding(.vertical, 2)
                        .background(typeColor)
                        .clipShape(Capsule())

                    Text(result.moduleName)
                        .font(.system(size: 12 * scaleFactor))
                        .foregroundStyle(.secondary)
                }

                // Title
                Text(result.title)
                    .font(.system(size: 17 * scaleFactor, weight: .semibold))
                    .foregroundColor(.primary)

                // Verse reference if applicable; a front-matter section's
                // book, named by core, which needs no bundled database
                if let ref = verseReference ?? result.frontMatterPlace.map({ LampBibleReferenceFormatter.bookName($0.bookNumber) }) {
                    Text(ref)
                        .font(.system(size: 12 * scaleFactor))
                        .foregroundStyle(.secondary)
                }

                // Snippet with highlighted matches
                Text(highlightedSnippet)
                    .font(.system(size: 15 * scaleFactor))
            }
            .padding(.vertical, 4)
            .frame(maxWidth: .infinity, alignment: .leading)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .disabled(onNavigate == nil)
    }
}

// MARK: - Filter UI Components

struct ModuleFilterPicker: View {
    let availableModules: [SearchableModule]
    @Binding var selectedModuleIds: Set<String>?
    var onChanged: () -> Void

    private var isAllSelected: Bool {
        selectedModuleIds == nil
    }

    private func isSelected(_ moduleId: String) -> Bool {
        selectedModuleIds?.contains(moduleId) ?? false
    }

    /// Group modules by series for a given type
    private func modulesBySeries(for type: ModuleType) -> [(series: String, modules: [SearchableModule])] {
        let filtered = availableModules.filter { $0.type == type }
        let grouped = Dictionary(grouping: filtered) { $0.seriesAbbrev ?? $0.seriesFull ?? "Other" }
        return grouped.map { (series: $0.key, modules: $0.value) }
            .sorted { $0.series < $1.series }
    }

    /// Check if a module type should use series grouping
    private func shouldUseSeriesGrouping(for type: ModuleType) -> Bool {
        type == .commentary || type == .dictionary
    }

    /// Check if all modules in a series are selected
    private func isSeriesSelected(_ modules: [SearchableModule]) -> Bool {
        guard let selected = selectedModuleIds else { return false }
        return modules.allSatisfy { selected.contains($0.id) }
    }

    /// Check if some (but not all) modules in a series are selected
    private func isSeriesPartiallySelected(_ modules: [SearchableModule]) -> Bool {
        guard let selected = selectedModuleIds else { return false }
        let selectedCount = modules.filter { selected.contains($0.id) }.count
        return selectedCount > 0 && selectedCount < modules.count
    }

    var body: some View {
        Menu {
            Button {
                selectedModuleIds = nil
                onChanged()
            } label: {
                HStack {
                    Text("All Modules")
                    if isAllSelected {
                        Spacer()
                        Image(systemName: "checkmark")
                    }
                }
            }

            Divider()

            // Group by type
            let grouped = Dictionary(grouping: availableModules) { $0.type }
            ForEach(ModuleType.searchableTypes, id: \.self) { type in
                if let modules = grouped[type], !modules.isEmpty {
                    let seriesGroups = modulesBySeries(for: type)
                    if shouldUseSeriesGrouping(for: type) && !seriesGroups.isEmpty {
                        // Special handling for types with series grouping
                        Menu {
                            // "All [Type]" option
                            Button {
                                toggleAllModulesOfType(modules)
                            } label: {
                                HStack {
                                    Text("All \(type.displayName)")
                                    if modules.allSatisfy({ isSelected($0.id) }) {
                                        Spacer()
                                        Image(systemName: "checkmark")
                                    }
                                }
                            }

                            Divider()

                            // Group by series
                            ForEach(seriesGroups, id: \.series) { seriesGroup in
                                if seriesGroup.modules.count > 1 {
                                    // Series with multiple modules - show as submenu
                                    Menu {
                                        // "All in series" option
                                        Button {
                                            toggleSeries(seriesGroup.modules)
                                        } label: {
                                            HStack {
                                                Text("All \(seriesGroup.series)")
                                                if isSeriesSelected(seriesGroup.modules) {
                                                    Spacer()
                                                    Image(systemName: "checkmark")
                                                }
                                            }
                                        }

                                        Divider()

                                        // Individual modules
                                        ForEach(seriesGroup.modules) { module in
                                            Button {
                                                toggleModule(module.id)
                                            } label: {
                                                HStack {
                                                    Text(module.name)
                                                    if isSelected(module.id) {
                                                        Spacer()
                                                        Image(systemName: "checkmark")
                                                    }
                                                }
                                            }
                                        }
                                    } label: {
                                        HStack {
                                            Text(seriesGroup.series)
                                            if isSeriesSelected(seriesGroup.modules) {
                                                Spacer()
                                                Image(systemName: "checkmark")
                                            } else if isSeriesPartiallySelected(seriesGroup.modules) {
                                                Spacer()
                                                Image(systemName: "minus")
                                            }
                                        }
                                    }
                                } else {
                                    // Single module in series - show directly
                                    ForEach(seriesGroup.modules) { module in
                                        Button {
                                            toggleModule(module.id)
                                        } label: {
                                            HStack {
                                                Text(module.name)
                                                if isSelected(module.id) {
                                                    Spacer()
                                                    Image(systemName: "checkmark")
                                                }
                                            }
                                        }
                                    }
                                }
                            }
                        } label: {
                            Text(type.displayName)
                        }
                    } else {
                        // Standard section for other types
                        Section(type.displayName) {
                            ForEach(modules) { module in
                                Button {
                                    toggleModule(module.id)
                                } label: {
                                    HStack {
                                        Image(systemName: module.isBundled ? "shippingbox" : "person.circle")
                                            .font(.caption2)
                                            .foregroundStyle(.secondary)
                                        Text(module.name)
                                        if isSelected(module.id) {
                                            Spacer()
                                            Image(systemName: "checkmark")
                                        }
                                    }
                                }
                            }
                        }
                    }
                }
            }
        } label: {
            HStack {
                Image(systemName: "doc.on.doc")
                    .font(.caption)
                Text(selectedModuleIds == nil ? "All Modules" : "\(selectedModuleIds!.count) selected")
                    .font(.caption)
                Image(systemName: "chevron.down")
                    .font(.caption2)
            }
            .foregroundColor(.primary)
            .padding(.horizontal, 10)
            .padding(.vertical, 6)
            .background(Color(UIColor.tertiarySystemFill))
            .clipShape(Capsule())
        }
        .buttonStyle(.plain)
    }

    private func toggleModule(_ id: String) {
        if selectedModuleIds == nil {
            // Switching from "All" to specific selection
            selectedModuleIds = [id]
        } else if selectedModuleIds!.contains(id) {
            selectedModuleIds!.remove(id)
            if selectedModuleIds!.isEmpty {
                selectedModuleIds = nil
            }
        } else {
            selectedModuleIds!.insert(id)
        }
        onChanged()
    }

    private func toggleSeries(_ modules: [SearchableModule]) {
        let moduleIds = Set(modules.map { $0.id })

        if selectedModuleIds == nil {
            // Switching from "All" to this series
            selectedModuleIds = moduleIds
        } else if moduleIds.isSubset(of: selectedModuleIds!) {
            // All in series selected - deselect all
            selectedModuleIds!.subtract(moduleIds)
            if selectedModuleIds!.isEmpty {
                selectedModuleIds = nil
            }
        } else {
            // Some or none selected - select all in series
            selectedModuleIds!.formUnion(moduleIds)
        }
        onChanged()
    }

    private func toggleAllModulesOfType(_ modules: [SearchableModule]) {
        let moduleIds = Set(modules.map { $0.id })

        if selectedModuleIds == nil {
            // Switching from "All" to just this type
            selectedModuleIds = moduleIds
        } else if moduleIds.isSubset(of: selectedModuleIds!) {
            // All of type selected - deselect all
            selectedModuleIds!.subtract(moduleIds)
            if selectedModuleIds!.isEmpty {
                selectedModuleIds = nil
            }
        } else {
            // Some or none selected - select all of type
            selectedModuleIds!.formUnion(moduleIds)
        }
        onChanged()
    }
}

// MARK: - Highlighted Content Text View

/// A text view that highlights search terms with yellow background
private struct HighlightedContentText: View {
    let content: String
    let searchQuery: String?
    let font: Font
    var onFirstMatchOffset: ((CGFloat) -> Void)? = nil
    var scrollCoordinateSpace: String? = nil  // If set, reports offset via preference key

    @State private var localMatchOffset: CGFloat? = nil

    /// Extract search terms from query string
    private var searchTerms: [String] {
        guard let query = searchQuery, !query.isEmpty else { return [] }
        let cleanQuery = query
            .replacingOccurrences(of: "\"", with: "")
            .replacingOccurrences(of: "*", with: "")
            .trimmingCharacters(in: .whitespaces)
        return cleanQuery.components(separatedBy: .whitespaces)
            .filter { !$0.isEmpty && $0.count >= 2 }
    }

    var body: some View {
        if searchTerms.isEmpty {
            // No search terms - use standard markdown rendering
            Text(LocalizedStringKey(content))
                .font(font)
        } else {
            // Has search terms - use highlighted rendering
            HighlightedTextUIView(
                content: content,
                searchTerms: searchTerms,
                font: font,
                onFirstMatchOffset: { offset in
                    onFirstMatchOffset?(offset)
                    if scrollCoordinateSpace != nil {
                        localMatchOffset = offset
                    }
                }
            )
            .background(
                GeometryReader { geometry in
                    Color.clear
                        .preference(
                            key: HighlightedContentMatchOffsetPreferenceKey.self,
                            value: scrollCoordinateSpace != nil && localMatchOffset != nil
                                ? geometry.frame(in: .named(scrollCoordinateSpace!)).minY + (localMatchOffset ?? 0)
                                : nil
                        )
                }
            )
        }
    }
}

/// Preference key for highlighted content match offset
private struct HighlightedContentMatchOffsetPreferenceKey: PreferenceKey {
    static var defaultValue: CGFloat? = nil

    static func reduce(value: inout CGFloat?, nextValue: () -> CGFloat?) {
        if value == nil {
            value = nextValue()
        }
    }
}

/// UIViewRepresentable to capture the UIScrollView for precise scrolling
private struct ContentScrollViewFinder: UIViewRepresentable {
    var onScrollViewFound: (UIScrollView?) -> Void

    func makeUIView(context: Context) -> UIView {
        let view = UIView()
        view.backgroundColor = .clear
        view.isUserInteractionEnabled = false
        return view
    }

    func updateUIView(_ uiView: UIView, context: Context) {
        DispatchQueue.main.async {
            var current: UIView? = uiView
            while let view = current {
                if let scrollView = view as? UIScrollView {
                    onScrollViewFound(scrollView)
                    return
                }
                current = view.superview
            }
            onScrollViewFound(nil)
        }
    }
}

/// UIKit wrapper for text with search term highlighting and first match position reporting
private struct HighlightedTextUIView: UIViewRepresentable {
    let content: String
    let searchTerms: [String]
    let font: Font
    var onFirstMatchOffset: ((CGFloat) -> Void)? = nil

    private var effectiveFontSize: CGFloat {
        switch font {
        case .body: return 17
        case .title: return 28
        case .title2: return 22
        case .title3: return 20
        case .headline: return 17
        case .subheadline: return 15
        case .callout: return 16
        case .caption: return 12
        case .caption2: return 11
        case .footnote: return 13
        default: return 17
        }
    }

    /// Find the character index of the first search term match
    private var firstMatchRange: NSRange? {
        guard !searchTerms.isEmpty else { return nil }
        let contentLower = content.lowercased()

        var earliestRange: NSRange? = nil
        for term in searchTerms {
            let termLower = term.lowercased()
            if let range = contentLower.range(of: termLower) {
                let nsRange = NSRange(range, in: content)
                if earliestRange == nil || nsRange.location < earliestRange!.location {
                    earliestRange = nsRange
                }
            }
        }
        return earliestRange
    }

    func makeUIView(context: Context) -> UITextView {
        let textView = UITextView()
        textView.isEditable = false
        // Apple's Writing Tools only with the AI features on.
        AIFeatures.shared.govern(textView)
        textView.isScrollEnabled = false
        textView.backgroundColor = .clear
        textView.textContainerInset = .zero
        textView.textContainer.lineFragmentPadding = 0
        textView.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        textView.setContentHuggingPriority(.defaultHigh, for: .vertical)
        return textView
    }

    func updateUIView(_ textView: UITextView, context: Context) {
        let attrString = buildAttributedString()
        textView.attributedText = attrString
        textView.invalidateIntrinsicContentSize()

        // Report first match offset after layout
        if let matchRange = firstMatchRange, let callback = onFirstMatchOffset {
            DispatchQueue.main.async {
                textView.layoutIfNeeded()
                if let start = textView.position(from: textView.beginningOfDocument, offset: matchRange.location),
                   let end = textView.position(from: start, offset: matchRange.length),
                   let textRange = textView.textRange(from: start, to: end) {
                    let rect = textView.firstRect(for: textRange)
                    if !rect.isNull && !rect.isInfinite {
                        callback(rect.origin.y)
                    }
                }
            }
        }
    }

    @available(iOS 16.0, *)
    func sizeThatFits(_ proposal: ProposedViewSize, uiView: UITextView, context: Context) -> CGSize? {
        let width = proposal.width ?? UIView.layoutFittingExpandedSize.width
        let size = uiView.sizeThatFits(CGSize(width: width, height: CGFloat.greatestFiniteMagnitude))
        return CGSize(width: width, height: size.height)
    }

    private func buildAttributedString() -> NSAttributedString {
        let uiFont = UIFont.systemFont(ofSize: effectiveFontSize)
        let paragraphStyle = NSMutableParagraphStyle()
        paragraphStyle.lineSpacing = effectiveFontSize * 0.3

        let result = NSMutableAttributedString(string: content, attributes: [
            .font: uiFont,
            .foregroundColor: UIColor.label,
            .paragraphStyle: paragraphStyle
        ])

        // Apply search term highlighting
        let fullString = content
        let fullStringLower = fullString.lowercased()

        for term in searchTerms {
            let termLower = term.lowercased()
            var searchStartIndex = fullStringLower.startIndex

            while let range = fullStringLower.range(of: termLower, range: searchStartIndex..<fullStringLower.endIndex) {
                let nsRange = NSRange(range, in: fullString)
                result.markFindMatch(in: nsRange)
                searchStartIndex = range.upperBound
            }
        }

        return result
    }
}

// MARK: - Module Entry Sheets

struct DevotionalEntrySheet: View {
    let moduleId: String
    let entryId: String
    var searchQuery: String? = nil
    @Environment(\.dismiss) private var dismiss
    @State private var preciseMatchOffset: CGFloat? = nil
    @State private var hasScrolledToMatch: Bool = false
    @State private var scrollViewRef: UIScrollView? = nil

    private let scrollCoordinateSpaceName = "devotionalScroll"

    nonisolated static func module(id: String, in database: ModuleDatabase = .shared) -> Module? {
        try? database.registry.getModule(id: id)
    }

    /// Read once, off the main actor, rather than on every render: the
    /// sheet renders again each time the match offset or scroll view lands.
    @State private var entry: DevotionalEntry?
    @State private var module: Module?
    @State private var hasLoaded = false

    private var hasSearchTerms: Bool {
        guard let query = searchQuery, !query.isEmpty else { return false }
        return true
    }

    var body: some View {
        NavigationStack {
            Group {
                if !hasLoaded {
                    ProgressView()
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                } else if let entry = entry {
                    ScrollView {
                        VStack(alignment: .leading, spacing: 16) {
                            if let monthDay = entry.monthDay {
                                Text(monthDay)
                                    .font(.subheadline)
                                    .foregroundStyle(.secondary)
                            }

                            Text(entry.title)
                                .font(.title2)
                                .fontWeight(.bold)

                            if !entry.tagList.isEmpty {
                                HStack {
                                    ForEach(entry.tagList, id: \.self) { tag in
                                        Text(tag)
                                            .font(.caption)
                                            .padding(.horizontal, 8)
                                            .padding(.vertical, 4)
                                            .background(Color(.tertiarySystemFill))
                                            .foregroundStyle(.secondary)
                                            .clipShape(Capsule())
                                    }
                                }
                            }

                            HighlightedContentText(
                                content: entry.content,
                                searchQuery: searchQuery,
                                font: .body,
                                scrollCoordinateSpace: scrollCoordinateSpaceName
                            )
                        }
                        .padding()
                        .background(
                            ContentScrollViewFinder { scrollView in
                                if scrollViewRef == nil {
                                    scrollViewRef = scrollView
                                }
                            }
                        )
                    }
                    .coordinateSpace(name: scrollCoordinateSpaceName)
                    .onPreferenceChange(HighlightedContentMatchOffsetPreferenceKey.self) { offset in
                        if let offset = offset, preciseMatchOffset == nil {
                            preciseMatchOffset = offset
                        }
                    }
                    .onAppear {
                        if !hasScrolledToMatch, hasSearchTerms {
                            hasScrolledToMatch = true
                            DispatchQueue.main.asyncAfter(deadline: .now() + 0.4) {
                                if let offset = preciseMatchOffset, let scrollView = scrollViewRef {
                                    let visibleTop = scrollView.contentOffset.y + 120
                                    let visibleBottom = scrollView.contentOffset.y + scrollView.bounds.height
                                    let isAlreadyVisible = offset >= visibleTop && offset <= visibleBottom - 50

                                    if !isAlreadyVisible {
                                        let maxScrollY = max(0, scrollView.contentSize.height - scrollView.bounds.height)
                                        let targetY = min(max(0, offset - 120), maxScrollY)
                                        scrollView.setContentOffset(CGPoint(x: 0, y: targetY), animated: true)
                                    }
                                }
                            }
                        }
                    }
                    .onChange(of: preciseMatchOffset) { _, newOffset in
                        if hasScrolledToMatch, let offset = newOffset, let scrollView = scrollViewRef {
                            DispatchQueue.main.asyncAfter(deadline: .now() + 0.1) {
                                let visibleTop = scrollView.contentOffset.y + 120
                                let visibleBottom = scrollView.contentOffset.y + scrollView.bounds.height
                                let isAlreadyVisible = offset >= visibleTop && offset <= visibleBottom - 50

                                if !isAlreadyVisible {
                                    let maxScrollY = max(0, scrollView.contentSize.height - scrollView.bounds.height)
                                    let targetY = min(max(0, offset - 120), maxScrollY)
                                    scrollView.setContentOffset(CGPoint(x: 0, y: targetY), animated: true)
                                }
                            }
                        }
                    }
                } else {
                    ContentUnavailableView("Entry Not Found", systemImage: "doc.questionmark")
                }
            }
            .task(id: entryId) {
                let (entryId, moduleId) = (entryId, moduleId)
                let (loadedEntry, loadedModule) = await Task.detached(priority: .userInitiated) {
                    (
                        try? await WritingStore.shared.writing(id: entryId, in: moduleId),
                        Self.module(id: moduleId)
                    )
                }.value
                guard !Task.isCancelled else { return }
                entry = loadedEntry ?? nil
                module = loadedModule ?? nil
                hasLoaded = true
            }
            .navigationTitle(module.map { DevotionalPickerView.displayName(of: $0) } ?? "Writing")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button { dismiss() } label: { Image(systemName: "xmark") }
                }
            }
        }
    }
}

struct NoteEntrySheet: View {
    let moduleId: String
    let entryId: String
    let verseId: Int?
    var searchQuery: String? = nil
    @Environment(\.dismiss) private var dismiss
    @State private var preciseMatchOffset: CGFloat? = nil
    @State private var hasScrolledToMatch: Bool = false
    @State private var scrollViewRef: UIScrollView? = nil

    private let scrollCoordinateSpaceName = "noteScroll"

    private struct Hit: Equatable {
        let module: LampExactID
        let row: LampExactID
        let verse: Int?
    }

    /// Read once, off the main actor, rather than on every render: the
    /// sheet renders again each time the match offset or scroll view lands.
    @State private var entry: NoteEntry?
    @State private var moduleTitle = "Note"
    @State private var hasLoaded = false

    private var verseReference: String? {
        guard let entry = entry else { return nil }
        let bookName = BookOsisCache.shared.displayName(for: entry.book)
        // Verse 0 means chapter-level note, don't show ":0"
        if entry.verse == 0 {
            return "\(bookName) \(entry.chapter)"
        }
        let end = entry.endVerse
        let suffix = end > entry.verse ? "–\(end)" : ""
        return "\(bookName) \(entry.chapter):\(entry.verse)\(suffix)"
    }

    private var hasSearchTerms: Bool {
        guard let query = searchQuery, !query.isEmpty else { return false }
        return true
    }

    static func scrollTarget(for offset: CGFloat, in scrollView: UIScrollView) -> CGFloat? {
        let context: CGFloat = 120
        // A first-line match needs no scroll. Moving to zero from the
        // negative resting offset would put the reference under the bar.
        if offset <= context { return nil }
        let visibleTop = scrollView.contentOffset.y + context
        let visibleBottom = scrollView.contentOffset.y + scrollView.bounds.height
        guard offset < visibleTop || offset > visibleBottom - 50 else { return nil }

        let maxScrollY = max(0, scrollView.contentSize.height - scrollView.bounds.height)
        return min(max(0, offset - context), maxScrollY)
    }

    private func scrollToMatch(_ offset: CGFloat, in scrollView: UIScrollView) {
        guard let targetY = Self.scrollTarget(for: offset, in: scrollView) else { return }
        scrollView.setContentOffset(CGPoint(x: 0, y: targetY), animated: true)
    }

    var body: some View {
        NavigationStack {
            ZStack {
                if !hasLoaded {
                    ProgressView()
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                } else if let entry = entry {
                    ScrollView {
                        VStack(alignment: .leading, spacing: 16) {
                            if let ref = verseReference {
                                Text(ref)
                                    .font(.subheadline)
                                    .foregroundStyle(.secondary)
                            }

                            if let title = entry.titleForEditing, !title.isEmpty {
                                Text(title)
                                    .font(.title2)
                                    .fontWeight(.bold)
                            }

                            HighlightedContentText(
                                content: entry.content,
                                searchQuery: searchQuery,
                                font: .body,
                                scrollCoordinateSpace: scrollCoordinateSpaceName
                            )
                        }
                        .padding()
                        .background(
                            ContentScrollViewFinder { scrollView in
                                if scrollViewRef == nil {
                                    scrollViewRef = scrollView
                                }
                            }
                        )
                    }
                    .coordinateSpace(name: scrollCoordinateSpaceName)
                    .onPreferenceChange(HighlightedContentMatchOffsetPreferenceKey.self) { offset in
                        if let offset = offset, preciseMatchOffset == nil {
                            preciseMatchOffset = offset
                        }
                    }
                    .onAppear {
                        if !hasScrolledToMatch, hasSearchTerms {
                            hasScrolledToMatch = true
                            DispatchQueue.main.asyncAfter(deadline: .now() + 0.4) {
                                if let offset = preciseMatchOffset, let scrollView = scrollViewRef {
                                    scrollToMatch(offset, in: scrollView)
                                }
                            }
                        }
                    }
                    .onChange(of: preciseMatchOffset) { _, newOffset in
                        if hasScrolledToMatch, let offset = newOffset, let scrollView = scrollViewRef {
                            DispatchQueue.main.asyncAfter(deadline: .now() + 0.1) {
                                scrollToMatch(offset, in: scrollView)
                            }
                        }
                    }
                } else {
                    ContentUnavailableView("Entry Not Found", systemImage: "doc.questionmark")
                }
            }
            .task(id: Hit(module: LampExactID(moduleId), row: LampExactID(entryId), verse: verseId)) {
                hasLoaded = false
                entry = nil
                moduleTitle = "Note"
                guard let verseId else {
                    hasLoaded = true
                    return
                }
                let (entryId, moduleId) = (entryId, moduleId)
                let (loadedEntry, loadedTitle) = await Task.detached(priority: .userInitiated) {
                    let store = NotesStore.shared
                    let note = try? await store.note(moduleId: moduleId, verseId: verseId, named: entryId)
                    return (note, store.searchTitle(moduleId: moduleId))
                }.value
                guard !Task.isCancelled else { return }
                entry = loadedEntry
                moduleTitle = loadedTitle
                hasLoaded = true
            }
            .navigationTitle(moduleTitle)
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button { dismiss() } label: { Image(systemName: "xmark") }
                }
            }
        }
    }
}

struct CommentaryEntrySheet: View {
    let moduleId: String
    let entryId: String
    let verseId: Int?
    var searchQuery: String? = nil
    var translationId: String = "BSBs"
    let reader: ReaderDestination
    @State private var articlePlace: DictionaryArticlePlace?
    @Environment(\.dismiss) private var dismiss
    @State private var preciseMatchOffset: CGFloat? = nil
    @State private var hasScrolledToMatch: Bool = false
    @State private var scrollViewRef: UIScrollView? = nil

    // Sheet state for interactive references
    @State private var previewState: PreviewSheetState? = nil
    @State private var strongsKey: String? = nil
    @Environment(\.readerLexicon) private var readerLexicon
    @Environment(\.leaveStudySheet) private var leaveStudySheet

    private func openStrongs(_ key: String) {
        readerLexicon.open(.strongs(key, translationID: translationId), leaving: leaveStudySheet) { strongsKey = key }
    }

    var schedule: (TimeInterval, @escaping () -> Void) -> Void = { delay, open in
        DispatchQueue.main.asyncAfter(deadline: .now() + delay) { open() }
    }

    private func openVerse(_ verse: Int, leaving commentary: StudySheetExit) {
        commentary.dismiss()
        schedule(0.3) { reader.open(verse) }
    }

    func lexicon(for key: String, leaving commentary: StudySheetExit) -> LexiconSheetView {
        PhoneWordLookup.strongs(key, translationID: translationId)
            .view(translationID: reader.translationID) { verse in
                openVerse(verse, leaving: commentary)
            }
    }

    @State private var footnoteItem: CommentaryFootnote? = nil

    private let scrollCoordinateSpaceName = "commentaryScroll"

    /// The user's commentary, or a bundled one: the Treasury and the
    /// cross-references keep their units in the bundled database.
    /// Read once, off the main actor, rather than on every render.
    @State private var unit: CommentaryUnit?
    @State private var module: Module?
    @State private var loadedKey: [LampExactID]?
    @State private var revision = 0
    private var key: [LampExactID] { [LampExactID(moduleId), LampExactID(entryId), LampExactID(String(revision))] }

    private nonisolated static func read(entryId: String, moduleId: String) -> (CommentaryUnit?, Module?) {
        let reads = ModuleDatabase.shared.commentaries
        if let unit = try? reads.getCommentaryUnit(moduleId: moduleId, id: entryId) {
            return (unit, try? reads.getModule(id: moduleId))
        }
        return (try? BundledModuleDatabase.shared.read { db in
            let unit = try CommentaryUnit.filter(Column("id") == entryId && Column("module_id") == moduleId).fetchOne(db)
            return (unit, try Module.filter(Column("id") == moduleId).fetchOne(db))
        }) ?? (nil, nil)
    }

    private var verseReference: String? {
        guard let unit = unit else { return nil }
        let bookName = BookOsisCache.shared.displayName(for: unit.book)
        let verse = unit.sv % 1000
        let chapter = (unit.sv / 1000) % 1000
        return "\(bookName) \(chapter):\(verse)"
    }

    /// Extract search terms from query string
    private var searchTerms: [String] {
        guard let query = searchQuery, !query.isEmpty else { return [] }
        let cleanQuery = query
            .replacingOccurrences(of: "\"", with: "")
            .replacingOccurrences(of: "*", with: "")
            .trimmingCharacters(in: .whitespaces)
        return cleanQuery.components(separatedBy: .whitespaces)
            .filter { !$0.isEmpty && $0.count >= 2 }
    }

    /// Format verse reference for display
    private func formatVerseRef(_ sv: Int, ev: Int?) -> String {
        let bookId = sv / 1000000
        let chapter = (sv % 1000000) / 1000
        let verse = sv % 1000
        let bookName = BookOsisCache.shared.displayName(for: bookId, fallback: "?")
        if let ev = ev {
            let endVerse = ev % 1000
            if endVerse != verse {
                return "\(bookName) \(chapter):\(verse)-\(endVerse)"
            }
        }
        return "\(bookName) \(chapter):\(verse)"
    }

    var body: some View {
        NavigationStack {
            Group {
                if loadedKey != key {
                    ProgressView()
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                } else if let unit = unit {
                    ScrollViewReader { proxy in
                        ScrollView {
                            VStack(alignment: .leading, spacing: 16) {
                                if let ref = verseReference {
                                    Text(ref)
                                        .font(.subheadline)
                                        .foregroundStyle(.secondary)
                                }

                                // Use CommentaryUnitView for proper rendering
                                CommentaryUnitView(
                                    unit: unit,
                                    style: CommentaryRenderer.Style(
                                        bodyFont: .body,
                                        uiBodyFont: .systemFont(ofSize: 17),
                                        searchTerms: searchTerms
                                    ),
                                    onScriptureTap: { sv, ev in
                                        let displayText = formatVerseRef(sv, ev: ev)
                                        let item = PreviewItem.verse(index: 0, verseId: sv, endVerseId: ev, displayText: displayText)
                                        previewState = PreviewSheetState(currentItem: item, allItems: [item])
                                    },
                                    onStrongsTap: openStrongs,
                                    onFootnoteTap: { _, footnote in
                                        footnoteItem = footnote
                                    },
                                    onDictionaryPlace: { articlePlace = DictionaryArticlePlace($0) },
                                    hideVerseReference: true,  // Already shown above
                                    shouldReportMatchOffset: !searchTerms.isEmpty,
                                    scrollCoordinateSpace: scrollCoordinateSpaceName
                                )
                                .id("content")
                            }
                            .padding()
                            .background(
                                CommentaryScrollViewFinder { scrollView in
                                    if scrollViewRef == nil {
                                        scrollViewRef = scrollView
                                    }
                                }
                            )
                        }
                        .coordinateSpace(name: scrollCoordinateSpaceName)
                        .onPreferenceChange(CommentaryMatchOffsetPreferenceKey.self) { offset in
                            if let offset = offset, preciseMatchOffset == nil {
                                preciseMatchOffset = offset
                            }
                        }
                        .onAppear {
                            // Scroll to first match when view appears
                            if !hasScrolledToMatch, !searchTerms.isEmpty {
                                hasScrolledToMatch = true
                                DispatchQueue.main.asyncAfter(deadline: .now() + 0.4) {
                                    if let offset = preciseMatchOffset, let scrollView = scrollViewRef {
                                        // Check if match is already visible
                                        let visibleTop = scrollView.contentOffset.y + 120
                                        let visibleBottom = scrollView.contentOffset.y + scrollView.bounds.height
                                        let isAlreadyVisible = offset >= visibleTop && offset <= visibleBottom - 50

                                        if !isAlreadyVisible {
                                            // Clamp to max scroll offset to avoid scrolling past content
                                            let maxScrollY = max(0, scrollView.contentSize.height - scrollView.bounds.height)
                                            let targetY = min(max(0, offset - 120), maxScrollY)
                                            scrollView.setContentOffset(CGPoint(x: 0, y: targetY), animated: true)
                                        }
                                    } else {
                                        // Fall back to field-level scrolling
                                        withAnimation(.easeInOut(duration: 0.3)) {
                                            proxy.scrollTo("content", anchor: .top)
                                        }
                                    }
                                }
                            }
                        }
                        .onChange(of: preciseMatchOffset) { _, newOffset in
                            if hasScrolledToMatch, let offset = newOffset, let scrollView = scrollViewRef {
                                DispatchQueue.main.asyncAfter(deadline: .now() + 0.1) {
                                    let visibleTop = scrollView.contentOffset.y + 120
                                    let visibleBottom = scrollView.contentOffset.y + scrollView.bounds.height
                                    let isAlreadyVisible = offset >= visibleTop && offset <= visibleBottom - 50

                                    if !isAlreadyVisible {
                                        // Clamp to max scroll offset to avoid scrolling past content
                                        let maxScrollY = max(0, scrollView.contentSize.height - scrollView.bounds.height)
                                        let targetY = min(max(0, offset - 120), maxScrollY)
                                        scrollView.setContentOffset(CGPoint(x: 0, y: targetY), animated: true)
                                    }
                                }
                            }
                        }
                    }
                } else {
                    ContentUnavailableView {
                        Label("Entry Not Found", systemImage: "doc.questionmark")
                    } actions: {
                        Button("Retry") { revision &+= 1 }
                    }
                }
            }
            .onReceive(NotificationCenter.default.publisher(for: .libraryModulesDidChange)) { note in
                if LibraryModulesChange.types(in: note).contains(.commentary) { revision &+= 1 }
            }
            .task(id: key) {
                let request = key
                let (entryId, moduleId) = (entryId, moduleId)
                let (loadedUnit, loadedModule) = await Task.detached(priority: .userInitiated) {
                    Self.read(entryId: entryId, moduleId: moduleId)
                }.value
                guard !Task.isCancelled else { return }
                unit = loadedUnit
                module = loadedModule
                loadedKey = request
            }
            .navigationTitle(loadedKey == key ? module?.name ?? "Commentary" : "Commentary")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button { dismiss() } label: { Image(systemName: "xmark") }
                }
            }
        }
        .dictionaryArticleSheet(
            $articlePlace, translationID: translationId, readerTranslationID: reader.translationID
        ) { verse in
            openVerse(verse, leaving: StudySheetExit {
                articlePlace = nil
                dismiss()
            })
        }
        // Scripture reference sheet
        .lampSheet(item: $previewState) { _ in
            PreviewSheet(
                state: $previewState,
                translationId: translationId
            )
        }
        // Strong's lexicon sheet
        .lampSheet(item: $strongsKey) { key in
            lexicon(for: key, leaving: StudySheetExit {
                strongsKey = nil
                dismiss()
            })
                .presentationDetents([.fraction(0.4), .medium, .large])
                .presentationDragIndicator(.visible)
                .presentationContentInteraction(.scrolls)
        }
        // Footnote sheet
        .lampSheet(item: $footnoteItem) { footnote in
            NavigationStack {
                ScrollView {
                    VStack(alignment: .leading, spacing: 12) {
                        AnnotatedTextView(
                            footnote.content,
                            style: CommentaryRenderer.Style(
                                bodyFont: .body,
                                uiBodyFont: .systemFont(ofSize: 17)
                            ),
                            onScriptureTap: { sv, ev in
                                footnoteItem = nil
                                let displayText = formatVerseRef(sv, ev: ev)
                                let item = PreviewItem.verse(index: 0, verseId: sv, endVerseId: ev, displayText: displayText)
                                previewState = PreviewSheetState(currentItem: item, allItems: [item])
                            },
                            onStrongsTap: { key in
                                footnoteItem = nil
                                openStrongs(key)
                            }
                        )
                    }
                    .padding()
                }
                .navigationTitle("Footnote \(footnote.id)")
                .navigationBarTitleDisplayMode(.inline)
                .toolbar {
                    ToolbarItem(placement: .cancellationAction) {
                        Button { footnoteItem = nil } label: { Image(systemName: "xmark") }
                    }
                }
            }
            .presentationDetents([.fraction(0.4), .medium, .large])
            .presentationDragIndicator(.visible)
            .presentationContentInteraction(.scrolls)
        }
    }
}

/// UIViewRepresentable to capture the hosting view for scroll access in commentary sheets
private struct CommentaryScrollViewFinder: UIViewRepresentable {
    var onScrollViewFound: (UIScrollView?) -> Void

    func makeUIView(context: Context) -> UIView {
        let view = UIView()
        view.backgroundColor = .clear
        view.isUserInteractionEnabled = false
        return view
    }

    func updateUIView(_ uiView: UIView, context: Context) {
        DispatchQueue.main.async {
            var current: UIView? = uiView
            while let view = current {
                if let scrollView = view as? UIScrollView {
                    onScrollViewFound(scrollView)
                    return
                }
                current = view.superview
            }
            onScrollViewFound(nil)
        }
    }
}

/// The Bible scope's search, off the main thread: one translation's verses,
/// or another's where it has none.
enum BibleSearch {
    /// The verses found, as many as `shown`, and how many there are in all:
    /// verses for a text search, occurrences for a key. Where the
    /// translation has no match, the translation with the most matches, ties
    /// going to the one listed first, so a word it lacks ("lovingkindness"
    /// in BSB) still finds its verses.
    static func run(
        query: String,
        strongs isStrongs: Bool,
        translationId: String,
        bookRange: ClosedRange<Int>?,
        shown: Int,
        database: TranslationDatabase = .shared
    ) throws -> (total: Int, results: [SearchResult], scripture: SearchScripture?, unsearched: [String]) {
        try Task.checkCancellation()
        func listed(_ results: some Sequence<TranslationSearchResult>) -> [SearchResult] {
            results.map { SearchResult(searchResult: $0, bookName: BookOsisCache.shared.displayName(for: $0.book)) }
        }
        var unsearched: [String] = []
        // Only after a completed empty read. Don't search the subject a
        // second time as a candidate, including under its previous ID.
        func fallback<Match>(
            limit: Int, verses: (String, Int) throws -> [Match]
        ) throws -> (scripture: SearchScripture, matches: [Match])? {
            // Restored history can name a deleted translation. Keep its
            // name for the heading when absence is certain. Lookup errors propagate.
            let subject = try database.resolvedID(translationId) ?? translationId
            let inventory = try database.translationsForSearch()
            unsearched = inventory.unsearched.filter { !LampExactID.same($0, subject) }
            let others = inventory.modules.filter {
                !LampExactID.same($0.id, subject) && (!isStrongs || $0.features?.strongs == true)
            }
            guard let found = try LampScriptureChoice.choose(
                preferred: subject, order: others.map(\.id), limit: limit, verses: { id, count in
                    try Task.checkCancellation()
                    do {
                        return try verses(id, count)
                    } catch {
                        try Task.checkCancellation()
                        if error is CancellationError || error as? PhoneLibrary.ReadError == .mainThread { throw error }
                        unsearched.append(id)
                        return []
                    }
                }
            ) else { return nil }
            return (SearchScripture(preferred: subject, choice: found.choice), found.matches)
        }
        var scripture: SearchScripture?
        if isStrongs {
            let key = LampStrongsKey.typedKey(query) ?? LampStrongsKey.normalized(query)
            var shownId = translationId
            var total = try database.countStrongsOccurrences(
                translationId: translationId, strongsNum: key, bookRange: bookRange
            )
            if total == 0, let found = try fallback(limit: 10000, verses: { id, limit in
                try database.strongsReferences(translationId: id, key: key, bookRange: bookRange, limit: limit)
            }) {
                shownId = found.scripture.choice.translationID
                scripture = found.scripture
                total = try database.countStrongsOccurrences(
                    translationId: shownId, strongsNum: key, bookRange: bookRange
                )
            }
            let verses = try database.searchVersesByStrongs(
                translationId: shownId, strongsNum: key, bookRange: bookRange, limit: shown
            )
            return (total, listed(verses), scripture, unsearched)
        }
        func search(_ id: String, _ limit: Int) throws -> [TranslationSearchResult] {
            let page = try database.searchAllTranslations(
                query: query, translationIds: [id], bookRange: bookRange, limit: limit
            )
            guard page.unsearched.isEmpty else { throw PhoneLibrary.ReadError.unresolved }
            return page.results
        }
        var results = try search(translationId, 10000)
        if results.isEmpty, let found = try fallback(limit: 10000, verses: search) {
            results = found.matches
            scripture = found.scripture
        }
        return (results.count, listed(results.prefix(shown)), scripture, unsearched)
    }
}

// MARK: - Bible Results List with Scroll Position Tracking

private struct BibleResultsListView: View {
    let searchResults: [SearchResult]
    let currentSearchText: String
    let searchMode: SearchMode
    let fontSize: Int
    let translationId: String
    /// Where the verses came from when the translation searched had none.
    var scripture: SearchScripture? = nil
    let totalResultCount: Int
    let resultLimit: Int
    let stateManager: SearchStateManager
    /// The reader a result opens in, from its preview.
    let reader: ReaderDestination?
    let onLoadMore: () -> Void
    /// For a Strong's search: opens the key's analysis.
    var onAnalyze: (() -> Void)? = nil

    // Track all visible item IDs - local state only, doesn't trigger parent re-renders
    @State private var visibleIds: Set<Int> = []

    /// Compute the first visible item from our set based on searchResults order
    private var firstVisibleId: Int? {
        for result in searchResults {
            if visibleIds.contains(result.id) {
                return result.id
            }
        }
        return nil
    }

    var body: some View {
        ScrollViewReader { proxy in
            List {
                Section {
                    ForEach(searchResults) { result in
                        let isLast = result.id == searchResults.last?.id
                        SearchResultRow(
                            result: result,
                            searchQuery: currentSearchText,
                            searchMode: searchMode,
                            fontSize: fontSize,
                            translationId: translationId,
                            reader: reader
                        )
                        .id(result.id)
                        .listRowSeparator(isLast ? .hidden : .visible, edges: .bottom)
                        .onAppear {
                            visibleIds.insert(result.id)
                        }
                        .onDisappear {
                            visibleIds.remove(result.id)
                        }
                    }
                } header: {
                    HStack {
                        Group {
                            if let scripture, scripture.fellBack,
                               let none = scripture.note(shortName: SearchScripture.shortName(of:), includingAlsoIn: false,
                                                         unsearched: stateManager.bibleUnsearched) {
                                // "None in BSB · 12 results in KJV"
                                let shown = SearchScripture.shortName(of: scripture.choice.translationID)
                                if totalResultCount > resultLimit {
                                    Text("\(none) · showing \(searchResults.count) of \(totalResultCount) in \(shown)")
                                } else {
                                    Text("\(none) · \(searchResults.count) results in \(shown)")
                                }
                            } else if totalResultCount > resultLimit {
                                Text("Showing \(searchResults.count) of \(totalResultCount) results")
                            } else {
                                Text("\(searchResults.count) results")
                            }
                        }
                        .font(.footnote.weight(.semibold))
                        .foregroundStyle(LampTheme.caption)
                        .textCase(nil)
                        Spacer()
                        if let onAnalyze {
                            Button("Analyse", systemImage: "chart.bar.xaxis", action: onAnalyze)
                                .font(.footnote)
                                .textCase(nil)
                        }
                    }
                }

                if totalResultCount > resultLimit {
                    Button {
                        onLoadMore()
                    } label: {
                        Text("Load More Results")
                            .frame(maxWidth: .infinity)
                            .padding(.vertical, 12)
                    }
                    .modifier(ConditionalGlassButtonStyle())
                    .listRowBackground(Color.clear)
                    .listRowSeparator(.hidden)
                    .listRowInsets(EdgeInsets(top: 8, leading: 16, bottom: 8, trailing: 16))
                }
            }
            .listStyle(.plain)
            // The count sits just under the search field, not a gap below it.
            .contentMargins(.top, 0, for: .scrollContent)
            .onAppear {
                // Restore scroll position on initial appear only (not during active search)
                if !stateManager.isSearching,
                   let savedId = stateManager.bibleScrollToId,
                   let savedIndex = searchResults.firstIndex(where: { $0.id == savedId }) {
                    // Clear immediately so re-submitting same search doesn't restore
                    stateManager.bibleScrollToId = nil
                    DispatchQueue.main.asyncAfter(deadline: .now() + 0.1) {
                        // Scroll to item after the saved one to compensate for tracking offset
                        if savedIndex + 1 < searchResults.count {
                            proxy.scrollTo(searchResults[savedIndex + 1].id, anchor: .top)
                        } else {
                            proxy.scrollTo(savedId, anchor: .top)
                        }
                    }
                }
            }
            .onDisappear {
                // Save scroll position when leaving (not during active search)
                if !stateManager.isSearching, let visibleId = firstVisibleId {
                    stateManager.bibleScrollToId = visibleId
                }
            }
        }
    }
}

// MARK: - Highlight Preview Sheet

struct HighlightPreviewSheet: View {
    let result: ModuleSearchResult
    var onNavigate: ((Int) -> Void)?

    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: 16) {
                    // Verse text with highlight
                    if let verseId = result.verseId {
                        HighlightedVerseContent(
                            verseId: verseId,
                            highlightSetId: result.moduleId,
                            snippet: result.snippet
                        )
                        .padding()
                    }

                    // Module info
                    Text(result.moduleName)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .frame(maxWidth: .infinity, alignment: .trailing)
                        .padding(.horizontal)
                }
            }
            .navigationTitle(result.title)
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button {
                        dismiss()
                    } label: {
                        Image(systemName: "xmark")
                    }
                }
                ToolbarItem(placement: .primaryAction) {
                    if let verseId = result.verseId {
                        Button {
                            onNavigate?(verseId)
                        } label: {
                            Image(systemName: "arrow.up.right")
                        }
                    }
                }
            }
        }
        .presentationDetents([.medium, .large])
        .presentationDragIndicator(.visible)
    }
}

/// Shows verse text with highlight styling applied
private struct HighlightedVerseContent: View {
    let verseId: Int
    let highlightSetId: String
    let snippet: String

    @State private var verseText: String = ""
    @State private var highlights: [HighlightEntry] = []

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            if !verseText.isEmpty {
                highlightedText
                    .font(.body)
                    .lineSpacing(6)
            } else {
                // Fallback to snippet, without its marks
                Text(snippet.replacingOccurrences(of: "<mark>", with: "").replacingOccurrences(of: "</mark>", with: ""))
                    .font(.body)
                    .lineSpacing(6)
            }
        }
        .task {
            await loadVerseAndHighlights()
        }
    }

    private var highlightedText: Text {
        guard !highlights.isEmpty else {
            return Text(verseText)
        }

        // Build AttributedString with highlight styling
        var attrString = AttributedString(verseText)

        // Sort highlights by start position
        let sortedHighlights = highlights.sorted { $0.sc < $1.sc }

        for highlight in sortedHighlights {
            let startIndex = max(highlight.sc, 0)
            let endIndex = min(highlight.ec, verseText.count)

            guard startIndex < verseText.count && endIndex > startIndex else { continue }

            // Get range in AttributedString
            let strStart = verseText.index(verseText.startIndex, offsetBy: startIndex)
            let strEnd = verseText.index(verseText.startIndex, offsetBy: endIndex)

            guard let attrStart = AttributedString.Index(strStart, within: attrString),
                  let attrEnd = AttributedString.Index(strEnd, within: attrString) else { continue }

            let range = attrStart..<attrEnd
            let color = highlight.highlightColor.color

            // As the reader draws it
            switch highlight.highlightStyle {
            case .highlight:
                attrString[range].backgroundColor = highlight.highlightColor.readerFill
            case .underlineSolid:
                attrString[range].underlineStyle = Text.LineStyle(pattern: .solid, color: color)
            case .underlineDashed:
                attrString[range].underlineStyle = Text.LineStyle(pattern: .dash, color: color)
            case .underlineDotted:
                attrString[range].underlineStyle = Text.LineStyle(pattern: .dot, color: color)
            }
        }

        return Text(attrString)
    }

    @MainActor
    private func loadVerseAndHighlights() async {
        let (highlightSetId, verseId) = (highlightSetId, verseId)
        let loaded = await Task.detached(priority: .userInitiated) { () -> (String?, [HighlightEntry])? in
            // Get the highlight set to find the translation
            let store = HighlightStore(database: .shared)
            guard let set = try? await store.set(id: highlightSetId) else { return nil }
            let text = (try? TranslationDatabase.shared.getVerse(translationId: set.translationId, ref: verseId))?.text
            let highlights = (try? await store.marks(setId: highlightSetId, refs: [verseId])[verseId]) ?? []
            return (text, highlights)
        }.value
        guard !Task.isCancelled, let loaded else { return }
        if let text = loaded.0 { verseText = text }
        highlights = loaded.1
    }
}

// MARK: - Translation Search Preview Sheet

struct TranslationSearchPreviewSheet: View {
    let result: ModuleSearchResult
    var onNavigate: ((Int) -> Void)?

    @Environment(\.dismiss) private var dismiss

    /// Parse snippet with <mark> tags into highlighted AttributedString
    private var highlightedSnippet: AttributedString {
        let snippet = result.snippet

        // Parse marks and build attributed string
        var attributedResult = AttributedString()
        var remaining = snippet

        while !remaining.isEmpty {
            if let markStart = remaining.range(of: "<mark>") {
                // Text before mark
                let before = String(remaining[..<markStart.lowerBound])
                if !before.isEmpty {
                    var attrText = AttributedString(before)
                    attrText.foregroundColor = .primary
                    attributedResult.append(attrText)
                }
                remaining = String(remaining[markStart.upperBound...])

                // Find closing mark
                if let markEnd = remaining.range(of: "</mark>") {
                    let marked = String(remaining[..<markEnd.lowerBound])
                    var attrText = AttributedString(marked)
                    attrText.backgroundColor = Color.lampFindMatch
                    attrText.foregroundColor = Color.lampOnFindMatch
                    attrText.font = .body.bold()
                    attributedResult.append(attrText)
                    remaining = String(remaining[markEnd.upperBound...])
                } else {
                    // No closing tag, treat rest as marked
                    var attrText = AttributedString(remaining)
                    attrText.backgroundColor = Color.lampFindMatch
                    attrText.foregroundColor = Color.lampOnFindMatch
                    attrText.font = .body.bold()
                    attributedResult.append(attrText)
                    remaining = ""
                }
            } else {
                // No more marks
                var attrText = AttributedString(remaining)
                attrText.foregroundColor = .primary
                attributedResult.append(attrText)
                remaining = ""
            }
        }

        return attributedResult
    }

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: 16) {
                    // Verse text with highlighted words
                    Text(highlightedSnippet)
                        .font(.body)
                        .lineSpacing(6)
                        .padding()

                    // Strong's key if present
                    if let strongsKey = result.strongsKey {
                        HStack {
                            Text("Strong's:")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                            Text(strongsKey)
                                .font(.caption.monospaced())
                                .foregroundStyle(Color.lampOriginalLanguage)
                        }
                        .frame(maxWidth: .infinity, alignment: .trailing)
                        .padding(.horizontal)
                    }

                    // Translation info
                    Text(result.moduleName)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .frame(maxWidth: .infinity, alignment: .trailing)
                        .padding(.horizontal)
                }
            }
            .navigationTitle(result.title)
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button {
                        dismiss()
                    } label: {
                        Image(systemName: "xmark")
                    }
                }
                ToolbarItem(placement: .primaryAction) {
                    if let verseId = result.verseId {
                        Button {
                            onNavigate?(verseId)
                        } label: {
                            Image(systemName: "arrow.up.right")
                        }
                    }
                }
            }
        }
        .presentationDetents([.medium, .large])
        .presentationDragIndicator(.visible)
    }
}

/// A reading plan found by search: what it is, and whether it is followed.
/// Following it is the same change the plan picker makes, so it syncs.
struct PlanSearchResultSheet: View {
    let planId: String
    @Environment(\.dismiss) private var dismiss
    @State private var loaded: (id: LampExactID, plan: Plan?)?
    @State private var isFollowed = false

    @concurrent nonisolated static func loadPlan(id: String, database: ModuleDatabase? = nil) async -> Plan? {
        ReadingPlanLibrary.plan(id: id, database: database ?? .shared)
    }

    var body: some View {
        NavigationStack {
            List {
                if loaded?.id != LampExactID(planId) {
                    ProgressView()
                } else if let plan = loaded?.plan {
                    Section {
                        VStack(alignment: .leading, spacing: 6) {
                            Text(plan.name).font(.title3.weight(.semibold))
                            if let author = plan.author, !author.isEmpty {
                                Text(author).foregroundStyle(.secondary)
                            }
                            if let duration = plan.duration {
                                Text("\(duration) days").font(.subheadline).foregroundStyle(.secondary)
                            }
                        }
                        .padding(.vertical, 4)
                        Toggle("Follow This Plan", isOn: $isFollowed)
                            .onChange(of: isFollowed) { _, follow in
                                try? UserDatabase.shared.updateSettings { settings in
                                    if follow { settings.addPlan(planId) } else { settings.removePlan(planId) }
                                }
                            }
                    }
                    if let description = plan.fullDescription ?? plan.planDescription, !description.isEmpty {
                        Section("About") { Text(description) }
                    }
                } else {
                    ContentUnavailableView("Plan Not Found", systemImage: "checklist")
                }
            }
            .navigationTitle("Reading Plan")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Close", systemImage: "xmark") { dismiss() }.labelStyle(.iconOnly)
                }
            }
        }
        .task(id: LampExactID(planId)) {
            let plan = await Self.loadPlan(id: planId)
            let id = planId
            let followed = await Task.detached { UserDatabase.shared.getSettings().isPlanSelected(id) }.value
            guard !Task.isCancelled else { return }
            isFollowed = followed
            loaded = (LampExactID(id), plan)
        }
        .presentationDetents([.medium, .large])
    }
}

/// A quiz question found by search: the question, its answer and the passage
/// it asks about. A result's ID says which database it came from.
struct QuizSearchResultSheet: View {
    let resultId: String
    let openInReader: (Int) -> Void
    @Environment(\.dismiss) private var dismiss

    @State private var loaded: (id: LampExactID, question: QuizQuestion?)?

    @concurrent nonisolated static func loadQuestion(
        resultId: String, database: ModuleDatabase? = nil
    ) async -> QuizQuestion? {
        let parts = resultId.split(separator: ":", omittingEmptySubsequences: false)
        guard parts.count >= 4, parts[0] == "quiz", let row = parts.last, let id = Int64(row) else { return nil }
        let reads: QuizReads
        switch parts[1] {
        case "bundled": reads = .bundled
        case "installed": reads = (database ?? .shared).quizzes
        default: return nil
        }
        let module = parts.dropFirst(2).dropLast().joined(separator: ":")
        return try? reads.getQuizQuestion(moduleId: module, rowID: id)
    }

    var body: some View {
        NavigationStack {
            List {
                if let loaded, loaded.id == LampExactID(resultId) {
                    if let question = loaded.question {
                        Section("Question") {
                            Text(QuizTextParser.parse(question.questionJson).text)
                        }
                        Section("Answer") {
                            Text(QuizTextParser.parse(question.answerJson).text)
                        }
                        Section {
                            Button {
                                openInReader(question.sv)
                            } label: {
                                Label(
                                    LampBibleReferenceFormatter.describeRange(from: question.sv, to: question.ev),
                                    systemImage: "book"
                                )
                            }
                        } footer: {
                            Text("Day \(question.day) · \(question.ageGroup.capitalized)")
                                .lampFootnote()
                        }
                    } else {
                        ContentUnavailableView("Question Not Found", systemImage: "questionmark.bubble")
                    }
                } else {
                    ProgressView()
                }
            }
            .navigationTitle("Quiz Question")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Close", systemImage: "xmark") { dismiss() }.labelStyle(.iconOnly)
                }
            }
        }
        .task(id: LampExactID(resultId)) {
            let question = await Self.loadQuestion(resultId: resultId)
            guard !Task.isCancelled else { return }
            loaded = (LampExactID(resultId), question)
        }
        .presentationDetents([.medium, .large])
    }
}

/// A row offering what the search box names besides a search.
private struct SearchOfferRow: View {
    let icon: String
    let title: String
    let subtitle: String
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            HStack(spacing: 12) {
                Image(systemName: icon)
                    .font(.body)
                    .foregroundStyle(Color.accentColor)
                    .frame(width: 28)
                VStack(alignment: .leading, spacing: 2) {
                    Text(title).font(.headline)
                    Text(subtitle)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                Spacer()
                Image(systemName: "chevron.right")
                    .font(.footnote.weight(.semibold))
                    .foregroundStyle(.tertiary)
            }
            .padding(.horizontal)
            .padding(.vertical, 10)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }
}

/// The search field's mode menu: the mode's glyph and a chevron, in the
/// field's own grey, so it reads as a menu rather than a stray accent.
private struct SearchModeMenuLabel: View {
    let systemImage: String

    var body: some View {
        HStack(spacing: 2) {
            Image(systemName: systemImage)
                .font(.body.weight(.medium))
            Image(systemName: "chevron.down")
                .font(.caption2.weight(.bold))
        }
        .foregroundStyle(.secondary)
        .padding(.vertical, 4)
        .contentShape(Rectangle())
    }
}


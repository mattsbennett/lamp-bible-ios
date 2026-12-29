import XCTest
@testable import Lamp_Bible

/// Verifies the separate iOS notes and translation adapters using their real
/// databases and the public search path. Grammar edge cases belong in core.
final class SearchQueryGrammarTests: XCTestCase {
    private let notesID = "search-notes"
    private let translationID = "search-translation"
    private var store: ModuleDatabase!

    override func setUp() async throws {
        store = try await UserModulesFixture.claimed(in: self, except: [.notes])
        try store.saveModule(Module(id: notesID, type: .notes,
            name: "Search fixture", filePath: "fixture.lamp", isEditable: true))
        var verses: [Int: String] = [:]
        for (index, text) in [
            "faith without works is dead", "faith works through love", "self-control and patience",
        ].enumerated() {
            let reference = 43_001_001 + index
            try store.saveImportedNoteEntry(NoteEntry(id: "\(notesID):\(reference)", moduleId: notesID,
                verseId: reference, title: "Fixture", content: text))
            verses[reference] = text
        }
        try await UserModulesFixture.move([.notes], in: store)
        try await UserModulesFixture.installTranslation(translationID, name: "Search fixture", verses: verses, in: store)
    }

    override func tearDown() {
        store = nil
        super.tearDown()
    }

    @concurrent private func search(_ query: String) async throws -> [ModuleSearchResult] {
        var filter = ModuleSearchFilter()
        filter.types = [.notes, .translation]
        filter.moduleIds = [notesID, translationID]
        filter.translationIds = [translationID]
        filter.includeBundledDictionaries = false
        let translations = TranslationDatabase(userDb: store, index: StrongsIndex(dbQueue: nil))
        return try await ModuleSearch(database: store, translationDb: translations)
            .searchByKind(query: query, filter: filter).results
    }

    func testNotesAndVersesAgreeOnWordsAndQuotedPhrases() async throws {
        let words = try await search("faith works"), phrase = try await search("\"faith works\"")
        for type in [ModuleType.notes, .translation] {
            XCTAssertEqual(Set(words.filter { $0.moduleType == type }.compactMap(\.verseId)),
                [43_001_001, 43_001_002])
            XCTAssertEqual(phrase.filter { $0.moduleType == type }.compactMap(\.verseId),
                [43_001_002])
        }
    }

    func testHyphenatedSearchReachesBothContentAdapters() async throws {
        let results = try await search("self-control")
        XCTAssertEqual(Set(results.map(\.moduleType)), [.notes, .translation])
        XCTAssertEqual(results.compactMap(\.verseId), [43_001_003, 43_001_003])
    }

    func testTypedOperatorCharactersDoNotSilentlyLoseResults() async throws {
        for typed in ["faith*", "faith^", "faith:", "(faith)"] {
            let found = try await search(typed)
            XCTAssertEqual(found.count, 4, typed)
        }
        let none = try await search("***")
        XCTAssertTrue(none.isEmpty)
    }
}

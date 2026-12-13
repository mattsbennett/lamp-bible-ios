import XCTest
import LampCore
@testable import Lamp_Bible

/// A word's gloss and lettered numbers (`gloss`, `subKey`) are read from its
/// annotation, and the lettered number opens each lexicon page at the sense,
/// at any level of its outline, or the entry it names.
final class WordSubMeaningTests: XCTestCase {
    func testAWordsGlossAndLetteredNumbersAreRead() throws {
        let json = #"{"strongs": "H9002,H1719", "morphology": "HC/Np", "gloss": "and Dedan", "subKey": ",H1719A"}"#
        let data = try JSONDecoder().decode(VerseAnnotationData.self, from: Data(json.utf8))
        XCTAssertEqual(data.gloss, "and Dedan")
        XCTAssertEqual(data.subKey, ",H1719A")
        let plain = try JSONDecoder().decode(VerseAnnotationData.self, from: Data(#"{"strongs": "H430"}"#.utf8))
        XCTAssertNil(plain.gloss)
        XCTAssertNil(plain.subKey)
        // A malformed new field is passed over, not the tag and its verse.
        let odd = try JSONDecoder().decode(
            VerseAnnotationData.self, from: Data(#"{"strongs": "H430", "gloss": 3, "subKey": []}"#.utf8)
        )
        XCTAssertEqual(odd.strongs, "H430")
        XCTAssertNil(odd.gloss)
        XCTAssertNil(odd.subKey)
    }

    /// In pointed Hebrew, Gen 1:1's second word keeps its own English and
    /// lettered number, including after conversion from Character offsets.
    @MainActor
    func testARunCarriesItsWordsGlossAndLetteredNumbers() {
        let first = "בְּרֵאשִׁית", second = "בָּרָא"
        let text = first + " " + second
        for legacy in [false, true] {
            let end = legacy ? first.count : first.unicodeScalars.count
            let annotations = [
                VerseAnnotation(type: .strongs, start: 0, end: end, text: legacy ? first : nil,
                                data: VerseAnnotationData(strongs: "H9003,H7225", gloss: "in beginning", subKey: ",H7225G")),
                VerseAnnotation(type: .strongs, start: end + 1, end: legacy ? text.count : text.unicodeScalars.count,
                                text: legacy ? second : nil,
                                data: VerseAnnotationData(strongs: "H1254", gloss: "he created", subKey: "H1254A")),
            ]
            let words = ReaderTaggedWordTests.drawn(text, annotations: annotations).compactMap(\.word)
            XCTAssertEqual(words.map(\.text), [first, second])
            XCTAssertEqual(words.map(\.strongs), [["H9003", "H7225"], ["H1254"]])
            XCTAssertEqual(words.map(\.gloss), ["in beginning", "he created"])
            XCTAssertEqual(words.map(\.subKeys), [["H7225G"], ["H1254A"]])
        }
        // A word the text doesn't letter carries none.
        let plain = ReaderTaggedWordTests.drawn("God", annotations: [
            VerseAnnotation(type: .strongs, start: 0, end: 3, data: VerseAnnotationData(strongs: "H430")),
        ]).compactMap(\.word)
        XCTAssertEqual(plain.map(\.subKeys), [[]])
        XCTAssertEqual(plain.map(\.gloss), [nil])
    }

    /// A tapped word opens its keys apart; one whose only key is H853 opens
    /// nothing, rather than an empty sheet.
    @MainActor
    func testARunsWordOpensItsKeysAndAnH853WordOpensNothing() {
        let runs = ReaderTaggedWordTests.drawn("x y", annotations: [
            VerseAnnotation(type: .strongs, start: 0, end: 1,
                            data: VerseAnnotationData(strongs: "H9002,H1719", gloss: "and Dedan", subKey: ",H1719A")),
            VerseAnnotation(type: .strongs, start: 2, end: 3, data: VerseAnnotationData(strongs: "H853")),
        ])
        let word = runs.first?.word
        XCTAssertEqual(word?.strongs, ["H9002", "H1719"])
        XCTAssertEqual(word?.subKeys, ["H1719A"])
        XCTAssertEqual(word?.gloss, "and Dedan")
        XCTAssertEqual(runs.map(\.text), ["x", " y"])
        XCTAssertNil(runs.last?.word)
    }

    @MainActor
    func testAWordsKeysAreNormalizedAndLookedUpOnceEach() {
        func keys(_ raw: String?) -> [String] {
            let tag = VerseAnnotation(type: .strongs, start: 0, end: 1, data: VerseAnnotationData(strongs: raw))
            return ReaderTaggedWordTests.drawn("x", annotations: [tag]).first?.word?.strongs ?? []
        }
        XCTAssertEqual(keys("H9002,H1719"), ["H9002", "H1719"])
        XCTAssertEqual(keys("H853, H1254"), ["H1254"])
        XCTAssertEqual(keys("G0026"), ["G26"])
        XCTAssertEqual(keys("H0853,H01254,h1254; G3056|G3588a, G03056 ,"), ["H1254", "G3056", "G3588A"])
        XCTAssertEqual(keys(nil), [])
    }

    func testASenseListsItsLetteredNumbers() throws {
        let senses = try JSONDecoder().decode([DictionarySense].self, from: Data("""
        [{"id": 1, "gloss": "Jesus", "subMeanings": ["G2424G", "G2424I"]},
         {"id": 2, "gloss": "Joshua", "subMeanings": "G2424K"},
         {"id": 3, "gloss": "plain"}]
        """.utf8))
        XCTAssertEqual(senses.map(\.subMeanings), [["G2424G", "G2424I"], nil, nil])
        // Trimmed as core reads them.
        let padded = try JSONDecoder().decode(DictionarySense.self, from: Data(#"{"subMeanings": [" G2424K ", " "]}"#.utf8))
        XCTAssertEqual(padded.subMeanings, ["G2424K"])
        // A malformed item is dropped, not the list.
        let mixed = try JSONDecoder().decode(DictionarySense.self, from: Data(#"{"subMeanings": ["G2424K", null, 3]}"#.utf8))
        XCTAssertEqual(mixed.subMeanings, ["G2424K"])
    }

    private func entry(
        _ id: String, strongs: String, lexicon: String, mappedKey: String? = nil, subMeanings: [[String]?] = [nil]
    ) -> ParsedLexiconEntryData {
        ParsedLexiconEntryData(
            entry: LexiconEntry(id: id, strongsId: strongs, lemma: "x", lexiconKey: lexicon, lexiconName: lexicon,
                                bdbId: mappedKey),
            senses: subMeanings.map { DictionarySense(gloss: "g", subMeanings: $0) },
            offset: 0
        )
    }

    func testASenseNamingTheNumberIsPickedBeforeAMappedEntry() {
        let page = [
            entry("G2424-tbesg", strongs: "G2424", lexicon: "tbesg", subMeanings: [["G2424G", "G2424I"], ["G2424K"]]),
        ]
        let none: (String) -> [String] = { _ in [] }
        XCTAssertEqual(
            LexiconSubMeaningPick.target(subKeys: ["G2424K"], entries: page, letteredTargets: none),
            .init(entryID: "G2424-tbesg", outlineRow: 1)
        )
        XCTAssertEqual(
            LexiconSubMeaningPick.target(subKeys: ["G2424K"], entries: page, letteredTargets: none)?.senseAnchor,
            "G2424-tbesg-sense-1"
        )
        // The letter's case is the number's own; and a word with none opens at the top.
        XCTAssertNil(LexiconSubMeaningPick.target(subKeys: ["G2424k"], entries: page, letteredTargets: none))
        XCTAssertNil(LexiconSubMeaningPick.target(subKeys: [], entries: page, letteredTargets: none))

        // A sense in a later entry wins over an earlier mapped one.
        let mixed = [entry("BDB-9-x", strongs: "G2424", lexicon: "x", mappedKey: "BDB-9")] + page
        XCTAssertEqual(
            LexiconSubMeaningPick.target(subKeys: ["G2424K"], entries: mixed, letteredTargets: { _ in ["BDB-9"] }),
            .init(entryID: "G2424-tbesg", outlineRow: 1)
        )
    }

    func testTheEntryTheLetteredMappingNamesIsPicked() {
        let page = [
            entry("BDB-1431-bdb", strongs: "H1254", lexicon: "bdb", mappedKey: "BDB-1431"),
            entry("BDB-1434-bdb", strongs: "H1254", lexicon: "bdb", mappedKey: "BDB-1434"),
            entry("H1254-strongs", strongs: "H1254", lexicon: "strongs"),
        ]
        var asked: [String] = []
        let target = LexiconSubMeaningPick.target(subKeys: ["H1719A", "H1254B"], entries: page) {
            asked.append($0)
            return $0 == "H1254B" ? ["bdb-1434"] : []
        }
        XCTAssertEqual(target, .init(entryID: "BDB-1434-bdb", outlineRow: nil))
        // Only the plain key's own lettered number is asked about.
        XCTAssertEqual(Set(asked), ["H1254B"])
        // A target is compared trimmed, as core compares it.
        XCTAssertEqual(
            LexiconSubMeaningPick.target(subKeys: ["H1254B"], entries: page) { _ in [" BDB-1434 "] },
            .init(entryID: "BDB-1434-bdb", outlineRow: nil)
        )
        // A row naming none of the page's entries picks nothing.
        XCTAssertNil(LexiconSubMeaningPick.target(subKeys: ["H1254A"], entries: page) { _ in ["BDB-99"] })
        // H123A is not H12's.
        XCTAssertNil(LexiconSubMeaningPick.target(
            subKeys: ["H12543A"], entries: page, letteredTargets: { _ in ["BDB-1431"] }
        ))
    }

    /// A sense under another is picked by its row in the outline the page
    /// draws, as core's `Pick.outlineRow` counts.
    func testANestedSenseIsPickedByItsOutlineRow() {
        let rows = parseUserSensesStatic("""
        [{"definition": "Jesus", "subMeanings": ["G2424G"],
          "senses": [{"definition": "the Christ"}, {"definition": "Joshua", "subMeanings": ["G2424K"]}]},
         {"definition": "Justus", "subMeanings": ["G2424L"]}]
        """)
        XCTAssertEqual(rows.map(\.depth), [0, 1, 1, 0])
        let page = [ParsedLexiconEntryData(
            entry: LexiconEntry(id: "G2424-tbesg", strongsId: "G2424", lemma: "x", lexiconKey: "tbesg", lexiconName: "tbesg"),
            senses: rows, offset: 0
        )]
        let none: (String) -> [String] = { _ in [] }
        XCTAssertEqual(LexiconSubMeaningPick.target(subKeys: ["G2424K"], entries: page, letteredTargets: none)?.outlineRow, 2)
        XCTAssertEqual(LexiconSubMeaningPick.target(subKeys: ["G2424L"], entries: page, letteredTargets: none)?.outlineRow, 3)
    }
}

import XCTest
import GRDB
import LampCore
import LampModuleKit
@testable import Lamp_Bible

/// Where a passage Lamp names, in the English scheme, opens in an installed
/// translation: core's `readerOpens`, asked of the translation's own
/// numbering and rows.
final class ReaderPlacesTests: XCTestCase {
    private let database = ModuleDatabase.shared
    private var installed: [String] = []

    override func tearDown() {
        for id in installed { remove(id) }
        installed = []
        super.tearDown()
    }

    /// A translation holding a row for each of `verses`, numbered by
    /// `versification` with `departures`; removed when the test ends. Its
    /// rows are written straight to the database, not imported: an import
    /// would publish it to a synced library, if the test host has one.
    private func installTranslation(
        _ name: String, versification: String? = nil, departures: [String]? = nil, verses: [Int]
    ) throws -> String {
        let id = "places-\(name)-\(UUID().uuidString.prefix(8).lowercased())"
        installed.append(id)
        let mappings = try departures.map { String(decoding: try JSONEncoder().encode($0), as: UTF8.self) }
        try database.write { db in
            try db.execute(
                sql: """
                    INSERT INTO translations (id, name, abbreviation, language, versification, versification_mappings)
                    VALUES (?, ?, ?, 'en', ?, ?)
                    """,
                arguments: [id, name, name.prefix(4).uppercased(), versification ?? "standard", mappings]
            )
            for ref in verses {
                try db.execute(
                    sql: """
                        INSERT INTO translation_verses (translation_id, ref, book, chapter, verse, text)
                        VALUES (?, ?, ?, ?, ?, ?)
                        """,
                    arguments: [id, ref, ref / 1_000_000, ref / 1_000 % 1_000, ref % 1_000, "Verse \(ref)"]
                )
            }
        }
        return id
    }

    private func remove(_ id: String) {
        try? database.write { db in
            for table in ["translation_headings", "translation_verses", "translation_books"] {
                try db.execute(sql: "DELETE FROM \(table) WHERE translation_id = ?", arguments: [id])
            }
            try db.execute(sql: "DELETE FROM translations WHERE id = ?", arguments: [id])
        }
    }

    private static func psalm3(withTitleRow: Bool) -> [Int] {
        (withTitleRow ? [19_003_000] : []) + [19_003_001]
    }

    /// A translation's departures from its scheme move the passage: its
    /// Romans 14 holds the doxology the English scheme numbers 16:25–27.
    func testATranslationsDeparturesMoveThePassage() throws {
        let id = try installTranslation(
            "departures", departures: ["ROM 14:24-26 = ROM 16:25-27"],
            verses: [45_014_010, 45_014_024, 45_014_025, 45_014_026]
        )
        XCTAssertEqual(
            ReaderPlaces.opens(45_016_025, through: 45_016_027, in: id),
            LampVersification.ReaderPlace(start: 45_014_024, end: 45_014_026)
        )
        // A verse the departures don't touch opens where it is.
        XCTAssertEqual(ReaderPlaces.opens(45_014_010, in: id), LampVersification.ReaderPlace(start: 45_014_010, end: nil))
    }

    /// A psalm's title, verse 0, is the verse where the translation keeps a
    /// row for it, and opens at verse 1 below it where it keeps none.
    func testAPsalmsTitleOpensAtItsRowOrAtVerseOne() throws {
        let withRow = try installTranslation("titled", verses: Self.psalm3(withTitleRow: true))
        let without = try installTranslation("untitled", verses: Self.psalm3(withTitleRow: false))
        XCTAssertEqual(ReaderPlaces.opens(19_003_000, in: withRow)?.start, 19_003_000)
        XCTAssertEqual(ReaderPlaces.opens(19_003_000, in: without)?.start, 19_003_001)

        // What a preview reads: mapped only for a passage Lamp names; one in
        // the translation's own numbering is read as it is.
        XCTAssertEqual(
            ReaderPlaces.shown(19_003_000, through: nil, in: without, namedByLamp: true)?.start, 19_003_001
        )
        XCTAssertEqual(
            ReaderPlaces.shown(19_003_000, through: nil, in: without, namedByLamp: false),
            LampVersification.ReaderPlace(start: 19_003_000, end: nil)
        )
    }

    /// A link to a whole chapter ends on 999, the chapter's end: it opens the
    /// chapter, not its first verse alone.
    func testAWholeChapterKeepsItsEnd() throws {
        let id = try installTranslation("untitled", verses: Self.psalm3(withTitleRow: false))
        XCTAssertEqual(
            ReaderPlaces.opens(19_003_001, through: 19_003_999, in: id),
            LampVersification.ReaderPlace(start: 19_003_001, end: 19_003_008)
        )
    }

    /// A verse the translation's numbering has but its rows don't, as a
    /// psalm in a translation of one chapter, has nowhere to open.
    func testAVerseWithNoRowOpensNothing() throws {
        let id = try installTranslation("untitled", verses: Self.psalm3(withTitleRow: false))
        XCTAssertNotNil(ReaderPlaces.opens(19_003_001, in: id))
        XCTAssertNil(ReaderPlaces.opens(19_004_001, in: id))
    }

    /// A translation numbered by another scheme opens the English verse at
    /// its own, and a verse it doesn't have opens nothing.
    func testAnotherSchemeOpensItsOwnVerse() throws {
        let id = try installTranslation("septuagint", versification: "lxx", verses: [19_050_003])
        XCTAssertEqual(ReaderPlaces.opens(19_051_001, in: id)?.start, 19_050_003)
        XCTAssertNil(ReaderPlaces.opens(2_036_009, in: id))
    }

    /// A verse one translation shows opens in another where core says: from
    /// a Bible keeping a psalm's title as verse 0 to one keeping it as a
    /// heading, verse 1; from the Hebrew's own numbering, its counterpart.
    func testAVerseInOneTranslationOpensWhereAnotherShowsIt() throws {
        let titled = try installTranslation("titled", verses: Self.psalm3(withTitleRow: true))
        let untitled = try installTranslation("untitled", verses: Self.psalm3(withTitleRow: false))
        let hebrew = try installTranslation("hebrew", versification: "org", verses: [19_051_003])
        let english = try installTranslation("english", verses: [19_051_001])
        XCTAssertEqual(ReaderPlaces.opens(19_003_000, from: titled, in: untitled)?.start, 19_003_001)
        XCTAssertEqual(ReaderPlaces.opens(19_003_000, from: titled, in: titled)?.start, 19_003_000)
        XCTAssertEqual(ReaderPlaces.opens(19_051_003, from: hebrew, in: english)?.start, 19_051_001)
        XCTAssertNil(ReaderPlaces.opens(19_051_003, from: "not-installed", in: english))
        // A whole chapter named in the Hebrew's numbering ends at its last
        // verse there, Psalm 3:9, which is the English 3:8.
        XCTAssertEqual(ReaderPlaces.chapterEnd(19_003_999, in: .standard(.original)), 19_003_009)
        XCTAssertEqual(ReaderPlaces.chapterEnd(19_003_999), 19_003_008)
    }

    /// A translation that isn't installed has nowhere to open anything.
    func testATranslationNotInstalledOpensNothing() {
        XCTAssertNil(ReaderPlaces.opens(43_003_016, in: "places-not-installed-\(UUID().uuidString)"))
    }

    /// A preview maps only a verse Lamp names: in a host whose references
    /// are Lamp's, one naming no translation. A link naming its translation
    /// gives that translation's own numbering and opens unmapped (core-56).
    func testOnlyAVerseNamingNoTranslationIsMapped() {
        let english = PreviewItem.verse(index: 0, verseId: 19_003_000, displayText: "Ps 3:0")
        let translated = PreviewItem.verse(index: 1, verseId: 19_003_000, displayText: "Ps 3:0", translationId: "ESV")
        let strongs = PreviewItem.strongs(index: 2, key: "H1", displayText: "H1")
        XCTAssertTrue(PreviewSheet.isNamedByLamp(english, hostNamesByLamp: true))
        XCTAssertFalse(PreviewSheet.isNamedByLamp(translated, hostNamesByLamp: true))
        XCTAssertFalse(PreviewSheet.isNamedByLamp(english, hostNamesByLamp: false))
        XCTAssertFalse(PreviewSheet.isNamedByLamp(strongs, hostNamesByLamp: true))
    }

    /// A commentary link from outside whose commentary isn't installed
    /// opens its passage where `ReaderPlaces` says, in the reader's
    /// translation: a psalm's title at its verse 0 where that translation
    /// holds one, at verse 1 where it doesn't. A verse link to a title keeps
    /// it: a preview's arrow sends one already resolved.
    @MainActor
    func testALinkFromOutsideOpensItsPassageWhereTheReadersTranslationShowsIt() async throws {
        let titled = try installTranslation("titled", verses: Self.psalm3(withTitleRow: true))
        let untitled = try installTranslation("untitled", verses: Self.psalm3(withTitleRow: false))
        let module = "places-absent-\(UUID().uuidString.prefix(8).lowercased())"
        let url = try XCTUnwrap(URL(string: "lampbible://commentary?module=\(module)&sv=19003000"))
        let link = try XCTUnwrap(DeepLinkManager.commentaryLink(in: url))
        for (translation, verse) in [(titled, 19_003_000), (untitled, 19_003_001)] {
            guard case .reader(let start, let shown) = try await DeepLinkManager.commentaryRoute(
                link, readerTranslationID: translation, fontSize: 17
            ) else { return XCTFail(translation) }
            XCTAssertEqual(start, verse, translation)
            XCTAssertEqual(shown, translation)
        }
        // Nowhere in a translation without the psalm: nothing opens.
        let gospel = try installTranslation("gospel", verses: [43_003_016])
        guard case .nowhere = try await DeepLinkManager.commentaryRoute(link, readerTranslationID: gospel, fontSize: 17) else {
            return XCTFail("a passage the reader can't show opened")
        }

        let manager = DeepLinkManager.shared
        defer { manager.clearPending() }
        manager.handleURL(try XCTUnwrap(URL(string: "lampbible://verse/19003000")))
        XCTAssertEqual(manager.pendingVerseId, 19_003_000)
    }

    /// A verse from a Strong's analysis in one translation opens in a reader
    /// showing another where core says: a psalm's title kept as verse 0 at
    /// verse 1 in a reader keeping it as a heading. In the same translation
    /// it opens where it is, even numbered otherwise than English.
    func testAnAnalysisVerseOpensWhereTheHostsReaderShowsIt() async throws {
        let titled = try installTranslation("titled", verses: Self.psalm3(withTitleRow: true))
        let untitled = try installTranslation("untitled", verses: Self.psalm3(withTitleRow: false))
        let hebrew = try installTranslation("hebrew", versification: "org", verses: [19_051_003])
        let source = ReaderSource(reference: 19_003_000, translationID: titled)
        let toUntitled = await ReaderDestination.start(of: source, in: untitled)
        let toTitled = await ReaderDestination.start(of: source, in: titled)
        let hebrewInItself = await ReaderDestination.start(
            of: ReaderSource(reference: 19_051_003, translationID: hebrew), in: hebrew
        )
        XCTAssertEqual(toUntitled, 19_003_001)
        XCTAssertEqual(toTitled, 19_003_000)
        XCTAssertEqual(hebrewInItself, 19_051_003)
    }

    /// A Septuagint row opens from its Hebrew reference, not the verse it
    /// previews. Hebrew Psalm 3:1 is the title; in a translation keeping the
    /// title as a heading the row previews 3:1 there. Opened in a reader
    /// numbered as the Hebrew, the row lands on the title at 3:1; mapped
    /// again from the preview, it would land on 3:2 (found by Codex).
    func testASeptuagintRowOpensFromItsHebrewReference() async throws {
        let untitled = try installTranslation("untitled", verses: Self.psalm3(withTitleRow: false))
        let hebrew = try installTranslation("hebrew", versification: "org", verses: [19_003_001, 19_003_002])
        let row = SeptuagintLoader.Verse(
            reference: 19_003_001, opensAt: 19_003_001, isTitle: true, hebrewTranslationID: hebrew
        )
        let source = row.readerSource(shownIn: untitled)
        XCTAssertEqual(source, ReaderSource(reference: 19_003_001, translationID: hebrew))
        let fromRow = await ReaderDestination.start(of: source, in: hebrew)
        let fromPreview = await ReaderDestination.start(
            of: ReaderSource(reference: row.shownReference, translationID: untitled), in: hebrew
        )
        XCTAssertEqual(fromRow, 19_003_001)
        XCTAssertEqual(fromPreview, 19_003_002, "the case the Hebrew reference avoids")
        // Before the Hebrew is read, the verse shown.
        XCTAssertEqual(
            SeptuagintLoader.Verse(reference: 19_003_001).readerSource(shownIn: untitled),
            ReaderSource(reference: 19_003_001, translationID: untitled)
        )
    }

    /// The reader a search's verse opens in: standalone, its own reader in
    /// the translation the verses were shown in; in a sheet, the reader it
    /// was opened over, which a lexicon's search names, as it searches
    /// another translation (found by Codex).
    func testASearchsVerseOpensInTheReaderItGoesTo() {
        XCTAssertEqual(SearchView.readerTranslation(standalone: true, shown: "LXX", searched: "KJV", hostReader: "ESV"), "LXX")
        XCTAssertEqual(SearchView.readerTranslation(standalone: true, shown: nil, searched: "KJV", hostReader: nil), "KJV")
        XCTAssertEqual(SearchView.readerTranslation(standalone: false, shown: "LXX", searched: "KJV", hostReader: "WLC"), "WLC")
        XCTAssertEqual(SearchView.readerTranslation(standalone: false, shown: nil, searched: "KJV", hostReader: nil), "KJV")
    }

    /// A writing in a sheet opens a verse where it is itself. Its sheet goes
    /// as the reader opens, and stays while something unsaved holds that back.
    @MainActor
    func testAWritingsSheetClosesAsItsVerseOpens() async throws {
        for (named, opened) in [(nil, nil), (bundledID("ASV"), bundledID("ASV")), ("not here", nil)] {
            let navigator = AppNavigator.seeing(), form = AppNavigator.Form()
            navigator.note(form, isUnsaved: true, at: .init(navigator))
            navigator.present(.importedDecks)
            await DevotionalView.openReader(at: 19_003_000, translationID: named, in: navigator).value
            XCTAssertNotNil(navigator.presented, "Its sheet went, and nothing opened")
            XCTAssertTrue(navigator.path.isEmpty)
            navigator.note(form, isUnsaved: false, at: .init(navigator))
            navigator.settle()
            XCTAssertNil(navigator.presented)
            guard case .passage(let passage) = navigator.path.last else { return XCTFail("No reader opened") }
            XCTAssertEqual(passage.verseID, 19_003_000)
            XCTAssertEqual(passage.translationID, opened.map(LampExactID.init))
        }
    }

    /// A verse a translation holds opens in that translation's reader as it
    /// is, though its declared scheme doesn't number it, as the bundled
    /// Septuagint holds Proverbs 24:35 (found by Codex).
    func testAVerseOpensInItsOwnTranslationWhereItsSchemeLacksIt() async throws {
        let id = try installTranslation("extra", verses: [20_024_034, 20_024_035])
        XCTAssertNil(ReaderPlaces.opens(20_024_035, from: id, in: id), "the scheme numbers Proverbs 24:35 after all")
        let start = await ReaderDestination.start(of: ReaderSource(reference: 20_024_035, translationID: id), in: id)
        XCTAssertEqual(start, 20_024_035)
    }

    /// Open in Reader is offered only once the verse is found in the host's
    /// reader: not while that is read, and not where the reader has nowhere
    /// to show it (an Old Testament verse in a New Testament alone), so the
    /// preview stays open to read.
    func testOpenInReaderIsHiddenWhereThereIsNowhereToGo() async throws {
        let titled = try installTranslation("titled", verses: Self.psalm3(withTitleRow: true))
        let gospel = try installTranslation("gospel", verses: [43_003_016])
        let key = VersePreviewSheet.StartKey(
            source: ReaderSource(reference: 19_003_001, translationID: titled), readerTranslationID: gospel
        )
        let nowhere = await ReaderDestination.start(of: key.source, in: gospel)
        XCTAssertNil(nowhere)
        XCTAssertNil(VersePreviewSheet.openStart(nil, for: key), "offered before it was read")
        XCTAssertNil(VersePreviewSheet.openStart((key, nowhere), for: key), "offered with nowhere to go")

        let there = VersePreviewSheet.StartKey(
            source: ReaderSource(reference: 19_003_001, translationID: titled), readerTranslationID: titled
        )
        let start = await ReaderDestination.start(of: there.source, in: titled)
        XCTAssertEqual(VersePreviewSheet.openStart((there, start), for: there), 19_003_001)
        // Read for another verse or reader: not this one's.
        XCTAssertNil(VersePreviewSheet.openStart((there, start), for: key))
    }

    /// A writing's link picker saves a passage naming no translation, so it
    /// offers the English scheme's chapters and verses, whatever the default
    /// translation numbers: Malachi has four chapters, Psalm 51 nineteen
    /// verses, Joel 2 thirty-two.
    func testTheLinkPickerOffersTheEnglishSchemesVerses() {
        XCTAssertEqual(LinkEditorSheet.chapterNumbers(book: 39), Array(1...4))
        XCTAssertEqual(LinkEditorSheet.verseNumbers(book: 19, chapter: 51), Array(1...19))
        XCTAssertEqual(LinkEditorSheet.verseNumbers(book: 29, chapter: 2), Array(1...32))
    }

    /// The arrow maps into the translation the reader it moves shows: the
    /// host's, else the window's reader's (a book's or a writing's arrow
    /// opens the reader in it), else the preview's.
    func testTheArrowMapsInTheReadersTranslation() {
        XCTAssertEqual(PreviewSheet.departureTranslation(host: "KJV", window: "LXX", preview: "ESV"), "KJV")
        XCTAssertEqual(PreviewSheet.departureTranslation(host: nil, window: "LXX", preview: "ESV"), "LXX")
        XCTAssertEqual(PreviewSheet.departureTranslation(host: "", window: "LXX", preview: "ESV"), "LXX")
        XCTAssertEqual(PreviewSheet.departureTranslation(host: nil, window: "", preview: "ESV"), "ESV")
        XCTAssertNil(PreviewSheet.departureTranslation(host: nil, window: "", preview: nil))
    }
}

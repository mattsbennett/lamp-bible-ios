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

    /// A translation of `books`, given as JSON, declaring `meta` besides its
    /// id and name; removed when the test ends.
    private func installTranslation(_ name: String, meta: String = "", books: String) async throws -> String {
        let id = "places-\(name)-\(UUID().uuidString.prefix(8).lowercased())"
        installed.append(id)
        let json = """
            {"meta": {"schemaVersion": "1.0", "id": "\(id)", "type": "translation",
                      "name": "\(name)", "abbreviation": "\(name.prefix(4).uppercased())", "language": "en"\(meta)},
             "books": \(books)}
            """
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let url = folder.appendingPathComponent(id).appendingPathExtension("lamp")
        _ = try LampModuleCompiler().compile(data: Data(json.utf8), sourceFilename: "\(id).json", destinationURL: url)
        try await ModuleSyncManager.shared.importModuleFromFile(url: url, moduleType: .translation)
        return id
    }

    private func remove(_ id: String) {
        try? database.write { db in
            for table in ["translation_headings", "translation_verses", "translation_books"] {
                try db.execute(sql: "DELETE FROM \(table) WHERE translation_id = ?", arguments: [id])
            }
            try db.execute(sql: "DELETE FROM translations WHERE id = ?", arguments: [id])
            try db.execute(sql: "DELETE FROM modules WHERE id = ?", arguments: [id])
        }
    }

    private static func psalm3(withTitleRow: Bool) -> String {
        let title = withTitleRow ? #"{"v": 0, "ref": 19003000, "content": {"text": "A Psalm of David"}},"# : ""
        return #"""
            [{"id": "Psa", "name": "Psalms", "number": 19, "testament": "OT",
              "chapters": [{"chapter": 3, "verses": [\#(title)
                {"v": 1, "ref": 19003001, "content": {"text": "O LORD, how many are my foes!"}}]}]}]
            """#
    }

    /// A translation's departures from its scheme move the passage: its
    /// Romans 14 holds the doxology the English scheme numbers 16:25–27.
    func testATranslationsDeparturesMoveThePassage() async throws {
        let id = try await installTranslation(
            "departures",
            meta: #", "versificationMappings": ["ROM 14:24-26 = ROM 16:25-27"]"#,
            books: #"""
                [{"id": "Rom", "name": "Romans", "number": 45, "testament": "NT",
                  "chapters": [{"chapter": 14, "verses": [
                    {"v": 10, "ref": 45014010, "content": {"text": "Why do you pass judgment"}},
                    {"v": 24, "ref": 45014024, "content": {"text": "Now to him"}},
                    {"v": 25, "ref": 45014025, "content": {"text": "according to"}},
                    {"v": 26, "ref": 45014026, "content": {"text": "to the only wise God"}}]}]}]
                """#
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
    func testAPsalmsTitleOpensAtItsRowOrAtVerseOne() async throws {
        let withRow = try await installTranslation("titled", books: Self.psalm3(withTitleRow: true))
        let without = try await installTranslation("untitled", books: Self.psalm3(withTitleRow: false))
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
    func testAWholeChapterKeepsItsEnd() async throws {
        let id = try await installTranslation("untitled", books: Self.psalm3(withTitleRow: false))
        XCTAssertEqual(
            ReaderPlaces.opens(19_003_001, through: 19_003_999, in: id),
            LampVersification.ReaderPlace(start: 19_003_001, end: 19_003_008)
        )
    }

    /// A verse the translation's numbering has but its rows don't, as a
    /// psalm in a translation of one chapter, has nowhere to open.
    func testAVerseWithNoRowOpensNothing() async throws {
        let id = try await installTranslation("untitled", books: Self.psalm3(withTitleRow: false))
        XCTAssertNotNil(ReaderPlaces.opens(19_003_001, in: id))
        XCTAssertNil(ReaderPlaces.opens(19_004_001, in: id))
    }

    /// A translation numbered by another scheme opens the English verse at
    /// its own, and a verse it doesn't have opens nothing.
    func testAnotherSchemeOpensItsOwnVerse() async throws {
        let id = try await installTranslation(
            "septuagint",
            meta: #", "versification": "lxx""#,
            books: #"""
                [{"id": "Psa", "name": "Psalms", "number": 19, "testament": "OT",
                  "chapters": [{"chapter": 50, "verses": [
                    {"v": 3, "ref": 19050003, "content": {"text": "Have mercy on me, O God"}}]}]}]
                """#
        )
        XCTAssertEqual(ReaderPlaces.opens(19_051_001, in: id)?.start, 19_050_003)
        XCTAssertNil(ReaderPlaces.opens(2_036_009, in: id))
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

    /// A link from outside to a psalm title's note opens the reader at the
    /// psalm's verse 1, not at a verse 0 it would never find, until that
    /// route asks `ReaderPlaces`.
    @MainActor
    func testALinkFromOutsideToAPsalmsTitleOpensItsVerseOne() throws {
        let manager = DeepLinkManager.shared
        defer { manager.clearPending() }
        manager.handleURL(try XCTUnwrap(URL(string: "lampbible://commentary?module=esvsb&sv=19003000")))
        XCTAssertEqual(manager.pendingVerseId, 19_003_001)
        manager.handleURL(try XCTUnwrap(URL(string: "lampbible://commentary?module=esvsb&sv=19003002")))
        XCTAssertEqual(manager.pendingVerseId, 19_003_002)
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

import SwiftUI
import XCTest
import LampCore
import LampModuleKit
@testable import Lamp_Bible

/// Links to places in a book: what the styler makes of a link's target, and
/// how the reader finds the section and block the link names.
final class BookPlaceLinkTests: XCTestCase {
    private let styler = BookTextStyler(footnoteNumbers: [:], fontSize: 17, moduleID: "guide")

    /// "See the map here." with a link on "the map".
    private func linked(url: String? = nil, target: LampLinkTarget? = nil) -> BookAnnotatedText {
        BookAnnotatedText(
            text: "See the map here.",
            annotations: [
                LampBookAnnotation(type: "link", start: 4, end: 11, data: LampBookAnnotationData(url: url, target: target)),
            ]
        )
    }

    private func attributes(of piece: String, in text: AttributedString, file: StaticString = #filePath, line: UInt = #line) -> AttributeContainer? {
        guard let range = text.range(of: piece) else {
            XCTFail("\(piece) not in \(String(text.characters))", file: file, line: line)
            return nil
        }
        let pieceRuns = text[range].runs
        XCTAssertEqual(pieceRuns.count, 1, "\(piece) is more than one run", file: file, line: line)
        return pieceRuns.first?.attributes
    }

    // MARK: The styler

    func testATargetWithAnAddressOpensThePlaceUnderlinedNot() throws {
        let styled = styler.text(linked(url: "https://example.com/map", target: LampLinkTarget(section: "maps", anchor: "fig2")))
        let link = try XCTUnwrap(attributes(of: "the map", in: styled))
        XCTAssertEqual(link.link, URL(string: "lampbible://book?module=guide&section=maps&anchor=fig2"))
        XCTAssertNil(link.underlineStyle)
        XCTAssertEqual(
            link.link.flatMap(BookPlaceLink.init(url:)),
            BookPlaceLink(moduleID: "guide", sectionID: "maps", blockID: "fig2")
        )
    }

    func testATargetAloneOpensThePlace() throws {
        let styled = styler.text(linked(target: LampLinkTarget(section: "maps")))
        let link = try XCTUnwrap(attributes(of: "the map", in: styled))
        XCTAssertEqual(link.link, URL(string: "lampbible://book?module=guide&section=maps"))
        XCTAssertNil(link.underlineStyle)
        XCTAssertNil(try XCTUnwrap(attributes(of: "See ", in: styled)).link)
    }

    func testAnotherBooksTargetNamesThatBook() throws {
        let styled = styler.text(linked(target: LampLinkTarget(kind: "book", module: "atlas", section: "s 1", anchor: "a&b")))
        let link = try XCTUnwrap(attributes(of: "the map", in: styled))
        XCTAssertEqual(
            link.link.flatMap(BookPlaceLink.init(url:)),
            BookPlaceLink(moduleID: "atlas", sectionID: "s 1", blockID: "a&b")
        )
        XCTAssertNil(link.underlineStyle)
    }

    /// A place in a book written as the link's address opens here, as a
    /// target does, so it isn't underlined as leaving the app.
    func testAPlaceWrittenAsTheAddressIsNotUnderlined() throws {
        let address = "lampbible://book?module=atlas&section=maps&anchor=plate"
        let styled = styler.text(linked(url: address))
        let link = try XCTUnwrap(attributes(of: "the map", in: styled))
        XCTAssertEqual(link.link, URL(string: address))
        XCTAssertNil(link.underlineStyle)
        XCTAssertEqual(
            link.link.flatMap(BookPlaceLink.init(url:)),
            BookPlaceLink(moduleID: "atlas", sectionID: "maps", blockID: "plate")
        )
    }

    /// A commentary's note written as the link's address opens here too, so
    /// it isn't underlined as leaving the app either.
    func testACommentaryAddressIsNotUnderlined() throws {
        let address = "lampbible://commentary?module=esvsb&sv=45005020"
        let link = try XCTUnwrap(attributes(of: "the map", in: styler.text(linked(url: address))))
        XCTAssertEqual(link.link, URL(string: address))
        XCTAssertNil(link.underlineStyle)
    }

    func testAnAddressAloneLeavesTheAppUnderlined() throws {
        let styled = styler.text(linked(url: "https://example.com/map"))
        let link = try XCTUnwrap(attributes(of: "the map", in: styled))
        XCTAssertEqual(link.link, URL(string: "https://example.com/map"))
        XCTAssertEqual(link.underlineStyle, .single)
    }

    /// A commentary's note opens here by its address, in place of the
    /// link's own, as a place in a book does: core's `commentary?…` link.
    func testACommentarysNoteOpensByItsAddress() throws {
        let note = LampLinkTarget(kind: "commentary", module: "esvsb", startReference: 45_005_020, unit: "grace", anchor: "p2")
        let styled = styler.text(linked(url: "https://example.com/note", target: note))
        let link = try XCTUnwrap(attributes(of: "the map", in: styled))
        XCTAssertEqual(link.link, URL(string: "lampbible://commentary?module=esvsb&sv=45005020&unit=grace&anchor=p2"))
        XCTAssertNil(link.underlineStyle)
        XCTAssertEqual(
            link.link.map(ModuleTextLink.init),
            .commentaryPlace(.commentaryPassage(
                moduleID: "esvsb", reference: 45_005_020, endReference: nil, suffix: nil, unit: "grace", anchor: "p2"
            ))
        )
    }

    /// A target the phone can't open falls back to the address: one naming
    /// no single place in a commentary, and a target naming no module in a
    /// styler that knows no book.
    func testAnUnusableTargetLeavesTheAddress() throws {
        let nowhere = LampLinkTarget(kind: "commentary", module: "esvsb")
        let styled = styler.text(linked(url: "https://example.com/intro", target: nowhere))
        let link = try XCTUnwrap(attributes(of: "the map", in: styled))
        XCTAssertEqual(link.link, URL(string: "https://example.com/intro"))
        XCTAssertEqual(link.underlineStyle, .single)

        let bookless = BookTextStyler(footnoteNumbers: [:], fontSize: 17, moduleID: "")
        let unnamed = bookless.text(linked(url: "https://example.com/map", target: LampLinkTarget(section: "maps")))
        let fallback = try XCTUnwrap(attributes(of: "the map", in: unnamed))
        XCTAssertEqual(fallback.link, URL(string: "https://example.com/map"))
        XCTAssertEqual(fallback.underlineStyle, .single)

        // With no address either, the words link nowhere, as before.
        let unlinked = styler.text(linked(target: nowhere))
        XCTAssertNil(try XCTUnwrap(attributes(of: "the map", in: unlinked)).link)
    }

    /// A front-matter target opens the section by core's address, in a book
    /// and in a commentary, where a bare one is the commentary's own.
    func testAFrontMatterTargetOpensByItsAddress() throws {
        let commentary = BookTextStyler(footnoteNumbers: [:], fontSize: 16, moduleID: "esvsb", containingKind: "commentary")
        for styler in [styler, commentary] {
            XCTAssertEqual(
                styler.placeURL(for: LampLinkTarget(kind: "commentary", module: "esvsb", book: 45, section: "intro", anchor: "p1")),
                URL(string: "lampbible://commentary?module=esvsb&book=45&section=intro&anchor=p1")
            )
        }
        XCTAssertEqual(
            commentary.placeURL(for: LampLinkTarget(book: 45, section: "intro")),
            URL(string: "lampbible://commentary?module=esvsb&book=45&section=intro")
        )
        let styled = styler.text(linked(url: "https://example.com/intro", target: LampLinkTarget(kind: "commentary", module: "esvsb", book: 45, section: "intro")))
        let link = try XCTUnwrap(attributes(of: "the map", in: styled))
        XCTAssertEqual(link.link.map(ModuleTextLink.init), .commentaryPlace(.commentaryFrontMatter(moduleID: "esvsb", book: 45, sectionID: "intro", anchor: nil)))
        XCTAssertNil(link.underlineStyle)
    }

    /// A scripture annotation's note ("see note on…") opens the note, by
    /// its address in place of the verse's; one without a note, its verses.
    func testAScriptureTargetOpensItsNote() throws {
        let text = BookAnnotatedText(
            text: "Read Rom 5:20 now, and Rom 6:1.",
            annotations: [
                LampBookAnnotation(
                    type: "scripture", start: 5, end: 13,
                    data: LampBookAnnotationData(
                        startReference: 45_005_020,
                        target: LampLinkTarget(kind: "commentary", module: "esvsb", startReference: 45_005_020)
                    )
                ),
                LampBookAnnotation(type: "scripture", start: 23, end: 30, data: LampBookAnnotationData(startReference: 45_006_001)),
            ]
        )
        let styled = styler.text(text)
        let note = try XCTUnwrap(attributes(of: "Rom 5:20", in: styled))
        XCTAssertEqual(note.link, URL(string: "lampbible://commentary?module=esvsb&sv=45005020"))
        XCTAssertNil(note.underlineStyle)
        XCTAssertEqual(try XCTUnwrap(attributes(of: "Rom 6:1", in: styled)).link, URL(string: "lampbible://verse/45006001"))
    }

    /// A "see note" passage in a commentary's blocks opens its note, so it
    /// isn't one of the passages its previews step through; a passage
    /// without one still is.
    func testASeeNotePassageIsNoCitation() throws {
        let content = BookAnnotatedText(
            text: "See note on Rom 5:20; compare Rom 6:1.",
            annotations: [
                LampBookAnnotation(
                    type: "scripture", start: 12, end: 20,
                    data: LampBookAnnotationData(startReference: 45_005_020, target: LampLinkTarget(startReference: 45_005_020))
                ),
                LampBookAnnotation(type: "scripture", start: 30, end: 37, data: LampBookAnnotationData(startReference: 45_006_001)),
            ]
        )
        let document = commentaryDocument(content)
        let note = try XCTUnwrap(attributes(of: "Rom 5:20", in: document.text(for: content)))
        XCTAssertEqual(note.link, URL(string: "lampbible://commentary?module=esvsb&sv=45005020"))
        XCTAssertEqual(
            CommentaryBlockCitation.citations(in: document),
            [CommentaryBlockCitation(reference: 45_006_001, endReference: nil, text: "Rom 6:1")]
        )
    }

    func testOnlyABookLinkIsAPlace() throws {
        XCTAssertNil(BookPlaceLink(url: try XCTUnwrap(URL(string: "lampbible://commentary?module=esvsb&sv=45005020"))))
        XCTAssertNil(BookPlaceLink(url: try XCTUnwrap(URL(string: "lampbible://verse/45005020"))))
        XCTAssertNil(BookPlaceLink(url: try XCTUnwrap(URL(string: "https://example.com/map"))))
    }

    // MARK: In a commentary

    /// A commentary unit's blocks, as the panel will build them: read under
    /// the commentary's kind, so a target that names no kind is one of its
    /// own notes or front matter (`LampLinkTarget.destination(in:)`).
    private func commentaryDocument(_ content: BookAnnotatedText) -> BookSectionDocument {
        BookSectionDocument(
            sectionID: "unit", blocks: [BookContentBlock(type: "paragraph", content: content)],
            footnoteNumbers: [:], fontSize: 16, moduleID: "esvsb", containingKind: "commentary"
        )
    }

    /// A bare passage is a note in the commentary the text is in, opened by
    /// its address, and names nowhere in a book, where it is dropped.
    func testABarePassageIsATargetInACommentaryOnly() throws {
        let note = LampLinkTarget(startReference: 45_005_020)
        let content = linked(target: note)

        let inCommentary = commentaryDocument(content)
        XCTAssertTrue(inCommentary.isStyledAhead(content))
        let kept = try XCTUnwrap(attributes(of: "the map", in: inCommentary.text(for: content)))
        XCTAssertEqual(kept[LampBookTextAttributes.LinkTarget.self], note)
        XCTAssertEqual(kept.link, URL(string: "lampbible://commentary?module=esvsb&sv=45005020"))

        let inBook = try XCTUnwrap(attributes(of: "the map", in: styler.text(content)))
        XCTAssertNil(inBook[LampBookTextAttributes.LinkTarget.self])
        XCTAssertNil(inBook.link)
    }

    /// A bare section is a place in a book and none in a commentary, which
    /// must name the book it links to.
    func testABareSectionIsNoPlaceInACommentary() throws {
        let commentary = BookTextStyler(footnoteNumbers: [:], fontSize: 16, moduleID: "esvsb", containingKind: "commentary")
        XCTAssertNil(commentary.placeURL(for: LampLinkTarget(section: "maps")))
        XCTAssertEqual(
            styler.placeURL(for: LampLinkTarget(section: "maps")),
            URL(string: "lampbible://book?module=guide&section=maps")
        )
        XCTAssertEqual(
            commentary.placeURL(for: LampLinkTarget(kind: "book", module: "atlas", section: "maps")),
            URL(string: "lampbible://book?module=atlas&section=maps")
        )

        // Drawn, the bare one links nowhere, or to its address if it has one.
        let content = linked(url: "https://example.com/map", target: LampLinkTarget(section: "maps"))
        let drawn = try XCTUnwrap(attributes(of: "the map", in: commentaryDocument(content).text(for: content)))
        XCTAssertEqual(drawn.link, URL(string: "https://example.com/map"))
        XCTAssertEqual(drawn.underlineStyle, .single)
    }

    // MARK: Finding the place

    /// A figure's child keeps the figure as the reader's place, and names
    /// itself as where the scroll ends: landing at the figure alone left a
    /// tall figure's later child off screen (Codex).
    func testABlockIdFindsItsBlockTheFirstOfTwoAndAFiguresChildItself() {
        let blocks = [
            BookContentBlock(type: "paragraph", id: "intro"),
            BookContentBlock(type: "paragraph"),
            BookContentBlock(
                type: "figure", id: "fig1",
                children: [BookContentBlock(type: "image", id: "map1"), BookContentBlock(type: "paragraph", id: "key")]
            ),
            BookContentBlock(type: "heading", id: "intro"),
            BookContentBlock(type: "paragraph", id: "end"),
        ]
        XCTAssertEqual(BookPlaces.anchor(of: "intro", in: blocks), LampBlockAnchor(block: 0))
        XCTAssertEqual(BookPlaces.anchor(of: "fig1", in: blocks), LampBlockAnchor(block: 2))
        XCTAssertEqual(BookPlaces.anchor(of: "map1", in: blocks), LampBlockAnchor(block: 2, child: 0))
        XCTAssertEqual(BookPlaces.anchor(of: "key", in: blocks), LampBlockAnchor(block: 2, child: 1))
        XCTAssertEqual(BookPlaces.anchor(of: "end", in: blocks), LampBlockAnchor(block: 4))
        // A block that isn't there, or none, is the section's heading.
        XCTAssertEqual(BookPlaces.anchor(of: "missing", in: blocks), .top)
        XCTAssertEqual(BookPlaces.anchor(of: nil, in: blocks), LampBlockAnchor(block: -1))
    }

    /// Two sections, two blocks and two books whose ids differ only in
    /// their Unicode form (`café` composed and decomposed) are two each, as
    /// SQLite stores them: a link to the second lands on the second.
    func testIDsThatDifferOnlyInUnicodeFormAreTwo() {
        let composed = "caf\u{E9}", decomposed = "cafe\u{301}"
        XCTAssertEqual(composed, decomposed, "Swift takes them for one")
        let sections = [
            BookSectionKey(id: "guide:first", sectionId: composed),
            BookSectionKey(id: "guide:second", sectionId: decomposed),
        ]
        XCTAssertEqual(BookPlaces.resolve(place(decomposed), in: sections), .section(rowID: "guide:second", blockID: nil))
        XCTAssertEqual(BookPlaces.resolve(place(composed), in: sections), .section(rowID: "guide:first", blockID: nil))

        let blocks = [
            BookContentBlock(type: "paragraph", id: composed),
            BookContentBlock(type: "figure", children: [BookContentBlock(type: "image", id: decomposed)]),
        ]
        XCTAssertEqual(BookPlaces.anchor(of: decomposed, in: blocks), LampBlockAnchor(block: 1, child: 0))
        XCTAssertEqual(BookPlaces.anchor(of: composed, in: blocks), LampBlockAnchor(block: 0))

        let other = BookPlaceLink(moduleID: decomposed, sectionID: "maps", blockID: nil)
        XCTAssertEqual(BookPlaces.otherBook(of: other, from: composed), decomposed)
        XCTAssertNil(BookPlaces.otherBook(of: other, from: decomposed))
        XCTAssertNil(BookPlaces.otherBook(of: BookPlaceLink(moduleID: nil, sectionID: "maps", blockID: nil), from: composed))
    }

    /// What a link to another book opens: the book at the place, or P1's
    /// alert for a book or section that isn't here.
    func testALinkToAnotherBookOpensItOrSaysWhatIsMissing() {
        let atlas = BookPlaceBook(title: "The Atlas", sections: [BookSectionKey(id: "atlas:one", sectionId: "one")])
        let one = BookPlaceLink(moduleID: "atlas", sectionID: "one", blockID: "fig")
        XCTAssertEqual(
            BookPlaces.opening(of: one, moduleID: "atlas", in: atlas),
            .book(BookLinkedBook(moduleID: "atlas", place: one))
        )
        let two = BookPlaceLink(moduleID: "atlas", sectionID: "two", blockID: nil)
        XCTAssertEqual(BookPlaces.opening(of: two, moduleID: "atlas", in: atlas), .alert(.missingSection(in: "The Atlas")))
        XCTAssertEqual(BookPlaces.opening(of: one, moduleID: "atlas", in: nil), .alert(.missingBook))
    }

    private func place(_ sectionID: String?, _ blockID: String? = nil) -> BookPlaceLink {
        BookPlaceLink(moduleID: "guide", sectionID: sectionID, blockID: blockID)
    }

    func testASectionIsFoundByItsDeclaredIDAndOpenedByItsRow() {
        func section(row: String, declared: String) -> BookSection {
            BookSection(
                id: row, moduleId: "guide", sectionId: declared, parentId: nil, sectionType: "chapter",
                number: nil, title: declared, subtitle: nil, depth: 0, orderIndex: 0,
                keyScripturesJson: nil, contentJson: "[]", searchText: ""
            )
        }
        // One section's row ID is another's declared ID: the link names the
        // declared one.
        let sections = [section(row: "guide:maps", declared: "intro"), section(row: "maps", declared: "maps")]
            .map(BookSectionKey.init)
        XCTAssertEqual(BookPlaces.resolve(place("maps", "fig2"), in: sections), .section(rowID: "maps", blockID: "fig2"))
        XCTAssertEqual(BookPlaces.resolve(place("intro"), in: sections), .section(rowID: "guide:maps", blockID: nil))
        XCTAssertEqual(BookPlaces.resolve(place("guide:maps"), in: sections), .missingSection)
    }

    /// A place that isn't here is said to be missing, never sent elsewhere:
    /// a section the installed copy lacks, or a book not installed.
    func testAPlaceThatIsntHereIsMissing() {
        let sections = [BookSectionKey(id: "guide:one", sectionId: "one")]
        XCTAssertEqual(BookPlaces.resolve(place("two", "fig2"), in: sections), .missingSection)
        XCTAssertEqual(BookPlaces.resolve(place("one", "fig2"), in: nil), .missingBook)
        XCTAssertEqual(BookPlaces.resolve(place(nil), in: nil), .missingBook)
        // A book with no sections still has none by that ID.
        XCTAssertEqual(BookPlaces.resolve(place("one"), in: []), .missingSection)
        // Naming no section, a link opens the book as it opens on its own.
        XCTAssertEqual(BookPlaces.resolve(place(nil), in: sections), .book)
    }

    /// The IDs a link is checked against, read without the sections' text,
    /// are the sections the reader opens: those of a book imported here, with
    /// its row IDs and declared IDs each where they belong.
    func testTheSectionKeysAreTheBooksSections() async throws {
        let book = "place-keys-\(UUID().uuidString.prefix(8).lowercased())"
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(book, isDirectory: true)
        defer {
            try? FileManager.default.removeItem(at: folder)
            try? ModuleDatabase.shared.deleteAllEntriesForModule(moduleId: book)
            try? ModuleDatabase.shared.deleteModule(id: book)
        }
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let json = folder.appendingPathComponent("book.json")
        try Data("""
        {
          "meta": {"schemaVersion": "1.0", "id": "\(book)", "type": "book", "title": "Keys", "language": "en"},
          "sections": [
            {"id": "one", "type": "chapter", "title": "One", "content": [{"type": "paragraph", "content": {"text": "One."}}],
             "sections": [{"id": "two", "type": "section", "title": "Two", "content": [{"type": "paragraph", "content": {"text": "Two."}}]}]},
            {"id": "three", "type": "chapter", "title": "Three", "content": [{"type": "paragraph", "content": {"text": "Three."}}]}
          ]
        }
        """.utf8).write(to: json)
        try await ModuleSyncManager.shared.importDocument(ModuleSyncManager.readDocument(at: json))

        let sections = try ModuleDatabase.shared.books.getBookSections(moduleId: book)
        let keys = try ModuleDatabase.shared.books.getBookSectionKeys(moduleId: book)
        XCTAssertEqual(keys, sections.map(BookSectionKey.init))
        XCTAssertEqual(keys.map(\.sectionId).sorted(), ["one", "three", "two"])
        XCTAssertFalse(keys.contains { $0.id == $0.sectionId }, "a row ID is the module's and the section's together")
        XCTAssertEqual(try ModuleDatabase.shared.books.getBookSectionKeys(moduleId: "no-such-book"), [])
        // As a link from another book or a commentary reads it, off main.
        let found = try await BookPlaces.readPlaceBook(moduleID: book)
        XCTAssertEqual(found?.title, "Keys")
        XCTAssertEqual(found?.sections, keys)
        let missing = try await BookPlaces.readPlaceBook(moduleID: "no-such-book")
        XCTAssertNil(missing)
        // The bundle's books, where it has any, read the same way.
        for bundled in try BundledModuleDatabase.shared.getBookModules().prefix(2) {
            XCTAssertEqual(
                try BundledModuleDatabase.shared.getBookSectionKeys(moduleId: bundled.id),
                try BundledModuleDatabase.shared.getBookSections(moduleId: bundled.id).map(BookSectionKey.init)
            )
        }
    }

    func testAMissingSectionNamesTheBook() {
        XCTAssertEqual(
            BookPlaceAlert.missingSection(in: "The Atlas"),
            BookPlaceAlert(title: "Section Not Found", message: "This section isn't in the installed copy of The Atlas.")
        )
        XCTAssertEqual(BookPlaceAlert.missingBook.title, "Book Not Installed")
    }

    /// Only a book route is a place; a scripture or other address is never
    /// handed to the shared parser from here, so a malformed one can't trap
    /// while a section is styled.
    func testOnlyABookRouteIsAPlace() {
        XCTAssertNotNil(BookPlaceLink(url: URL(string: "lampbible://book?module=guide&section=maps")!))
        XCTAssertNotNil(BookPlaceLink(url: URL(string: "lampbible:///book?module=guide&section=maps")!))
        XCTAssertNil(BookPlaceLink(url: URL(string: "lampbible://verse/99999999999999999999")!))
        // A legacy compact verse link whose chapter overflows core's
        // arithmetic: handed to the shared parser, this trapped.
        XCTAssertNil(BookPlaceLink(url: URL(string: "lampbible://gen9223372036854775:1")!))
        XCTAssertNil(BookPlaceLink(url: URL(string: "lampbible://commentary?module=c&book=43&section=s")!))
        XCTAssertNil(BookPlaceLink(url: URL(string: "https://example.com/book?module=guide")!))
    }
}

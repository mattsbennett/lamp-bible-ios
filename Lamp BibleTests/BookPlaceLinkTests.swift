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

    func testAnAddressAloneLeavesTheAppUnderlined() throws {
        let styled = styler.text(linked(url: "https://example.com/map"))
        let link = try XCTUnwrap(attributes(of: "the map", in: styled))
        XCTAssertEqual(link.link, URL(string: "https://example.com/map"))
        XCTAssertEqual(link.underlineStyle, .single)
    }

    /// A target the phone can't open falls back to the address: a
    /// commentary's note, until core reads one (step 6.7), and a target
    /// naming no module in a styler that knows no book.
    func testAnUnusableTargetLeavesTheAddress() throws {
        let note = LampLinkTarget(kind: "commentary", module: "esvsb", startReference: 45_005_020)
        let styled = styler.text(linked(url: "https://example.com/note", target: note))
        let link = try XCTUnwrap(attributes(of: "the map", in: styled))
        XCTAssertEqual(link.link, URL(string: "https://example.com/note"))
        XCTAssertEqual(link.underlineStyle, .single)

        let bookless = BookTextStyler(footnoteNumbers: [:], fontSize: 17, moduleID: "")
        let unnamed = bookless.text(linked(url: "https://example.com/map", target: LampLinkTarget(section: "maps")))
        let fallback = try XCTUnwrap(attributes(of: "the map", in: unnamed))
        XCTAssertEqual(fallback.link, URL(string: "https://example.com/map"))
        XCTAssertEqual(fallback.underlineStyle, .single)

        // With no address either, the words link nowhere, as before.
        let nowhere = styler.text(linked(target: note))
        XCTAssertNil(try XCTUnwrap(attributes(of: "the map", in: nowhere)).link)
    }

    /// A scripture annotation's note waits on core (step 6.7): it opens its
    /// passage, as it always has.
    func testAScriptureTargetStillOpensItsPassage() throws {
        let text = BookAnnotatedText(
            text: "Read Rom 5:20 now.",
            annotations: [
                LampBookAnnotation(
                    type: "scripture", start: 5, end: 13,
                    data: LampBookAnnotationData(
                        startReference: 45_005_020,
                        target: LampLinkTarget(kind: "commentary", module: "esvsb", startReference: 45_005_020)
                    )
                ),
            ]
        )
        let styled = styler.text(text)
        let passage = try XCTUnwrap(attributes(of: "Rom 5:20", in: styled))
        XCTAssertEqual(passage.link, URL(string: "lampbible://verse/45005020"))
        XCTAssertNil(passage.underlineStyle)
    }

    func testOnlyABookLinkIsAPlace() throws {
        XCTAssertNil(BookPlaceLink(url: try XCTUnwrap(URL(string: "lampbible://commentary?module=esvsb&sv=45005020"))))
        XCTAssertNil(BookPlaceLink(url: try XCTUnwrap(URL(string: "lampbible://verse/45005020"))))
        XCTAssertNil(BookPlaceLink(url: try XCTUnwrap(URL(string: "https://example.com/map"))))
    }

    // MARK: Finding the place

    func testABlockIdFindsItsBlockTheFirstOfTwoAndAFiguresChildItsFigure() {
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
        let indexByID = BookPlaces.blockIndexByID(blocks)
        XCTAssertEqual(indexByID["intro"], 0)
        XCTAssertEqual(indexByID["fig1"], 2)
        XCTAssertEqual(indexByID["map1"], 2)
        XCTAssertEqual(indexByID["key"], 2)
        XCTAssertEqual(indexByID["end"], 4)
        XCTAssertNil(indexByID["missing"])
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
        XCTAssertEqual(BookPlaces.sectionRowID(forSectionID: "maps", in: sections), "maps")
        XCTAssertEqual(BookPlaces.sectionRowID(forSectionID: "intro", in: sections), "guide:maps")
        XCTAssertNil(BookPlaces.sectionRowID(forSectionID: "guide:maps", in: sections))
    }
}

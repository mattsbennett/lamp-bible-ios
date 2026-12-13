import XCTest
import LampCore
import LampModuleKit
@testable import Lamp_Bible

/// The one reading of a link tapped in a module's text, which the book
/// reader, its footnote sheet and a commentary unit's blocks all take.
final class ModuleTextLinkTests: XCTestCase {
    private static func link(_ string: String) throws -> ModuleTextLink {
        ModuleTextLink(try XCTUnwrap(URL(string: string), string))
    }

    /// Each kind of link, by its URL.
    func testEachLinkReadsAsItsKind() throws {
        let footnote = try XCTUnwrap(BookTextStyler.footnoteURL("a/7"))
        XCTAssertEqual(ModuleTextLink(footnote), .footnote("a/7"))

        let table: [(String, ModuleTextLink)] = [
            ("lampbible://verse/45005020", .passage(reference: 45_005_020, endReference: nil, translationID: nil)),
            ("lampbible://verse/45005020/45005021", .passage(reference: 45_005_020, endReference: 45_005_021, translationID: nil)),
            // As written: a view takes it as installed when it opens it.
            ("lampbible://verse/45005020?translation=KJV", .passage(reference: 45_005_020, endReference: nil, translationID: "KJV")),
            ("lampbible://reference/rom5:20-21", .passage(reference: 45_005_020, endReference: 45_005_021, translationID: nil)),
            ("lampbible://reading/45005020", .passage(reference: 45_005_020, endReference: nil, translationID: nil)),
            ("lampbible://read?reference=45005020&translation=KJV", .passage(reference: 45_005_020, endReference: nil, translationID: "KJV")),
            ("lampbible://strongs/G26", .strongs("G26")),
            ("lampbible://book?module=guide&section=maps", .bookPlace(BookPlaceLink(moduleID: "guide", sectionID: "maps", blockID: nil))),
            ("lampbible://book?module=guide&section=maps&anchor=fig", .bookPlace(BookPlaceLink(moduleID: "guide", sectionID: "maps", blockID: "fig"))),
            ("lampbible://writing/draft-1", .writing(id: "draft-1")),
            ("https://example.com/a", .web(try XCTUnwrap(URL(string: "https://example.com/a")))),
            ("mailto:someone@example.com", .web(try XCTUnwrap(URL(string: "mailto:someone@example.com")))),
        ]
        for (string, expected) in table {
            XCTAssertEqual(try Self.link(string), expected, string)
        }
    }

    /// A commentary link is a commentary place carrying core's link whole,
    /// its unit and anchor with it, which the old parse dropped to open the
    /// passage alone; a front-matter link is one too, with its book and
    /// section. Until the note opens, the passage is what a place on one
    /// opens, and front matter none.
    func testACommentaryLinkIsAPlaceCarryingCoresLink() throws {
        let link = try Self.link("lampbible://commentary?module=NIC&sv=43001001&ev=43001005&suffix=a&unit=prologue&anchor=fig-map")
        XCTAssertEqual(link, .commentaryPlace(.commentaryPassage(
            moduleID: "NIC", reference: 43_001_001, endReference: 43_001_005,
            suffix: "a", unit: "prologue", anchor: "fig-map"
        )))
        XCTAssertEqual(link.commentaryPassage?.reference, 43_001_001)
        XCTAssertEqual(link.commentaryPassage?.endReference, 43_001_005)

        let front = try Self.link("lampbible://commentary?module=NIC&book=43&section=intro&anchor=author")
        XCTAssertEqual(front, .commentaryPlace(.commentaryFrontMatter(moduleID: "NIC", book: 43, sectionID: "intro", anchor: "author")))
        XCTAssertNil(front.commentaryPassage)
        XCTAssertNil(try Self.link("lampbible://verse/45005020").commentaryPassage)
    }

    func testDictionaryURLAndTargetCarryTheAnchorOnlyInsideADictionary() throws {
        let expected = ModuleTextLink.dictionaryPlace(.dictionaryEntry(moduleID: "sample", key: "alpha", anchor: "part"))
        XCTAssertEqual(try Self.link("lampbible://dictionary?module=sample&entry=alpha&anchor=part"), expected)
        let target = LampLinkTarget(kind: "dictionary", anchor: "part", entry: "alpha")
        let content = BookAnnotatedText(text: "See", annotations: [
            LampBookAnnotation(type: "link", start: 0, end: 3, data: .init(target: target))
        ])
        func url(in kind: String) -> URL? {
            BookTextStyler(footnoteNumbers: [:], fontSize: 17, moduleID: "sample", containingKind: kind)
                .text(content).runs.first?.link
        }
        XCTAssertEqual(ModuleTextLink(try XCTUnwrap(url(in: "dictionary"))), expected)
        XCTAssertNil(url(in: "book"))
    }

    /// A Lamp link that opens nothing from a module's text, or that doesn't
    /// read, is handled in the app: none goes to the system.
    func testALampLinkThatOpensNothingStaysInTheApp() throws {
        for string in [
            "lampbible://verse/notanumber",
            "lampbible://reference/nowhere",
            "lampbible://commentary?sv=43001001",
            "lampbible://book",
            "lampbible://reader",
            "lampbible://today",
            "lampbible://book-footnote/",
            "lampbible://nowhere-at-all",
        ] {
            XCTAssertEqual(try Self.link(string), .nothing, string)
        }
    }
}

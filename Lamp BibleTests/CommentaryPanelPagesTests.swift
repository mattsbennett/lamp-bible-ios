import XCTest
import LampCore
@testable import Lamp_Bible

/// The commentary panel's rows from core's pages: how they fold, and what is
/// named above each chapter's first row.
final class CommentaryPanelPagesTests: XCTestCase {
    // MARK: Hand-made pages

    private static let module = "M"

    /// A unit as the phone's database gives one to core: its id and parent
    /// named `<module>:<id>`, as `ModuleSyncManager.copyCommentaryUnits`
    /// writes them.
    private static func unit(
        _ id: String,
        parent: String? = nil,
        title: String? = nil,
        note: String? = nil,
        chapter: Int = 1,
        order: Int,
        hasChildren: Bool = false
    ) -> LampCommentaryUnit {
        LampCommentaryUnit(
            unitID: "\(module):\(id)",
            moduleID: module,
            moduleName: "Notes",
            bookNumber: 43,
            chapterNumber: chapter,
            startReference: 43_000_000 + chapter * 1_000 + 1,
            endReference: nil,
            unitType: note == nil ? "section" : "verse",
            level: 1,
            parentID: parent.map { "\(module):\($0)" },
            title: title,
            commentary: note,
            orderIndex: order,
            hasChildren: hasChildren
        )
    }

    private static func ancestor(_ id: String, parent: String? = nil, title: String, order: Int) -> LampCommentaryAncestor {
        LampCommentaryAncestor(
            unitID: "\(module):\(id)", moduleID: module, bookNumber: 43,
            parentID: parent.map { "\(module):\($0)" }, title: title, level: 1, orderIndex: order
        )
    }

    /// A stored row for every unit of `pages`.
    private static func bodies(_ pages: [LampCommentaryPage]) -> [String: CommentaryUnit] {
        var bodies: [String: CommentaryUnit] = [:]
        for unit in pages.flatMap(\.units) {
            bodies[unit.unitID] = CommentaryUnit(
                id: unit.unitID, moduleId: module, book: unit.bookNumber, chapter: unit.chapterNumber,
                sv: unit.startReference, unitType: .verse, title: unit.title, orderIndex: unit.orderIndex
            )
        }
        return bodies
    }

    private static func rows(_ pages: [LampCommentaryPage]) -> [CommentaryPanelRow] {
        CommentaryPanelPages.rows(pages: pages, bodies: bodies(pages), abbreviations: nil)
    }

    /// What a row draws: its title or note, and the trail above it.
    private static func drawn(_ rows: [CommentaryPanelRow]) -> [String] {
        rows.map { row in
            "\(row.unit.title ?? row.unit.commentary ?? "∅") \(row.outlineTrail)"
        }
    }

    /// Core's `lateVolume` (LampCommentaryReaderTests): a section on John
    /// 1:1 whose subsection, and the passage and note under it, start in
    /// chapter 2; a passage on 1:20 whose only note is on 2:10; a note on
    /// 1:22 after it.
    private static let lateChapterOne = LampCommentaryPage(units: [
        unit("word", title: "The Word made flesh", order: 0, hasChildren: true),
        unit("passage", title: "Passage on one", order: 4, hasChildren: true),
        unit("after", note: "A note after the passage.", order: 6),
    ])

    private static let lateChapterTwo = LampCommentaryPage(
        units: [
            unit("cana", parent: "word", title: "The wedding at Cana", chapter: 2, order: 1, hasChildren: true),
            unit("wine", parent: "cana", title: "Water into wine", chapter: 2, order: 2, hasChildren: true),
            unit("nowine", parent: "wine", note: "They have no wine.", chapter: 2, order: 3),
            unit("later", parent: "passage", note: "Filed a chapter later.", chapter: 2, order: 5),
        ],
        ancestors: [
            ancestor("word", title: "The Word made flesh", order: 0),
            ancestor("passage", title: "Passage on one", order: 4),
        ]
    )

    // MARK: Folding

    /// A chain of headings, each the next one's parent, folds into the note's
    /// row; two headings side by side don't, though both are title only.
    func testAChainFoldsAndSiblingsDoNot() {
        let chain = LampCommentaryPage(units: [
            Self.unit("outer", title: "Outer", order: 0, hasChildren: true),
            Self.unit("inner", parent: "outer", title: "Inner", order: 1, hasChildren: true),
            Self.unit("deepest", parent: "inner", title: "Deepest", order: 2, hasChildren: true),
            Self.unit("note", parent: "deepest", note: "A note.", order: 3),
        ])
        XCTAssertEqual(Self.drawn(Self.rows([chain])), [
            "Deepest [\"Outer\", \"Inner\"]",
            "A note. []",
        ])

        let siblings = LampCommentaryPage(units: [
            Self.unit("first", title: "First", order: 0),
            Self.unit("second", title: "Second", order: 1),
            Self.unit("note", note: "A note.", order: 2),
        ])
        XCTAssertEqual(Self.drawn(Self.rows([siblings])), [
            "First []",
            "Second []",
            "A note. []",
        ])
    }

    // MARK: Above a chapter

    /// The sections above a chapter are named once, above its first row.
    /// The note filed a chapter after its passage sits under it, but no row
    /// but the first is named above.
    func testAncestorsAreNamedOnceAboveTheFirstRow() {
        let rows = Self.rows([Self.lateChapterTwo])
        XCTAssertEqual(Self.drawn(rows), [
            "Water into wine [\"The Word made flesh\", \"The wedding at Cana\"]",
            "They have no wine. []",
            "Filed a chapter later. []",
        ])
        XCTAssertEqual(rows.map(\.index), [0, 1, 2])
        // What the outline would name above it, were it asked.
        let outline = LampCommentaryOutline(Self.lateChapterTwo)
        XCTAssertEqual(outline.sections(above: rows[2].unit), ["Passage on one"])
    }

    /// A first row with nothing folded into it still has the sections above
    /// it named.
    func testAFirstRowWithNoTrailGetsTheSectionsAboveIt() {
        let page = LampCommentaryPage(
            units: [Self.unit("note", parent: "section", note: "A note.", chapter: 2, order: 5)],
            ancestors: [Self.ancestor("section", title: "Section", order: 1)]
        )
        XCTAssertEqual(Self.drawn(Self.rows([page])), ["A note. [\"Section\"]"])
    }

    /// Over chapters 1–2, the section that is a row in chapter 1 isn't named
    /// again above chapter 2.
    func testARangeDoesNotNameASectionThatIsARow() {
        let rows = Self.rows([Self.lateChapterOne, Self.lateChapterTwo])
        XCTAssertEqual(Self.drawn(rows), [
            "The Word made flesh []",
            "Passage on one []",
            "A note after the passage. []",
            "Water into wine [\"The wedding at Cana\"]",
            "They have no wine. []",
            "Filed a chapter later. []",
        ])
        XCTAssertEqual(rows.map(\.index), Array(0..<6))
    }

    /// A range is folded at once: a heading ending one chapter folds into the
    /// next chapter's first row, which it is the parent of, rather than
    /// taking a row at the foot of its own chapter.
    func testAHeadingEndingAChapterFoldsIntoTheNext() {
        let one = LampCommentaryPage(units: [
            Self.unit("first", note: "A note.", order: 0),
            Self.unit("heading", title: "Across", order: 1, hasChildren: true),
        ])
        let two = LampCommentaryPage(units: [
            Self.unit("passage", parent: "heading", title: "Passage", chapter: 2, order: 2, hasChildren: true),
            Self.unit("note", parent: "passage", note: "Under it.", chapter: 2, order: 3),
        ])
        XCTAssertEqual(Self.drawn(Self.rows([one, two])), [
            "A note. []",
            "Passage [\"Across\"]",
            "Under it. []",
        ])
    }

    /// A unit with no stored row takes none, and the chapter's next row
    /// opens it, with the sections above it, the missing passage's title
    /// among them since nothing else draws it.
    func testAUnitWithNoBodyTakesNoRow() {
        var bodies = Self.bodies([Self.lateChapterTwo])
        bodies["\(Self.module):wine"] = nil
        let rows = CommentaryPanelPages.rows(pages: [Self.lateChapterTwo], bodies: bodies, abbreviations: nil)
        XCTAssertEqual(Self.drawn(rows), [
            "They have no wine. [\"The Word made flesh\", \"The wedding at Cana\", \"Water into wine\"]",
            "Filed a chapter later. []",
        ])
        XCTAssertEqual(rows.map(\.index), [0, 1])
        XCTAssertEqual(rows.map(\.body.id), rows.map(\.unit.unitID))
    }
}

import XCTest
import SwiftUI
import GRDB
import LampCore
import LampModuleKit
@testable import Lamp_Bible

/// The commentary panel's rows from core's pages: how they fold, what is
/// named above each chapter's first row, and what each row draws.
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

    private static func rows(_ pages: [LampCommentaryPage]) throws -> [CommentaryPanelRow] {
        try CommentaryPanelPages.rows(pages: pages, abbreviations: nil, fontSize: 17)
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
    func testAChainFoldsAndSiblingsDoNot() throws {
        let chain = LampCommentaryPage(units: [
            Self.unit("outer", title: "Outer", order: 0, hasChildren: true),
            Self.unit("inner", parent: "outer", title: "Inner", order: 1, hasChildren: true),
            Self.unit("deepest", parent: "inner", title: "Deepest", order: 2, hasChildren: true),
            Self.unit("note", parent: "deepest", note: "A note.", order: 3),
        ])
        XCTAssertEqual(Self.drawn(try Self.rows([chain])), [
            "Deepest [\"Outer\", \"Inner\"]",
            "A note. []",
        ])

        let siblings = LampCommentaryPage(units: [
            Self.unit("first", title: "First", order: 0),
            Self.unit("second", title: "Second", order: 1),
            Self.unit("note", note: "A note.", order: 2),
        ])
        XCTAssertEqual(Self.drawn(try Self.rows([siblings])), [
            "First []",
            "Second []",
            "A note. []",
        ])
    }

    // MARK: Above a chapter

    /// Each section the page starts inside is named once, above the first
    /// row under it: the note filed a chapter after its passage opens with
    /// the passage, which nothing else on the page names.
    func testAncestorsAreNamedOnceAboveTheFirstRowUnderThem() throws {
        let rows = try Self.rows([Self.lateChapterTwo])
        XCTAssertEqual(Self.drawn(rows), [
            "Water into wine [\"The Word made flesh\", \"The wedding at Cana\"]",
            "They have no wine. []",
            "Filed a chapter later. [\"Passage on one\"]",
        ])
        XCTAssertEqual(rows.map(\.index), [0, 1, 2])
    }

    /// A section above a chapter is named though a row of the range has its
    /// title: the two are told apart by unit, not by title.
    func testAnAncestorSharingARowsTitleIsStillNamed() throws {
        let one = LampCommentaryPage(units: [Self.unit("heading", title: "Introduction", order: 1)])
        let two = LampCommentaryPage(
            units: [Self.unit("note", parent: "intro", note: "A note.", chapter: 2, order: 2)],
            ancestors: [Self.ancestor("intro", title: "Introduction", order: 0)]
        )
        XCTAssertEqual(Self.drawn(try Self.rows([one, two])), [
            "Introduction []",
            "A note. [\"Introduction\"]",
        ])
    }

    /// A first row with nothing folded into it still has the sections above
    /// it named.
    func testAFirstRowWithNoTrailGetsTheSectionsAboveIt() throws {
        let page = LampCommentaryPage(
            units: [Self.unit("note", parent: "section", note: "A note.", chapter: 2, order: 5)],
            ancestors: [Self.ancestor("section", title: "Section", order: 1)]
        )
        XCTAssertEqual(Self.drawn(try Self.rows([page])), ["A note. [\"Section\"]"])
    }

    /// Over chapters 1–2, the section that is a row in chapter 1 isn't named
    /// again above chapter 2.
    func testARangeDoesNotNameASectionThatIsARow() throws {
        let rows = try Self.rows([Self.lateChapterOne, Self.lateChapterTwo])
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
    func testAHeadingEndingAChapterFoldsIntoTheNext() throws {
        let one = LampCommentaryPage(units: [
            Self.unit("first", note: "A note.", order: 0),
            Self.unit("heading", title: "Across", order: 1, hasChildren: true),
        ])
        let two = LampCommentaryPage(units: [
            Self.unit("passage", parent: "heading", title: "Passage", chapter: 2, order: 2, hasChildren: true),
            Self.unit("note", parent: "passage", note: "Under it.", chapter: 2, order: 3),
        ])
        XCTAssertEqual(Self.drawn(try Self.rows([one, two])), [
            "A note. []",
            "Passage [\"Across\"]",
            "Under it. []",
        ])
    }

    /// A rows pass the reader has moved on from stops rather than decode
    /// the rest of its range.
    func testACancelledRowsPassStops() async {
        let pages = [Self.lateChapterOne, Self.lateChapterTwo]
        let pass = Task { () throws -> [CommentaryPanelRow] in
            withUnsafeCurrentTask { $0?.cancel() }
            return try CommentaryPanelPages.rows(pages: pages, abbreviations: nil, fontSize: 17)
        }
        switch await pass.result {
        case .success: XCTFail("a cancelled pass went on to the end")
        case .failure(let error): XCTAssertTrue(error is CancellationError, "\(error)")
        }
    }

    // MARK: What a row draws

    /// Annotated text as a unit's column stores it, its words one reference
    /// to `sv`.
    private static func annotated(_ text: String, to sv: Int) -> String {
        #"{"text":"\#(text)","annotations":[{"type":"scripture","start":0,"end":\#(text.count),"data":{"sv":\#(sv)}}]}"#
    }

    /// A verse unit given only stored columns, as a page reads one.
    private static func stored(
        introduction: String? = nil,
        translation: String? = nil,
        commentary: String? = nil,
        footnotes: String? = nil,
        blocks: String? = nil,
        type: String = "verse",
        title: String? = nil,
        sv: Int = 43_001_003,
        ev: Int? = nil,
        suffix: String? = nil
    ) -> LampCommentaryUnit {
        LampCommentaryUnit(
            unitID: "\(module):v", moduleID: module, moduleName: "Notes", bookNumber: 43, chapterNumber: 1,
            startReference: sv, endReference: ev, unitType: type, level: 1, title: title, orderIndex: 0,
            suffix: suffix, introductionJSON: introduction, translationJSON: translation, commentaryJSON: commentary,
            footnotesJSON: footnotes, blocksJSON: blocks
        )
    }

    /// A part as the cell draws it: its column, words and the passage its
    /// reference points at.
    private static func described(_ parts: [CommentaryDrawnUnit.Part]) -> [String] {
        parts.map { part in
            switch part {
            case .text(let field, let text):
                "\(field) \(text.text) \(text.annotations?.first?.data?.sv ?? 0)"
            case .blocks(let document, _):
                "blocks \(document.blocks.compactMap(\.content?.text).joined(separator: " / "))"
            }
        }
    }

    /// A row draws its unit's own stored columns, in order, each with its
    /// links: not core's plain text, which has none.
    func testARowDrawsItsUnitsOwnColumns() throws {
        let unit = Self.stored(
            introduction: Self.annotated("Before.", to: 43_003_016),
            translation: Self.annotated("In the beginning.", to: 1_001_001),
            commentary: Self.annotated("See Romans.", to: 45_001_001)
        )
        let row = try XCTUnwrap(try Self.rows([LampCommentaryPage(units: [unit])]).first)
        XCTAssertEqual(Self.described(row.drawn.parts), [
            "introduction Before. 43003016",
            "translation In the beginning. 1001001",
            "commentary See Romans. 45001001",
        ])
        XCTAssertFalse(row.drawn.isSpacedAsHeading)
    }

    /// A column that doesn't decode is no part, from core's unit or the
    /// stored row; a unit with nothing else is spaced as a heading.
    func testAColumnThatDoesNotDecodeIsNoPart() throws {
        let mixed = Self.stored(introduction: Self.annotated("Before.", to: 43_003_016), commentary: "not annotated text")
        XCTAssertEqual(Self.described(CommentaryDrawnUnit(mixed, fontSize: 17).parts), ["introduction Before. 43003016"])

        let broken = CommentaryDrawnUnit(Self.stored(commentary: "{\"words\": 1}"), fontSize: 17)
        XCTAssertTrue(broken.parts.isEmpty)
        XCTAssertTrue(broken.isSpacedAsHeading)

        var row = CommentaryUnit(moduleId: Self.module, book: 43, sv: 43_001_003, unitType: .verse)
        row.commentaryJson = "not annotated text"
        XCTAssertTrue(CommentaryDrawnUnit(row).isSpacedAsHeading)
    }

    /// A verse's label from core's unit is the one its stored row gives.
    func testTheVerseLabelFromCoresUnitIsTheStoredRows() {
        let cases: [(ev: Int?, suffix: String?, label: String)] = [
            (nil, nil, "v. 3"), (nil, "a", "v. 3a"), (43_001_005, nil, "vv. 3–5"), (43_001_003, nil, "v. 3"),
        ]
        for (ev, suffix, label) in cases {
            let core = CommentaryDrawnUnit(Self.stored(ev: ev, suffix: suffix), fontSize: 17)
            let row = CommentaryDrawnUnit(CommentaryUnit(
                moduleId: Self.module, book: 43, sv: 43_001_003, ev: ev, unitType: .verse, suffix: suffix
            ))
            XCTAssertEqual(core.label, label)
            XCTAssertEqual(row.label, label)
        }
    }

    /// Every untitled unit is labelled by its verses, a pericope as a verse
    /// is, and a range into the next chapter names both chapters: core's
    /// label (`LampCommentaryUnit.verseLabel`), which the phone's own rule
    /// gave a verse only, by its verse numbers alone. A title still wins.
    func testAnyUntitledUnitIsLabelledByCoresRule() {
        let pericope = CommentaryDrawnUnit(Self.stored(type: "pericope", ev: 43_001_005), fontSize: 17)
        XCTAssertEqual(pericope.label, "vv. 3–5")
        let across = CommentaryDrawnUnit(Self.stored(sv: 13_021_001, ev: 13_022_001), fontSize: 17)
        XCTAssertEqual(across.label, "vv. 21:1–22:1")
        let titled = CommentaryDrawnUnit(Self.stored(type: "pericope", title: "The Word", ev: 43_001_005), fontSize: 17)
        XCTAssertEqual(titled.label, "The Word")
    }

    // MARK: Blocks

    private static let noteBlocks = #"[{"type":"paragraph","content":{"text":"The Word was God.","footnote_refs":[{"id":"n7","offset":17}]}}]"#
    private static let twoNotes = #"[{"id":"n3","content":{"text":"Earlier."}},{"id":"n7","content":{"text":"Later."}}]"#

    /// A unit's blocks stand where their copy is stored, drawn once, by the
    /// book reader's views: not as the copy too, or the note reads twice.
    /// The other columns draw as stored.
    func testAUnitsBlocksDrawInPlaceOfTheirCopy() {
        let unit = Self.stored(
            translation: Self.annotated("In the beginning.", to: 1_001_001),
            commentary: #"{"text":"The Word was God."}"#,
            blocks: Self.noteBlocks
        )
        XCTAssertEqual(Self.described(CommentaryDrawnUnit(unit, fontSize: 17).parts), [
            "translation In the beginning. 1001001",
            "blocks The Word was God.",
        ])
    }

    /// A section's blocks stand in its introduction, where an older reader
    /// shows a section.
    func testASectionsBlocksStandInItsIntroduction() {
        let unit = Self.stored(introduction: #"{"text":"The Word was God."}"#, blocks: Self.noteBlocks, type: "section")
        XCTAssertEqual(Self.described(CommentaryDrawnUnit(unit, fontSize: 17).parts), ["blocks The Word was God."])
    }

    /// Blocks that draw nothing leave the copy to be drawn.
    func testBlocksThatDrawNothingLeaveTheirCopy() {
        let unit = Self.stored(
            commentary: Self.annotated("The copy.", to: 45_001_001),
            blocks: #"[{"type":"paragraph","content":{"text":""}}]"#
        )
        XCTAssertEqual(Self.described(CommentaryDrawnUnit(unit, fontSize: 17).parts), ["commentary The copy. 45001001"])
    }

    /// A unit's blocks are set as a commentary's, at the panel's size, with
    /// each marker numbered as core numbers the unit's notes, and styled
    /// ahead, in the read.
    func testAUnitsBlocksAreSetAsACommentarysWithItsNotesNumbers() throws {
        let unit = Self.stored(footnotes: Self.twoNotes, blocks: Self.noteBlocks)
        guard case .blocks(let document, _)? = CommentaryDrawnUnit(unit, fontSize: 12).parts.first else {
            return XCTFail("no blocks")
        }
        XCTAssertEqual(document.styler.containingKind, "commentary")
        XCTAssertEqual(document.styler.moduleID, Self.module)
        XCTAssertEqual(document.fontSize, 12)
        let content = try XCTUnwrap(document.blocks.first?.content)
        XCTAssertTrue(document.isStyledAhead(content))
        XCTAssertEqual(String(document.text(for: content).characters), "The Word was God.[2]")
    }

    /// The passages a unit's blocks cite are gathered in the read, in the
    /// order drawn, each on the words it is drawn on: the panel's previews
    /// step through them, as they did through the copy's references. A link
    /// to a verse is one; one naming its translation opens on its own.
    func testABlocksCitationsAreGatheredInTheOrderDrawn() {
        let blocks = #"""
        [{"type":"paragraph","content":{"text":"See Rom. 1:16 and Gen. 1:1.","annotations":[
           {"type":"scripture","start":4,"end":13,"data":{"sv":45001016}},
           {"type":"scripture","start":18,"end":26,"data":{"sv":1001001}}]}},
         {"type":"list","items":[{"content":{"text":"Also John 1:1-3.","annotations":[
           {"type":"scripture","start":5,"end":15,"data":{"sv":43001001,"ev":43001003}}]}}]},
         {"type":"paragraph","content":{"text":"Then Ps. 23 here and Ps. 1 there.","annotations":[
           {"type":"link","start":5,"end":11,"data":{"url":"lampbible://verse/19023001"}},
           {"type":"link","start":21,"end":26,"data":{"url":"lampbible://verse/19001001?translation=KJV"}}]}}]
        """#
        let unit = Self.stored(commentary: #"{"text":"copy"}"#, blocks: blocks)
        guard case .blocks(_, let citations)? = CommentaryDrawnUnit(unit, fontSize: 17).parts.first else {
            return XCTFail("no blocks")
        }
        XCTAssertEqual(citations, [
            CommentaryBlockCitation(reference: 45_001_016, endReference: nil, text: "Rom. 1:16"),
            CommentaryBlockCitation(reference: 1_001_001, endReference: nil, text: "Gen. 1:1"),
            CommentaryBlockCitation(reference: 43_001_001, endReference: 43_001_003, text: "John 1:1-3"),
            CommentaryBlockCitation(reference: 19_023_001, endReference: nil, text: "Ps. 23"),
        ])
    }
}

/// The panel's read: core's pages of a commentary installed here, whose
/// units carry their stored columns, from the user's database and the
/// bundled one.
final class CommentaryPanelReadTests: XCTestCase {
    private var manager: ModuleSyncManager!
    private var store: ModuleDatabase { manager.database }
    private var installed: [String] = []

    override func setUp() async throws {
        manager = ModuleSyncManager(database: try await UserModulesFixture.claimed(in: self))
    }

    override func tearDown() {
        for id in installed { CommentaryPictureFixture.removeDecoys(for: id) }
        installed = []
        manager = nil
        super.tearDown()
    }

    /// Core's `lateVolume` (LampCommentaryReaderTests), as a 2.3 volume of
    /// John: a section on 1:1 whose subsection, and the passage and note
    /// under it, start in chapter 2; a passage on 1:20 whose only note is
    /// on 2:10; a note on 1:22 after it.
    ///
    /// With `blocks`, the note on 1:22 is stored as blocks, and the compiler
    /// keeps their copy in its commentary column for an older reader. With
    /// `pictures`, those blocks go on to the fixture's figure and picture,
    /// and the volume lists its media; so does the note on 2:3, so two units
    /// name the book's pictures.
    private static func lateVolume(id: String, seriesFull: String, blocks: Bool = false, pictures: Bool = false) -> String {
        let pictured = pictures ? ",\(CommentaryPictureFixture.figure("plate-after")),\(CommentaryPictureFixture.absentImage)" : ""
        let after = blocks || pictures
            ? #""blocks":[{"type":"paragraph","content":{"text":"A note after the passage."}}\#(pictured)]"#
            : #""commentary":{"text":"A note after the passage."}"#
        let noWine = pictures
            ? #""blocks":[{"type":"paragraph","content":{"text":"They have no wine."}},\#(CommentaryPictureFixture.figure("plate-wine"))]"#
            : #""commentary":{"text":"They have no wine."}"#
        let media = pictures ? #""media":\#(CommentaryPictureFixture.mediaJSON),"# : ""
        return #"""
        {"meta":{"schemaVersion":"2.3","id":"\#(id)","type":"commentary","seriesAbbrev":"LATE","seriesFull":"\#(seriesFull)","title":"John"},
         "book":"John","bookNumber":43,\#(media)
         "chapters":[{"chapter":1,
           "sections":[{"title":"The Word made flesh","sv":43001001,
             "subsections":[{"title":"The wedding at Cana","sv":43002001,
               "pericopae":[{"title":"Water into wine","sv":43002001,
                 "verses":[{"sv":43002003,\#(noWine)}]}]}]}],
           "pericopae":[{"title":"Passage on one","sv":43001020,
             "verses":[{"sv":43002010,"commentary":{"text":"Filed a chapter later."}}]}],
           "verses":[{"sv":43001022,\#(after)}]}]}
        """#
    }

    /// Installs the volume as itself, or in a series file; gives the series
    /// name it's read by.
    private func installLateVolume(id: String, series: Bool, blocks: Bool = false, pictures: Bool = false) async throws -> String {
        let seriesFull = "Late Notes \(id)"
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        let volumes = folder.appendingPathComponent("volumes", isDirectory: true)
        try FileManager.default.createDirectory(at: volumes, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let compiled = folder.appendingPathComponent("\(id).lamp")
        if series {
            let manifest = #"""
                {"meta": {"schemaVersion": "1.0", "id": "\#(id)", "type": "commentary-series", "name": "\#(seriesFull)", "abbreviation": "LATE"},
                 "volumes": [{"id": "\#(id)_John", "book": "John", "bookNumber": 43, "title": "John"}]}
                """#
            try Data(manifest.utf8).write(to: folder.appendingPathComponent("series.json"))
            try Data(Self.lateVolume(id: "\(id)_John", seriesFull: seriesFull, blocks: blocks, pictures: pictures).utf8)
                .write(to: volumes.appendingPathComponent("\(id)_John.json"))
            _ = try LampModuleCompiler().compileSeries(
                seriesURL: folder.appendingPathComponent("series.json"), volumesDirectory: volumes, destinationURL: compiled
            )
        } else {
            _ = try LampModuleCompiler().compile(
                data: Data(Self.lateVolume(id: id, seriesFull: seriesFull, blocks: blocks, pictures: pictures).utf8),
                sourceFilename: "\(id).json", destinationURL: compiled
            )
        }
        installed.append(id)
        try await manager.takeIn(Data(contentsOf: compiled), id: id, type: .commentary)
        return seriesFull
    }

    /// The units a chapter held by the query the panel read before core did,
    /// frozen here. A series file names no module in its rows: nil there.
    private static func frozenChapter(module: String?, book: Int, chapter: Int, in db: Database) throws -> [String] {
        try String.fetchAll(db, sql: """
            SELECT id FROM commentary_units
            WHERE \(module == nil ? "" : "module_id = ? AND ")book = ? AND chapter = ? ORDER BY order_index
            """, arguments: StatementArguments(module.map { [$0] } ?? []) + [book, chapter])
    }

    /// Chapter 2 of the installed volume, as a volume and in a series file:
    /// core's units in order with the sections above them, and the chapters'
    /// units the ones the panel's old query gives in the file.
    func testAnInstalledVolumeGivesCoresPages() async throws {
        let suffix = UUID().uuidString.prefix(6).uppercased()
        for (id, series) in [("LATEV\(suffix)", false), ("LATES\(suffix)", true)] {
            let seriesFull = try await installLateVolume(id: id, series: series)
            let content = try XCTUnwrap(
                try store.commentaries.commentaryPanelPages(seriesFull: seriesFull, bookNumber: 43, chapters: .numbered(2...2)), id
            )
            XCTAssertEqual(content.book.moduleId, id)
            let page = try XCTUnwrap(content.pages.first, id)
            XCTAssertEqual(content.pages.count, 1)
            XCTAssertEqual(page.units.map(\.title), ["The wedding at Cana", "Water into wine", nil, nil], id)
            XCTAssertEqual(page.units.map(\.commentary), [nil, nil, "They have no wine.", "Filed a chapter later."], id)
            XCTAssertEqual(page.ancestors.map(\.title), ["The Word made flesh", "Passage on one"], id)
            // A unit of the panel's, asked for by itself: a series' under the
            // module's name, which the panel's own ids leave out.
            for unit in page.units {
                XCTAssertEqual(unit.moduleID, id)
                let alone = try XCTUnwrap(
                    try store.commentaries.getCommentaryUnit(moduleId: id, id: series ? unit.id : unit.unitID), unit.unitID
                )
                XCTAssertEqual(alone.title, unit.title, id)
                XCTAssertEqual(alone.sv, unit.startReference, id)
                XCTAssertEqual(alone.orderIndex, unit.orderIndex, id)
            }

            let range = try XCTUnwrap(
                try store.commentaries.commentaryPanelPages(seriesFull: seriesFull, bookNumber: 43, chapters: .numbered(1...2))
            )
            try store.phone.read(moduleID: id, kind: .commentary) { db in
                for (chapter, page) in zip(1...2, range.pages) {
                    XCTAssertEqual(
                        page.units.map(\.unitID),
                        try Self.frozenChapter(module: series ? nil : id, book: 43, chapter: chapter, in: db),
                        "\(id) chapter \(chapter)"
                    )
                }
            }
            let rows = try CommentaryPanelPages.rows(pages: range.pages, abbreviations: nil, fontSize: 17)
            XCTAssertEqual(rows.map { $0.unit.title ?? $0.unit.commentary ?? "" }, [
                "The Word made flesh", "Passage on one", "A note after the passage.",
                "Water into wine", "They have no wine.", "Filed a chapter later.",
            ], id)
            XCTAssertEqual(rows.count > 3 ? rows[3].outlineTrail : nil, ["The wedding at Cana"], id)
        }
    }

    /// A read the reader has moved on from stops rather than reading the
    /// rest of its range while holding the database's queue.
    func testACancelledReadStops() async throws {
        let id = "LATEC\(UUID().uuidString.prefix(6).uppercased())"
        let seriesFull = try await installLateVolume(id: id, series: false)
        let store = self.store
        let read = Task { () throws -> CommentaryPanelContent? in
            withUnsafeCurrentTask { $0?.cancel() }
            return try store.phone.read(moduleID: id, kind: .commentary) { db in
                try CommentaryRows.book(moduleID: id, bookNumber: 43, in: db).map {
                    try CommentaryPanelPages.load(in: db, book: $0, series: seriesFull, chapters: 1...2)
                }
            }
        }
        switch await read.result {
        case .success: XCTFail("a cancelled read went on to the end")
        case .failure(let error): XCTAssertTrue(error is CancellationError, "\(error)")
        }
    }

    /// The statements `body` makes in `db`, with their arguments.
    private static func statements(in db: Database, _ body: () throws -> Void) rethrows -> [String] {
        var made: [String] = []
        db.trace { made.append($0.expandedDescription) }
        defer { db.trace() }
        try body()
        return made
    }

    /// The panel's read of chapters 1–2 makes core's statements for their
    /// pages and no others, as a volume and in a series file: the units
    /// carry what the cell draws, so nothing reads `commentary_units` again.
    /// The book's pictures, which two units name, are read once for the
    /// range: core's media list.
    func testThePanelsReadMakesCoresStatementsAndNoOthers() async throws {
        let suffix = UUID().uuidString.prefix(6).uppercased()
        for (id, series) in [("LATEQ\(suffix)", false), ("LATER\(suffix)", true)] {
            let seriesFull = try await installLateVolume(id: id, series: series, pictures: true)
            let folders = ModuleMediaStorage(database: store).commentaryFolders(for: id, among: [id])
            try store.phone.read(moduleID: id, kind: .commentary) { db in
                let book = try XCTUnwrap(try CommentaryRows.book(moduleID: id, bookNumber: 43, in: db), id)
                let module = LampCommentaryReader.Module(id: book.moduleId, name: book.seriesFull ?? seriesFull, abbreviation: book.seriesAbbrev)
                func pages() throws {
                    for chapter in 1...2 {
                        _ = try LampCommentaryReader.page(
                            in: db, module: module, bookNumber: 43, chapterNumber: chapter,
                            reference: nil, includingEarlierPassages: false
                        )
                    }
                    _ = try LampCommentaryReader.media(in: db, module: module, bookNumber: 43)
                }
                // Once untraced, so neither traced read pays for a cache the
                // other filled.
                try pages()
                let panel = try Self.statements(in: db) {
                    _ = try CommentaryPanelPages.load(
                        in: db, book: book, series: seriesFull, chapters: .numbered(1...2), folders: folders
                    )
                }
                let core = try Self.statements(in: db, pages)
                XCTAssertFalse(core.isEmpty, id)
                XCTAssertEqual(panel, core, id)
            }
        }
    }

    /// A database of several commentaries tells a module's picture folders
    /// from those of the others it holds.
    func testPicturesInADatabaseOfSeveralAreToldFromTheOthers() async throws {
        let id = "LATEM\(UUID().uuidString.prefix(6).uppercased())"
        _ = try await installLateVolume(id: id, series: false, pictures: true)
        let stored = try store.phone.read(moduleID: id, kind: .commentary) {
            try XCTUnwrap(try String.fetchOne($0, sql: "SELECT media_json FROM commentary_books"))
        }
        try await DatabaseQueue().write { db in
            try db.execute(sql: """
                CREATE TABLE modules(id, type);
                CREATE TABLE commentary_books(module_id, book_number, media_json);
                """)
            for (module, type) in [(id, "commentary"), ("other", "commentary"), (id.lowercased(), "dictionary")] {
                try db.execute(sql: "INSERT INTO modules VALUES (?, ?)", arguments: [module, type])
            }
            try db.execute(sql: "INSERT INTO commentary_books VALUES (?, 43, ?)", arguments: [id, stored])
            var media = CommentaryMedia.none
            let made = try Self.statements(in: db) {
                media = try CommentaryMedia.read(in: db, module: .init(id: id, name: id), bookNumber: 43)
            }
            XCTAssertFalse(media.byID.isEmpty)
            XCTAssertEqual(media.folders?.read.isEmpty, false)
            XCTAssertEqual(made.last, "SELECT id FROM modules WHERE type = 'commentary'")
            // Another commentary whose folder would have the same name.
            try db.execute(sql: "UPDATE modules SET type = 'commentary' WHERE id = ?", arguments: [id.lowercased()])
            media = try CommentaryMedia.read(in: db, module: .init(id: id, name: id), bookNumber: 43)
            XCTAssertFalse(media.byID.isEmpty)
            XCTAssertEqual(media.folders?.read, [])
        }
    }

    /// Each stored column of an installed volume's rows, by id, frozen here.
    private static func storedColumns(in db: Database) throws -> [String: [String?]] {
        var columns: [String: [String?]] = [:]
        for row in try Row.fetchAll(db, sql: """
            SELECT id, introduction_json, translation_json, commentary_json, footnotes_json, blocks_json, suffix
            FROM commentary_units
            """) {
            columns[row["id"]] = [
                row["introduction_json"], row["translation_json"], row["commentary_json"],
                row["footnotes_json"], row["blocks_json"], row["suffix"],
            ]
        }
        return columns
    }

    /// An installed volume's units, read by the panel, carry every column
    /// stored for them. The note given blocks has them, and the panel draws
    /// them in place of its copy.
    func testAnInstalledVolumesUnitsCarryEveryStoredColumn() async throws {
        let suffix = UUID().uuidString.prefix(6).uppercased()
        for (id, series) in [("LATEB\(suffix)", false), ("LATET\(suffix)", true)] {
            let seriesFull = try await installLateVolume(id: id, series: series, blocks: true)
            let content = try XCTUnwrap(
                try store.commentaries.commentaryPanelPages(seriesFull: seriesFull, bookNumber: 43, chapters: .numbered(1...2)), id
            )
            let stored = try store.phone.read(moduleID: id, kind: .commentary) { try Self.storedColumns(in: $0) }
            let units = content.pages.flatMap(\.units)
            XCTAssertEqual(units.count, stored.count, id)
            for unit in units {
                XCTAssertEqual(
                    [unit.introductionJSON, unit.translationJSON, unit.commentaryJSON, unit.footnotesJSON, unit.blocksJSON, unit.suffix],
                    stored[unit.unitID], "\(id) \(unit.unitID)"
                )
            }

            let rows = try CommentaryPanelPages.rows(pages: content.pages, abbreviations: nil, fontSize: 17)
            let after = try XCTUnwrap(rows.first { $0.unit.startReference == 43_001_022 }, id)
            XCTAssertNotNil(after.unit.blocksJSON, id)
            XCTAssertEqual(Self.described(after.drawn.parts), ["blocks A note after the passage."], id)
        }
    }

    // MARK: Pictures

    /// A unit's blocks get the book's pictures, read with the rows, by media
    /// id: each found in the commentary's own folder, never where a book of
    /// the same id keeps its pictures. One not in that folder is still
    /// named, and found nowhere, so it draws as the book reader draws a
    /// picture not here: "Failed to load image". As a volume and in a series
    /// file, whose pictures are the series'.
    func testAUnitsPicturesAreFoundInTheCommentarysOwnFolder() async throws {
        let suffix = UUID().uuidString.prefix(6).uppercased()
        for (id, series) in [("LATEP\(suffix)", false), ("LATEU\(suffix)", true)] {
            let seriesFull = try await installLateVolume(id: id, series: series, pictures: true)
            let plate = try CommentaryPictureFixture.keep(for: id, in: store)
            let content = try XCTUnwrap(
                try store.commentaries.commentaryPanelPages(seriesFull: seriesFull, bookNumber: 43, chapters: .numbered(1...2)), id
            )
            let rows = try CommentaryPanelPages.rows(content, fontSize: 17)
            let after = try XCTUnwrap(rows.first { $0.unit.startReference == 43_001_022 }, id).drawn
            XCTAssertEqual(Set(after.media.byID.keys), ["plate", "absent"], id)
            XCTAssertEqual(after.media.byID["plate"]?.filename, "plate.png", id)
            XCTAssertEqual(after.media.byID["plate"]?.width, 40, id)

            let found = try XCTUnwrap(
                after.media.lookup.url(for: try XCTUnwrap(after.media.byID["plate"]), moduleId: id), id
            )
            XCTAssertEqual(found.standardizedFileURL.path, plate.standardizedFileURL.path, id)
            XCTAssertTrue(found.path.hasSuffix("/CommentaryMediaCache/\(id)/plate.png"), found.path)

            // Kept only where a book of this id keeps its pictures.
            let absent = try XCTUnwrap(after.media.byID["absent"], id)
            XCTAssertNotNil(ModuleMediaLookup.book.url(for: absent, moduleId: id), "the decoy is there for a book")
            XCTAssertNil(after.media.lookup.url(for: absent, moduleId: id), id)

            // The other unit naming them shares the one read.
            let noWine = try XCTUnwrap(rows.first { $0.unit.startReference == 43_002_003 }, id).drawn
            XCTAssertEqual(Set(noWine.media.byID.keys), ["plate", "absent"], id)
        }
    }

    /// A picture kept under another spelling of its name, an old `Plate.png`
    /// where the commentary now names `plate.png`, is not taken for it,
    /// though a volume that ignores case finds it by that name: drawn as one
    /// not here, as sync won't install the new one beside it.
    func testAPictureKeptUnderAnotherSpellingIsNotFound() async throws {
        let id = "LATEC\(UUID().uuidString.prefix(6).uppercased())"
        let seriesFull = try await installLateVolume(id: id, series: false, pictures: true)
        let plate = try CommentaryPictureFixture.keep(for: id, in: store)
        let other = plate.deletingLastPathComponent().appendingPathComponent("Plate.png")
        try FileManager.default.moveItem(at: plate, to: other)
        let content = try XCTUnwrap(
            try store.commentaries.commentaryPanelPages(seriesFull: seriesFull, bookNumber: 43, chapters: .numbered(1...1))
        )
        let after = try XCTUnwrap(try CommentaryPanelPages.rows(content, fontSize: 17).first { $0.unit.startReference == 43_001_022 }).drawn
        let named = try XCTUnwrap(after.media.byID["plate"])
        // A volume that ignores case, whatever the simulator's does.
        let folding = CaseFoldingFileManager()
        XCTAssertTrue(folding.fileExists(atPath: plate.path), "the stand-in finds Plate.png as plate.png")
        XCTAssertNil(after.media.lookup.url(for: named, moduleId: id, fileManager: folding))
        // Its own spelling is still found there.
        try FileManager.default.moveItem(at: other, to: plate)
        XCTAssertEqual(
            after.media.lookup.url(for: named, moduleId: id, fileManager: folding)?.standardizedFileURL.path,
            plate.standardizedFileURL.path
        )
    }

    /// The cell draws a unit's picture from the commentary's own folder, and
    /// not the book cache's picture of the same name.
    @MainActor
    func testTheCellDrawsAUnitsPictureFromTheCommentarysFolder() async throws {
        let id = "LATEW\(UUID().uuidString.prefix(6).uppercased())"
        let seriesFull = try await installLateVolume(id: id, series: false, pictures: true)
        try CommentaryPictureFixture.keep(for: id, in: store)
        let request = CommentaryPanelRequest(series: seriesFull, book: 43, chapters: .numbered(1...1), fontSize: 17)
        let read = await ToolPanelView.readCommentaryRows(request, bundled: .shared, user: store)
        let after = try XCTUnwrap(read?.1.first { $0.unit.startReference == 43_001_022 }).drawn
        let drawn = await CommentaryPictureFixture.colours(
            CommentaryUnitView(unit: after, blockStyle: .tool(.current))
        )
        XCTAssertTrue(drawn.plate, "the commentary's picture is drawn")
        XCTAssertFalse(drawn.decoy, "no book's picture is drawn")
    }

    /// A part as the cell draws it: its column and words.
    private static func described(_ parts: [CommentaryDrawnUnit.Part]) -> [String] {
        parts.map { part in
            switch part {
            case .text(let field, let text): "\(field) \(text.text)"
            case .blocks(let document, _): "blocks \(document.blocks.compactMap(\.content?.text).joined(separator: " / "))"
            }
        }
    }

    /// A series this database lacks, or a book its series lacks, gives none.
    func testASeriesWithoutTheBookGivesNone() async throws {
        let id = "LATEN\(UUID().uuidString.prefix(6).uppercased())"
        let seriesFull = try await installLateVolume(id: id, series: false)
        XCTAssertNotNil(try store.commentaries.commentaryPanelPages(seriesFull: seriesFull, bookNumber: 43, chapters: .numbered(1...1)))
        XCTAssertNil(try store.commentaries.commentaryPanelPages(seriesFull: seriesFull, bookNumber: 1, chapters: .numbered(1...1)))
        XCTAssertNil(try store.commentaries.commentaryPanelPages(seriesFull: "No such \(id)", bookNumber: 43, chapters: .numbered(1...1)))
    }

    /// Each bundled series: a chapter's units are the ones the old query
    /// gave, and each row draws a part or a title. Nothing in them has a
    /// parent, so nothing stands above and nothing folds.
    func testEachBundledSeriesGivesItsChapter() throws {
        let bundled = BundledModuleDatabase.shared
        let names = try bundled.getBundledCommentarySeriesNames()
        guard !names.isEmpty else { throw XCTSkip("The bundle holds no commentary series") }
        for name in names {
            let found = try bundled.read { db -> (CommentaryBook, Int)? in
                for number in 1...66 {
                    guard let book = try BundledModuleDatabase.commentaryBook(seriesFull: name, bookNumber: number, in: db),
                          let chapter = try Int.fetchOne(db, sql: """
                              SELECT chapter FROM commentary_units
                              WHERE module_id = ? AND book = ? AND chapter IS NOT NULL ORDER BY order_index LIMIT 1
                              """, arguments: [book.moduleId, number])
                    else { continue }
                    return (book, chapter)
                }
                return nil
            }
            let (book, chapter) = try XCTUnwrap(found, "\(name) has no chapter")
            let content = try XCTUnwrap(
                try bundled.commentaryPanelPages(seriesFull: name, bookNumber: book.bookNumber, chapters: chapter...chapter), name
            )
            XCTAssertEqual(content.book.moduleId, book.moduleId)
            let page = try XCTUnwrap(content.pages.first)
            XCTAssertFalse(page.units.isEmpty, name)
            let frozen = try bundled.read { db in
                try Self.frozenChapter(module: book.moduleId, book: book.bookNumber, chapter: chapter, in: db)
            }
            XCTAssertEqual(page.units.map(\.unitID), frozen, name)
            XCTAssertEqual(page.ancestors.count, 0, name)
            let rows = try CommentaryPanelPages.rows(pages: content.pages, abbreviations: nil, fontSize: 17)
            XCTAssertEqual(rows.count, page.units.count, name)
            for row in rows {
                XCTAssertTrue(
                    !row.drawn.parts.isEmpty || !(row.drawn.title ?? "").isEmpty,
                    "\(name) \(row.unit.unitID) draws nothing"
                )
            }
        }
    }
}

/// How long the panel's read of NIC Romans 1–2 takes in the test host, for
/// the points measured in Documentation/CommentaryPanelCorePagesPlan.md.
/// Asserts no timing: it writes one line to `lamp-commentary-panel-timing.txt`
/// in the host's temporary directory, since a simulator test's output does not
/// reach xcodebuild (as `ImportIndexMeasurementTests` does). Skipped where
/// the modules checkout is not beside this one.
final class CommentaryPanelTimingTests: XCTestCase {
    private var manager: ModuleSyncManager!

    override func setUpWithError() throws {
        manager = ModuleSyncManager(database: try UserModulesFixture.empty(in: self))
    }

    override func tearDown() {
        manager = nil
        super.tearDown()
    }

    private static let source = URL(fileURLWithPath: "\(#filePath)")
        .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        .appendingPathComponent("lamp-bible-modules/modules_db/commentaries/NICNT/NIC_Rom.lamp")

    /// NIC Romans as a module of its own id. The file names its module
    /// inside (`module_format`, and every book and unit row, whose ids it
    /// prefixes), and the importer takes a file only under the id it names,
    /// so a renamed copy alone is refused: the copy is rewritten to `id`.
    private func installRomans(as id: String) async throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let sqlite = folder.appendingPathComponent("romans.db")
        try LampZlib.decompress(Data(contentsOf: Self.source), to: sqlite)
        try Self.rename(sqlite, to: id)
        let compiled = folder.appendingPathComponent("\(id).lamp")
        try LampZlib.compress(fileAt: sqlite, to: compiled)
        try UserModulesFixture.keep(Data(contentsOf: compiled), id: id, type: .commentary, in: manager.database)
    }

    private static func rename(_ sqlite: URL, to id: String) throws {
        let queue = try DatabaseQueue(path: sqlite.path)
        try queue.write { db in
            let old = "NIC_Rom"
            for (table, column) in [("module_format", "module_id"), ("commentary_books", "module_id"), ("commentary_units", "module_id")] {
                try db.execute(sql: "UPDATE \(table) SET \(column) = ? WHERE \(column) = ?", arguments: [id, old])
            }
            for (table, column) in [("commentary_books", "id"), ("commentary_units", "id"), ("commentary_units", "parent_id")] {
                try db.execute(sql: """
                    UPDATE \(table) SET \(column) = ? || substr(\(column), ?) WHERE substr(\(column), 1, ?) = ?
                    """, arguments: [id, old.count + 1, old.count + 1, "\(old):"])
            }
        }
        try queue.close()
    }

    private static func timed<T>(_ body: () throws -> T) rethrows -> (T, Double) {
        let started = ContinuousClock.now
        let value = try body()
        let elapsed = ContinuousClock.now - started
        return (value, Double(elapsed.components.seconds) * 1_000 + Double(elapsed.components.attoseconds) / 1e15)
    }

    private static func summary(_ name: String, cold: Double, warm: [Double]) -> String {
        let sorted = warm.sorted()
        let median = sorted.count % 2 == 1
            ? sorted[sorted.count / 2]
            : (sorted[sorted.count / 2 - 1] + sorted[sorted.count / 2]) / 2
        return "\(name) cold=\(String(format: "%.1f", cold))ms median=\(String(format: "%.1f", median))ms min=\(String(format: "%.1f", sorted.first ?? 0))ms"
    }

    func testTimesThePanelsReadOfRomansOneAndTwo() async throws {
        guard FileManager.default.fileExists(atPath: Self.source.path) else {
            throw XCTSkip("No NIC Romans at \(Self.source.path)")
        }

        let id = "NICTIME\(UUID().uuidString.prefix(6).uppercased())"
        try await installRomans(as: id)
        let database = manager.database
        let book = try XCTUnwrap(try database.read { db in
            try CommentaryBook.filter(Column("module_id") == id).filter(Column("book_number") == 45).fetchOne(db)
        })
        let series = book.seriesFull ?? id

        func load() throws -> CommentaryPanelContent {
            try database.read { db in
                try CommentaryPanelPages.load(in: db, book: book, series: series, chapters: 1...2)
            }
        }
        func rows(_ content: CommentaryPanelContent) throws -> [CommentaryPanelRow] {
            try CommentaryPanelPages.rows(pages: content.pages, abbreviations: content.book.abbreviations, fontSize: 17)
        }

        let (content, coldLoad) = try Self.timed(load)
        let (drawn, coldRows) = try Self.timed { try rows(content) }
        var warmLoads: [Double] = []
        var warmRows: [Double] = []
        for _ in 0..<20 {
            let (again, loaded) = try Self.timed(load)
            warmLoads.append(loaded)
            warmRows.append(try Self.timed { try rows(again) }.1)
        }
        let units = content.pages.reduce(0) { $0 + $1.units.count }
        XCTAssertGreaterThan(drawn.count, 100, "Romans 1–2 drew \(drawn.count) rows")

        let line = "PANEL NIC Romans 1-2 units=\(units) rows=\(drawn.count) "
            + Self.summary("load", cold: coldLoad, warm: warmLoads) + " "
            + Self.summary("rows", cold: coldRows, warm: warmRows)
        print(line)
        let file = FileManager.default.temporaryDirectory.appendingPathComponent("lamp-commentary-panel-timing.txt")
        try? Data((line + "\n").utf8).write(to: file)
    }
}

/// A file manager that reads paths as a volume that ignores case does: a
/// name is found under any spelling of it, and a listing gives each name as
/// it was written.
final class CaseFoldingFileManager: FileManager {
    private func onDisk(_ path: String) -> String {
        let url = URL(fileURLWithPath: path)
        let parent = url.deletingLastPathComponent().path
        let names = (try? super.contentsOfDirectory(atPath: parent)) ?? []
        guard let match = names.first(where: { $0.lowercased() == url.lastPathComponent.lowercased() }) else { return path }
        return (parent as NSString).appendingPathComponent(match)
    }

    override func fileExists(atPath path: String) -> Bool {
        super.fileExists(atPath: onDisk(path))
    }

    override func fileExists(atPath path: String, isDirectory: UnsafeMutablePointer<ObjCBool>?) -> Bool {
        super.fileExists(atPath: onDisk(path), isDirectory: isDirectory)
    }

    override func attributesOfItem(atPath path: String) throws -> [FileAttributeKey: Any] {
        try super.attributesOfItem(atPath: onDisk(path))
    }
}

/// A commentary's pictures for the tests: a magenta plate kept in the
/// commentary's own folder, and a green decoy kept under the plate's name and
/// the other picture's where a book of the same id keeps its pictures.
enum CommentaryPictureFixture {
    /// What a volume lists: the plate, and a picture never kept in the
    /// commentary's folder.
    static let mediaJSON = #"[{"id":"plate","type":"image","filename":"plate.png","mimeType":"image/png","width":40,"height":20,"alt":"A plate"},{"id":"absent","type":"image","filename":"absent.png","mimeType":"image/png","width":40,"height":20}]"#
    /// A figure of `id` whose child is the plate.
    static func figure(_ id: String) -> String {
        #"{"type":"figure","id":"\#(id)","title":{"text":"A plate"},"children":[{"type":"image","mediaId":"plate"}]}"#
    }
    /// A picture block naming the one never kept.
    static let absentImage = #"{"type":"image","mediaId":"absent"}"#

    /// Keeps the plate in `id`'s commentary folder beside `store`, and the
    /// decoys in its book folder there and in the app's own, where
    /// `ModuleMediaLookup.book` looks whatever the store; gives the plate's
    /// place. `removeDecoys` clears the app's.
    @discardableResult
    static func keep(for id: String, in store: ModuleDatabase) throws -> URL {
        let media = ModuleMediaStorage(database: store)
        let folder = media.commentaryFolders(for: id, among: []).install
        let decoys = [media.mediaDirectory(for: id), ModuleMediaStorage.shared.mediaDirectory(for: id)]
        for made in [folder] + decoys {
            try FileManager.default.createDirectory(at: made, withIntermediateDirectories: true)
        }
        let plate = folder.appendingPathComponent("plate.png")
        try png(.magenta).write(to: plate)
        for books in decoys {
            try png(.green).write(to: books.appendingPathComponent("plate.png"))
            try png(.green).write(to: books.appendingPathComponent("absent.png"))
        }
        return plate
    }

    static func removeDecoys(for id: String) {
        try? FileManager.default.removeItem(at: ModuleMediaStorage.shared.mediaDirectory(for: id))
    }

    private static func png(_ colour: UIColor) -> Data {
        let format = UIGraphicsImageRendererFormat()
        format.scale = 1
        return UIGraphicsImageRenderer(size: CGSize(width: 40, height: 20), format: format).pngData { context in
            colour.setFill()
            context.fill(CGRect(x: 0, y: 0, width: 40, height: 20))
        }
    }

    /// Whether `view`, hosted in a window, draws the plate's magenta or the
    /// decoy's green once its pictures have had time to load: up to five
    /// seconds, for the plate.
    @MainActor
    static func colours(_ view: some View, size: CGSize = CGSize(width: 390, height: 1600)) async -> (plate: Bool, decoy: Bool) {
        let host = UIHostingController(rootView: view.frame(width: size.width, alignment: .topLeading).frame(maxHeight: .infinity, alignment: .top))
        let scene = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first
        let window = scene.map { UIWindow(windowScene: $0) } ?? UIWindow()
        window.frame = CGRect(origin: .zero, size: size)
        window.rootViewController = host
        window.isHidden = false
        defer { window.isHidden = true }
        var seen = (plate: false, decoy: false)
        for _ in 0..<50 {
            try? await Task.sleep(nanoseconds: 100_000_000)
            seen = colours(in: window)
            if seen.plate { break }
        }
        return seen
    }

    @MainActor
    private static func colours(in window: UIWindow) -> (plate: Bool, decoy: Bool) {
        let format = UIGraphicsImageRendererFormat()
        format.scale = 1
        let image = UIGraphicsImageRenderer(bounds: window.bounds, format: format).image { _ in
            window.drawHierarchy(in: window.bounds, afterScreenUpdates: true)
        }
        guard let cgImage = image.cgImage else { return (false, false) }
        let width = cgImage.width, height = cgImage.height
        var pixels = [UInt8](repeating: 0, count: width * height * 4)
        guard let context = CGContext(
            data: &pixels, width: width, height: height, bitsPerComponent: 8, bytesPerRow: width * 4,
            space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ) else { return (false, false) }
        context.draw(cgImage, in: CGRect(x: 0, y: 0, width: width, height: height))
        var plate = 0, decoy = 0
        for offset in stride(from: 0, to: pixels.count, by: 4) {
            let (r, g, b) = (pixels[offset], pixels[offset + 1], pixels[offset + 2])
            if r > 220, g < 40, b > 220 { plate += 1 }
            if r < 40, g > 220, b < 40 { decoy += 1 }
        }
        // More than a stray edge: the picture is drawn hundreds of points wide.
        return (plate > 500, decoy > 500)
    }
}

/// The panel beside a reader numbered otherwise than English reads the
/// English chapters its chapter covers (core-97), from a series installed
/// here and a translation written straight to the database.
final class CommentaryPanelCoveringTests: XCTestCase {
    private var manager: ModuleSyncManager!
    private var store: ModuleDatabase { manager.database }
    private var translations: TranslationDatabase!

    override func setUp() async throws {
        manager = ModuleSyncManager(database: try await UserModulesFixture.claimed(in: self, except: [.translation]))
        translations = TranslationDatabase(userDb: store, index: StrongsIndex(dbQueue: nil))
    }

    override func tearDown() {
        manager = nil
        translations = nil
        super.tearDown()
    }

    /// A translation numbered by `versification`, with one row; written
    /// straight to the database, not imported, as `ReaderPlacesTests` does.
    private func installTranslation(_ name: String, versification: String, id given: String? = nil) throws -> String {
        let id = given ?? "covering-\(name)-\(UUID().uuidString.prefix(8).lowercased())"
        try store.write { db in
            try db.execute(
                sql: "INSERT INTO translations (id, name, abbreviation, language, versification) VALUES (?, ?, ?, 'en', ?)",
                arguments: [id, name, name.prefix(4).uppercased(), versification]
            )
            try db.execute(
                sql: "INSERT INTO translation_verses (translation_id, ref, book, chapter, verse, text) VALUES (?, 1001001, 1, 1, 1, 'In the beginning')",
                arguments: [id]
            )
        }
        return id
    }

    /// A note, `text`, on `sv` (through `ev`), filed under `sv`'s chapter.
    private static func note(_ text: String, _ sv: Int, through ev: Int? = nil) -> String {
        let end = ev.map { #","ev":\#($0)"# } ?? ""
        return #"{"sv":\#(sv)\#(end),"commentary":{"text":"\#(text)"}}"#
    }

    /// The series' books: each with its chapters' notes.
    private static let books: [(name: String, number: Int, chapters: [Int: [String]])] = [
        ("Ezra", 15, [
            3: [note("Ezra 3:1", 15_003_001)],
            4: [note("Ezra 4:1", 15_004_001)],
            10: [note("Ezra 10:1", 15_010_001)],
        ]),
        ("Nehemiah", 16, [
            3: [note("Neh 3:1", 16_003_001)],
            4: [note("Neh 4:1", 16_004_001)],
        ]),
        ("Psalms", 19, [
            9: [note("Ps 9:1", 19_009_001), note("Ps 9:20-10:2", 19_009_020, through: 19_010_002)],
            10: [note("Ps 10:5", 19_010_005)],
            49: [note("Ps 49:20-50:1", 19_049_020, through: 19_050_001)],
            50: [note("Ps 50:1", 19_050_001)],
            51: [note("Ps 51:1", 19_051_001), note("Ps 51:6", 19_051_006)],
        ]),
        ("Malachi", 39, [
            3: [note("Mal 3:1", 39_003_001)],
            4: [note("Mal 4:1", 39_004_001)],
        ]),
        ("Romans", 45, [
            14: [note("Rom 14:1", 45_014_001)],
            15: [note("Rom 15:1", 45_015_001), note("Rom 15:30-16:2", 45_015_030, through: 45_016_002)],
            16: [note("Rom 16:25", 45_016_025)],
        ]),
    ]

    /// Installs the series, a volume per book; gives the name it is read by.
    private func installSeries() async throws -> String {
        let id = "COVER\(UUID().uuidString.prefix(6).uppercased())"
        let seriesFull = "Covering Notes \(id)"
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        let volumes = folder.appendingPathComponent("volumes", isDirectory: true)
        try FileManager.default.createDirectory(at: volumes, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        var listed: [String] = []
        for book in Self.books {
            let volume = "\(id)_\(book.name)"
            listed.append(#"{"id": "\#(volume)", "book": "\#(book.name)", "bookNumber": \#(book.number), "title": "\#(book.name)"}"#)
            let chapters = book.chapters.keys.sorted().map { chapter in
                #"{"chapter":\#(chapter),"verses":[\#(book.chapters[chapter]!.joined(separator: ","))]}"#
            }
            let json = #"""
                {"meta":{"schemaVersion":"2.3","id":"\#(volume)","type":"commentary","seriesAbbrev":"COV","seriesFull":"\#(seriesFull)","title":"\#(book.name)"},
                 "book":"\#(book.name)","bookNumber":\#(book.number),
                 "chapters":[\#(chapters.joined(separator: ","))]}
                """#
            try Data(json.utf8).write(to: volumes.appendingPathComponent("\(volume).json"))
        }
        let manifest = #"""
            {"meta": {"schemaVersion": "1.0", "id": "\#(id)", "type": "commentary-series", "name": "\#(seriesFull)", "abbreviation": "COV"},
             "volumes": [\#(listed.joined(separator: ","))]}
            """#
        try Data(manifest.utf8).write(to: folder.appendingPathComponent("series.json"))
        let compiled = folder.appendingPathComponent("\(id).lamp")
        _ = try LampModuleCompiler().compileSeries(
            seriesURL: folder.appendingPathComponent("series.json"), volumesDirectory: volumes, destinationURL: compiled
        )
        try await manager.takeIn(Data(contentsOf: compiled), id: id, type: .commentary)
        return seriesFull
    }

    /// What the panel asks for beside a reader of `translation` at
    /// `chapters` of `book`, as the panel builds it.
    private func request(
        series: String, translation: String, book: Int, chapters: ClosedRange<Int>
    ) -> CommentaryPanelRequest {
        let place = CommentaryReaderNumbering.read(translationID: translation, database: translations).place(book: book, chapters: chapters)
        return CommentaryPanelRequest.shown(series: series, reader: place, away: nil, fontSize: 17)
    }

    /// The notes the panel draws for `request`, in order.
    private func notes(_ request: CommentaryPanelRequest) throws -> [String] {
        let read = try XCTUnwrap(CommentaryPanelPages.read(request, bundled: .shared, user: store))
        XCTAssertTrue(read.coverage)
        return read.rows.map { $0.unit.commentary ?? $0.unit.title ?? "" }
    }

    /// The Septuagint's Psalm 50 shows the English 51's notes; its Psalm 9,
    /// the English 9 and 10, a note running from 9 into 10 drawn once; its
    /// Psalm 151, which no English psalm holds, the empty page.
    func testASeptuagintReaderSeesTheEnglishPsalmsItsPsalmCovers() async throws {
        let series = try await installSeries()
        let lxx = try installTranslation("lxx", versification: "lxx")

        let psalm50 = request(series: series, translation: lxx, book: 19, chapters: 50...50)
        XCTAssertEqual(psalm50.chapters, .covering([CommentaryChapter(book: 19, chapter: 51)]))
        XCTAssertEqual(try notes(psalm50), ["Ps 51:1", "Ps 51:6"])

        let psalm9 = request(series: series, translation: lxx, book: 19, chapters: 9...9)
        XCTAssertEqual(psalm9.chapters, .covering([CommentaryChapter(book: 19, chapter: 9), CommentaryChapter(book: 19, chapter: 10)]))
        XCTAssertEqual(try notes(psalm9), ["Ps 9:1", "Ps 9:20-10:2", "Ps 10:5"], "a unit read on both pages is drawn once")

        let psalm151 = request(series: series, translation: lxx, book: 19, chapters: 151...151)
        XCTAssertEqual(psalm151.chapters, .covering([]))
        let empty = try XCTUnwrap(CommentaryPanelPages.read(psalm151, bundled: .shared, user: store))
        XCTAssertTrue(empty.coverage, "the empty page, not \"does not include\"")
        XCTAssertTrue(empty.rows.isEmpty)
    }

    /// The original's Malachi 3 shows the English 3 and 4.
    func testAHebrewReaderSeesBothEnglishChaptersOfMalachi3() async throws {
        let series = try await installSeries()
        let hebrew = try installTranslation("hebrew", versification: "org")
        let malachi = request(series: series, translation: hebrew, book: 39, chapters: 3...3)
        XCTAssertEqual(try notes(malachi), ["Mal 3:1", "Mal 4:1"])
    }

    /// The Septuagint's Ezra 13 is the English Nehemiah 3 and 4: both pages
    /// are read from Nehemiah's volume, and the front matter and "does not
    /// include" name Nehemiah. A reading of its Ezra 10–13 reads both
    /// books' volumes, in order.
    func testAChapterCoveringAnotherBookReadsThatBooksVolume() async throws {
        let series = try await installSeries()
        let lxx = try installTranslation("lxx", versification: "lxx")
        let ezra13 = request(series: series, translation: lxx, book: 15, chapters: 13...13)
        XCTAssertEqual(ezra13.book, 16)
        XCTAssertEqual(try notes(ezra13), ["Neh 3:1", "Neh 4:1"])

        let reading = request(series: series, translation: lxx, book: 15, chapters: 10...13)
        XCTAssertEqual(try notes(reading), ["Ezra 10:1", "Neh 3:1", "Neh 4:1"])
    }

    /// Earlier passages are read on every covered chapter's page: Russian
    /// Romans 14 covers the English 14 and 16, and a note filed under 15
    /// that runs into 16 is on the page of 16; one of 15 alone is not.
    func testANoteBetweenTwoCoveredChaptersIsShown() async throws {
        let series = try await installSeries()
        let russian = try installTranslation("russian", versification: "rso")
        let romans = request(series: series, translation: russian, book: 45, chapters: 14...14)
        XCTAssertEqual(romans.chapters, .covering([CommentaryChapter(book: 45, chapter: 14), CommentaryChapter(book: 45, chapter: 16)]))
        XCTAssertEqual(try notes(romans), ["Rom 14:1", "Rom 15:30-16:2", "Rom 16:25"])
    }

    /// The reader's numbering is kept only for an installed translation,
    /// and forgotten when translations change: one installed after the
    /// setting naming it arrived, as on a first sync, is read in its own
    /// numbering, not kept as English (found by Codex).
    func testTheReadersNumberingIsReadAgainWhenTranslationsChange() throws {
        let id = "covering-late-\(UUID().uuidString.prefix(8).lowercased())"
        XCTAssertEqual(CommentaryReaderNumbering.read(translationID: id, database: translations).place(book: 19, chapters: 50...50).shown,
                       [CommentaryChapter(book: 19, chapter: 50)])
        XCTAssertNil(CommentaryReaderNumbering.known(id), "a translation not yet installed was kept as English")
        _ = try installTranslation("late", versification: "lxx", id: id)
        XCTAssertEqual(CommentaryReaderNumbering.read(translationID: id, database: translations).place(book: 19, chapters: 50...50).shown,
                       [CommentaryChapter(book: 19, chapter: 51)])
        XCTAssertNotNil(CommentaryReaderNumbering.known(id))
        let before = CommentaryReaderNumbering.read(translationID: id, database: translations)
        XCTAssertTrue(before.isCurrent)
        translations.forgetCoverage()
        XCTAssertNil(CommentaryReaderNumbering.known(id), "a translation's change left its numbering kept")
        // A read begun before the change is stale, though its ID matches:
        // the panel drops it rather than keep it over the replacement's
        // (found by Codex).
        XCTAssertFalse(before.isCurrent, "a numbering read before a translation changed was current")
        XCTAssertTrue(CommentaryReaderNumbering.read(translationID: id, database: translations).isCurrent)
    }

    /// The numbering is read with the titles the translation keeps as
    /// verse rows, which `readerVerse` asks of a title as `holds`.
    func testTheReadersNumberingKnowsTheTitlesItKeepsAsVerses() throws {
        let id = try installTranslation("titles", versification: "lxx")
        XCTAssertEqual(CommentaryReaderNumbering.read(translationID: id, database: translations).titleVerses, [])
        try store.write { db in
            try db.execute(
                sql: "INSERT INTO translation_verses (translation_id, ref, book, chapter, verse, text) VALUES (?, 19050000, 19, 50, 0, 'For the end')",
                arguments: [id]
            )
        }
        translations.forgetCoverage()
        let numbering = CommentaryReaderNumbering.read(translationID: id, database: translations)
        XCTAssertEqual(numbering.titleVerses, [19_050_000])
        XCTAssertEqual(numbering.verseMapping(book: 19, chapters: 50...50)?.titleVerses, [19_050_000])
    }

    /// An English-numbered reader reads as the panel always did: its own
    /// chapter, without the passages an earlier chapter starts, and verse
    /// sync by the ids as they are. So does a reader numbered otherwise at
    /// a chapter whose verses are all English ones.
    func testAnEnglishReaderReadsAsBefore() async throws {
        let series = try await installSeries()
        let english = try installTranslation("english", versification: "standard")
        let psalm50 = request(series: series, translation: english, book: 19, chapters: 50...50)
        XCTAssertEqual(psalm50, CommentaryPanelRequest(series: series, book: 19, chapters: .numbered(50...50), fontSize: 17))
        XCTAssertEqual(try notes(psalm50), ["Ps 50:1"])
        let numbering = CommentaryReaderNumbering.read(translationID: english, database: translations)
        XCTAssertNil(numbering.verseMapping(book: 19, chapters: 50...50))
        XCTAssertEqual(
            request(series: series, translation: english, book: 39, chapters: 3...4).chapters, .numbered(3...4)
        )

        let hebrew = CommentaryReaderNumbering.read(translationID: try installTranslation("hebrew", versification: "org"), database: translations)
        XCTAssertEqual(
            CommentaryPanelRequest.shown(series: series, reader: hebrew.place(book: 1, chapters: 1...1), away: nil, fontSize: 17).chapters,
            .numbered(1...1)
        )
        XCTAssertNil(hebrew.verseMapping(book: 1, chapters: 1...1))
        XCTAssertNotNil(hebrew.verseMapping(book: 39, chapters: 3...3))
    }
}

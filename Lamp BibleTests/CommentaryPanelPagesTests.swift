import XCTest
import GRDB
import LampCore
import LampModuleKit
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

/// The panel's read: core's pages of a commentary installed here, and the
/// stored row of each unit, from the user's database and the bundled one.
final class CommentaryPanelReadTests: XCTestCase {
    private var installed: [String] = []

    override func tearDown() {
        let database = ModuleDatabase.shared
        for id in installed {
            try? database.deleteAllEntriesForModule(moduleId: id)
            try? database.deleteModule(id: id)
            try? database.write { db in
                try db.execute(sql: "DELETE FROM commentary_series WHERE id = ?", arguments: [id])
            }
        }
        installed = []
        super.tearDown()
    }

    /// Core's `lateVolume` (LampCommentaryReaderTests), as a 2.3 volume of
    /// John: a section on 1:1 whose subsection, and the passage and note
    /// under it, start in chapter 2; a passage on 1:20 whose only note is
    /// on 2:10; a note on 1:22 after it.
    private static func lateVolume(id: String, seriesFull: String) -> String {
        #"""
        {"meta":{"schemaVersion":"2.3","id":"\#(id)","type":"commentary","seriesAbbrev":"LATE","seriesFull":"\#(seriesFull)","title":"John"},
         "book":"John","bookNumber":43,
         "chapters":[{"chapter":1,
           "sections":[{"title":"The Word made flesh","sv":43001001,
             "subsections":[{"title":"The wedding at Cana","sv":43002001,
               "pericopae":[{"title":"Water into wine","sv":43002001,
                 "verses":[{"sv":43002003,"commentary":{"text":"They have no wine."}}]}]}]}],
           "pericopae":[{"title":"Passage on one","sv":43001020,
             "verses":[{"sv":43002010,"commentary":{"text":"Filed a chapter later."}}]}],
           "verses":[{"sv":43001022,"commentary":{"text":"A note after the passage."}}]}]}
        """#
    }

    /// Installs the volume as itself, or in a series file, whose units the
    /// phone names `<module>:<id>`; gives the series name it's read by.
    private func installLateVolume(id: String, series: Bool) async throws -> String {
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
            try Data(Self.lateVolume(id: "\(id)_John", seriesFull: seriesFull).utf8)
                .write(to: volumes.appendingPathComponent("\(id)_John.json"))
            _ = try LampModuleCompiler().compileSeries(
                seriesURL: folder.appendingPathComponent("series.json"), volumesDirectory: volumes, destinationURL: compiled
            )
        } else {
            _ = try LampModuleCompiler().compile(
                data: Data(Self.lateVolume(id: id, seriesFull: seriesFull).utf8),
                sourceFilename: "\(id).json", destinationURL: compiled
            )
        }
        installed.append(id)
        try await ModuleSyncManager.shared.importModuleFromFile(url: compiled, moduleType: .commentary)
        return seriesFull
    }

    /// The units a chapter held by the query the panel read before core did,
    /// frozen here.
    private static func frozenChapter(module: String, book: Int, chapter: Int, in db: Database) throws -> [String] {
        try String.fetchAll(db, sql: """
            SELECT id FROM commentary_units WHERE module_id = ? AND book = ? AND chapter = ? ORDER BY order_index
            """, arguments: [module, book, chapter])
    }

    /// Chapter 2 of the volume read from the user's database, as a volume
    /// and in a series file: core's units in order with the sections above
    /// them, each with its stored row, and the chapters' units the ones the
    /// panel's old query gave.
    func testAnInstalledVolumeGivesCoresPagesAndEveryBody() async throws {
        let suffix = UUID().uuidString.prefix(6).uppercased()
        for (id, series) in [("LATEV\(suffix)", false), ("LATES\(suffix)", true)] {
            let seriesFull = try await installLateVolume(id: id, series: series)
            let content = try XCTUnwrap(
                try ModuleDatabase.shared.commentaryPanelPages(seriesFull: seriesFull, bookNumber: 43, chapters: 2...2), id
            )
            XCTAssertEqual(content.book.moduleId, id)
            let page = try XCTUnwrap(content.pages.first, id)
            XCTAssertEqual(content.pages.count, 1)
            XCTAssertEqual(page.units.map(\.title), ["The wedding at Cana", "Water into wine", nil, nil], id)
            XCTAssertEqual(page.units.map(\.commentary), [nil, nil, "They have no wine.", "Filed a chapter later."], id)
            XCTAssertEqual(page.ancestors.map(\.title), ["The Word made flesh", "Passage on one"], id)
            XCTAssertEqual(page.units.map { content.bodies[$0.unitID]?.id }, page.units.map(\.unitID), "\(id): a body for every unit")
            if series {
                XCTAssertTrue(page.units.allSatisfy { $0.unitID.hasPrefix("\(id):") }, "a series' units are named for it")
            }

            let range = try XCTUnwrap(
                try ModuleDatabase.shared.commentaryPanelPages(seriesFull: seriesFull, bookNumber: 43, chapters: 1...2)
            )
            try ModuleDatabase.shared.read { db in
                for (chapter, page) in zip(1...2, range.pages) {
                    XCTAssertEqual(
                        page.units.map(\.unitID),
                        try Self.frozenChapter(module: id, book: 43, chapter: chapter, in: db),
                        "\(id) chapter \(chapter)"
                    )
                }
            }
            let rows = CommentaryPanelPages.rows(pages: range.pages, bodies: range.bodies, abbreviations: nil)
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
        let read = Task { () throws -> CommentaryPanelContent? in
            withUnsafeCurrentTask { $0?.cancel() }
            return try ModuleDatabase.shared.commentaryPanelPages(seriesFull: seriesFull, bookNumber: 43, chapters: 1...2)
        }
        switch await read.result {
        case .success: XCTFail("a cancelled read went on to the end")
        case .failure(let error): XCTAssertTrue(error is CancellationError, "\(error)")
        }
    }

    /// A chapter's stored rows are found by the primary key, not the
    /// module's index, which could scan the whole series for each batch.
    func testStoredRowsAreFoundByTheirPrimaryKey() throws {
        let plan = try ModuleDatabase.shared.read { db in
            try Row.fetchAll(db, sql: "EXPLAIN QUERY PLAN " + CommentaryPanelPages.bodiesSQL(count: 3), arguments: ["a", "b", "c"])
                .map { $0["detail"] as String? ?? "" }
        }
        XCTAssertTrue(plan.contains { $0.contains("(id=?)") }, "\(plan)")
        XCTAssertFalse(plan.contains { $0.contains("module_id") }, "\(plan)")
    }

    /// A series this database lacks, or a book its series lacks, gives none.
    func testASeriesWithoutTheBookGivesNone() async throws {
        let id = "LATEN\(UUID().uuidString.prefix(6).uppercased())"
        let seriesFull = try await installLateVolume(id: id, series: false)
        XCTAssertNotNil(try ModuleDatabase.shared.commentaryPanelPages(seriesFull: seriesFull, bookNumber: 43, chapters: 1...1))
        XCTAssertNil(try ModuleDatabase.shared.commentaryPanelPages(seriesFull: seriesFull, bookNumber: 1, chapters: 1...1))
        XCTAssertNil(try ModuleDatabase.shared.commentaryPanelPages(seriesFull: "No such \(id)", bookNumber: 43, chapters: 1...1))
    }

    /// Each bundled series: a chapter's units are the ones the old query
    /// gave, each with its stored row. Nothing in them has a parent, so
    /// nothing stands above and nothing folds.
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
            XCTAssertEqual(page.units.map { content.bodies[$0.unitID]?.id }, page.units.map(\.unitID), "\(name): a body for every unit")
            let rows = CommentaryPanelPages.rows(pages: content.pages, bodies: content.bodies, abbreviations: nil)
            XCTAssertEqual(rows.count, page.units.count, name)
        }
    }
}

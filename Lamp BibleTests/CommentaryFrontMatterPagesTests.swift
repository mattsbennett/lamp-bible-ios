import XCTest
import SwiftUI
import GRDB
import LampCore
import LampModuleKit
@testable import Lamp_Bible

/// A commentary's front matter read as core reads it: a book's sections in
/// order, and one section opened by the id its author gave it, as a volume
/// and in a series file, from the user's database and the bundled one.
final class CommentaryFrontMatterPagesTests: XCTestCase {
    private var installed: [String] = []

    override func tearDown() {
        let database = ModuleDatabase.shared
        for id in installed {
            try? database.deleteAllEntriesForModule(moduleId: id)
            try? database.deleteModule(id: id)
            try? database.write { db in
                try db.execute(sql: "DELETE FROM commentary_series WHERE id = ?", arguments: [id])
            }
            CommentaryPictureFixture.remove(for: id)
        }
        installed = []
        super.tearDown()
    }

    // MARK: Fixture

    /// A paragraph of `text`, with a scripture annotation on each passage
    /// given by its words in the text.
    private static func paragraph(_ text: String, passages: [(String, Int)] = [], link: (String, Int)? = nil) -> String {
        var annotations: [String] = passages.map { words, sv in
            let start = text.range(of: words).map { text.distance(from: text.startIndex, to: $0.lowerBound) } ?? 0
            return #"{"type":"scripture","start":\#(start),"end":\#(start + words.count),"data":{"sv":\#(sv)}}"#
        }
        if let (words, sv) = link {
            let start = text.range(of: words).map { text.distance(from: text.startIndex, to: $0.lowerBound) } ?? 0
            annotations.append(#"{"type":"link","start":\#(start),"end":\#(start + words.count),"data":{"target":{"sv":\#(sv)}}}"#)
        }
        return #"{"type":"paragraph","content":{"text":"\#(text)","annotations":[\#(annotations.joined(separator: ","))]}}"#
    }

    /// A 2.3 volume of John whose front matter is `intro` (a lead
    /// paragraph) holding `author` and `themes`; `themes` (a paragraph,
    /// then a figure `chart`) holding `signs`; then, unless `oneRoot`,
    /// `outline` at the top. Its words name `words`. With `pictures`, the
    /// volume lists the fixture's media and `themes` goes on to its figure
    /// and the picture never kept.
    private static func volume(id: String, seriesFull: String, words: String, oneRoot: Bool, pictures: Bool = false) -> String {
        let intro = paragraph("An opening word from \(words).")
        let author = paragraph("Written by the disciple, says \(words).", link: ("the disciple", 43_021_024))
        let themes = paragraph(
            "\(words) on belief, 20:31, and the first sign, 2:11.",
            passages: [("20:31", 43_020_031), ("2:11", 43_002_011)]
        )
        let chart = #"{"type":"figure","id":"chart","title":{"text":"The signs"},"children":[\#(paragraph("Water into wine, 2:1.", passages: [("2:1", 43_002_001)]))]}"#
        let signs = paragraph("Seven signs, in \(words).")
        let outline = #",{"id":"outline","title":"Outline","blocks":[\#(paragraph("An outline from \(words)."))]}"#
        let pictured = pictures ? ",\(CommentaryPictureFixture.figure("plate-figure")),\(CommentaryPictureFixture.absentImage)" : ""
        let media = pictures ? #""media":\#(CommentaryPictureFixture.mediaJSON),"# : ""
        return #"""
        {"meta":{"schemaVersion":"2.3","id":"\#(id)","type":"commentary","seriesAbbrev":"FMN","seriesFull":"\#(seriesFull)","title":"John"},
         "book":"John","bookNumber":43,\#(media)
         "frontMatter":{"sections":[
           {"id":"intro","title":"Introduction to John","blocks":[\#(intro)],"sections":[
             {"id":"author","title":"Author","blocks":[\#(author)]},
             {"id":"themes","title":"Themes","blocks":[\#(themes),\#(chart)\#(pictured)],"sections":[
               {"id":"signs","title":"Signs","blocks":[\#(signs)]}]}]}\#(oneRoot ? "" : outline)]},
         "chapters":[{"chapter":1,"verses":[{"sv":43001001,"commentary":{"text":"In the beginning."}}]}]}
        """#
    }

    /// Installs the volume as itself, or in a series file, whose rows the
    /// phone names for the module; gives the series name it's read by.
    @discardableResult
    private func install(id: String, series: Bool, oneRoot: Bool = false, pictures: Bool = false) async throws -> String {
        try await Self.skipIfSyncing()
        let seriesFull = "Front Matter Notes \(id)"
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        let volumes = folder.appendingPathComponent("volumes", isDirectory: true)
        try FileManager.default.createDirectory(at: volumes, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let compiled = folder.appendingPathComponent("\(id).lamp")
        if series {
            let manifest = #"""
                {"meta": {"schemaVersion": "1.0", "id": "\#(id)", "type": "commentary-series", "name": "\#(seriesFull)", "abbreviation": "FMN"},
                 "volumes": [{"id": "\#(id)_John", "book": "John", "bookNumber": 43, "title": "John"}]}
                """#
            try Data(manifest.utf8).write(to: folder.appendingPathComponent("series.json"))
            try Data(Self.volume(id: "\(id)_John", seriesFull: seriesFull, words: id, oneRoot: oneRoot, pictures: pictures).utf8)
                .write(to: volumes.appendingPathComponent("\(id)_John.json"))
            _ = try LampModuleCompiler().compileSeries(
                seriesURL: folder.appendingPathComponent("series.json"), volumesDirectory: volumes, destinationURL: compiled
            )
        } else {
            _ = try LampModuleCompiler().compile(
                data: Data(Self.volume(id: id, seriesFull: seriesFull, words: id, oneRoot: oneRoot, pictures: pictures).utf8),
                sourceFilename: "\(id).json", destinationURL: compiled
            )
        }
        installed.append(id)
        try await ModuleSyncManager.shared.importModuleFromFile(url: compiled, moduleType: .commentary)
        return seriesFull
    }

    /// An import publishes to a synced library, which a fixture must not
    /// reach (found by Codex).
    private static func skipIfSyncing() async throws {
        let syncing = await MainActor.run { ModuleSyncManager.shared.getStorage() != nil }
        guard !syncing else { throw XCTSkip("Sync is on: an import would publish to the library") }
    }

    private struct NotAPage: Error {}

    private static func place(_ module: String, _ section: String?) -> CommentaryFrontMatterPlace {
        CommentaryFrontMatterPlace(moduleID: module, bookNumber: 43, sectionID: section)
    }

    private static func page(_ load: CommentaryFrontMatterLoad?, file: StaticString = #filePath, line: UInt = #line) throws -> CommentaryFrontMatterPage {
        guard case .page(let page)? = load else {
            XCTFail("not a page: \(String(describing: load))", file: file, line: line)
            throw NotAPage()
        }
        return page
    }

    /// The words a page's blocks draw, figures by their parts.
    private static func words(_ page: CommentaryFrontMatterPage) -> String {
        page.document.blocks.flatMap(BookFigureParts.drawnTexts(of:))
            .map { String(page.document.text(for: $0).characters) }
            .joined(separator: " ")
    }

    // MARK: 1. Opened by its author's id

    /// A section opens by the id its author gave it, as a volume and in a
    /// series file, both installed: its title, its blocks, the book's
    /// sections in order, and its words those of its own module.
    func testASectionOpensByItsAuthorsID() async throws {
        let suffix = UUID().uuidString.prefix(6).uppercased()
        let volume = "FMV\(suffix)", series = "FMS\(suffix)"
        try await install(id: volume, series: false)
        try await install(id: series, series: true)

        for id in [volume, series] {
            let page = try Self.page(try ModuleDatabase.shared.commentaries.commentaryFrontMatter(Self.place(id, "themes"), fontSize: 17))
            XCTAssertEqual(page.section.sectionID, "themes", id)
            XCTAssertEqual(page.section.title, "Themes", id)
            XCTAssertEqual(page.section.moduleID, id, id)
            XCTAssertEqual(page.document.blocks.map(\.type), ["paragraph", "figure"], id)
            XCTAssertEqual(page.document.blocks.last?.id, "chart", id)
            XCTAssertEqual(page.contents.moduleID, id)
            XCTAssertEqual(page.contents.sections.map(\.sectionID), ["intro", "author", "themes", "signs", "outline"], id)
            XCTAssertEqual(page.contents.sections.map(\.depth), [0, 1, 1, 2, 0], id)
            XCTAssertEqual(page.contents.seriesName, "Front Matter Notes \(id)", id)
            let words = Self.words(page)
            XCTAssertTrue(words.contains("\(id) on belief"), "\(id): \(words)")
            XCTAssertFalse(words.contains(id == volume ? series : volume), "\(id) drew another module's words")

            // Every section the contents lists opens from there.
            for section in page.contents.sections {
                let opened = try Self.page(try ModuleDatabase.shared.commentaries.commentaryFrontMatter(page.contents.place(of: section), fontSize: 17))
                XCTAssertEqual(opened.section, section, id)
            }
        }
        // A series' rows are stored under names its install gave them.
        let stored = try ModuleDatabase.shared.read { db in
            try String.fetchOne(db, sql: """
                SELECT id FROM commentary_front_matter WHERE module_id = ? AND section_id = 'themes'
                """, arguments: [series])
        }
        XCTAssertEqual(stored, "\(series):\(series):43:front:themes")
        // The series' module is the series, not its volume.
        XCTAssertNil(try ModuleDatabase.shared.commentaries.commentaryFrontMatter(Self.place("\(series)_John", "themes"), fontSize: 17))
    }

    // MARK: 2. Trail, below, neighbours

    private static func section(
        _ id: String, parent: String? = nil, title: String? = nil, depth: Int = 0, order: Int
    ) -> LampCommentaryFrontMatterSection {
        LampCommentaryFrontMatterSection(
            moduleID: "M", bookNumber: 43, sectionID: id, parentSectionID: parent,
            title: title ?? id.capitalized, depth: depth, orderIndex: order
        )
    }

    private static func contents(_ sections: [LampCommentaryFrontMatterSection]) -> CommentaryFrontMatterContents {
        CommentaryFrontMatterContents(moduleID: "M", bookNumber: 43, seriesName: "Notes", volumeTitle: "John", sections: sections)
    }

    private static let fixtureSections = contents([
        section("intro", title: "Introduction to John", order: 0),
        section("author", parent: "intro", depth: 1, order: 1),
        section("themes", parent: "intro", depth: 1, order: 2),
        section("signs", parent: "themes", depth: 2, order: 3),
        section("outline", order: 4),
    ])

    func testTrailBelowAndNeighboursFollowCoresOrder() {
        let contents = Self.fixtureSections
        XCTAssertEqual(contents.trail(above: "signs"), ["Introduction to John", "Themes"])
        XCTAssertEqual(contents.trail(above: "intro"), [])
        XCTAssertEqual(contents.below("intro").map(\.sectionID), ["author", "themes", "signs"])
        XCTAssertEqual(contents.below("themes").map(\.sectionID), ["signs"])
        XCTAssertEqual(contents.below(nil).map(\.sectionID), ["intro", "author", "themes", "signs", "outline"])
        let around = contents.neighbours(of: "themes")
        XCTAssertEqual(around.previous?.sectionID, "author")
        XCTAssertEqual(around.next?.sectionID, "signs")
        XCTAssertNil(contents.neighbours(of: "outline").next)
        XCTAssertNil(contents.neighbours(of: "intro").previous)
        XCTAssertEqual(contents.entryTitle, "Front Matter")
        XCTAssertNil(contents.entrySectionID)
    }

    /// Two ids differing only in their Unicode form are two sections, each
    /// with its own parent; a parent chain that loops ends.
    func testSectionsAreFoundByTheirIDsBytes() {
        let composed = "caf\u{E9}", decomposed = "cafe\u{301}"
        XCTAssertEqual(composed, decomposed, "Swift takes them for one")
        let contents = Self.contents([
            Self.section("a", title: "A", order: 0),
            Self.section("b", title: "B", order: 1),
            Self.section(composed, parent: "a", title: "Composed", depth: 1, order: 2),
            Self.section(decomposed, parent: "b", title: "Decomposed", depth: 1, order: 3),
        ])
        XCTAssertEqual(contents.trail(above: composed), ["A"])
        XCTAssertEqual(contents.trail(above: decomposed), ["B"])
        XCTAssertEqual(contents.below("a").map(\.title), ["Composed"])
        XCTAssertEqual(contents.neighbours(of: decomposed).previous?.title, "Composed")
        XCTAssertNil(contents.neighbours(of: decomposed).next)

        let looped = Self.contents([
            Self.section("x", parent: "y", title: "X", order: 0),
            Self.section("y", parent: "x", title: "Y", order: 1),
        ])
        XCTAssertEqual(looped.trail(above: "x"), ["Y"])
        XCTAssertEqual(looped.below("x").map(\.title), ["Y"])
    }

    func testTheEntryNamesTheOnlyTopSectionOrTheFrontMatter() {
        let one = Self.contents([Self.section("intro", title: "Introduction to John", order: 0), Self.section("a", parent: "intro", depth: 1, order: 1)])
        XCTAssertEqual(one.entryTitle, "Introduction to John")
        XCTAssertEqual(one.entrySectionID, "intro")
        let two = Self.contents([Self.section("intro", order: 0), Self.section("outline", order: 1)])
        XCTAssertEqual(two.entryTitle, "Front Matter")
        XCTAssertNil(two.entrySectionID)
        let none = Self.contents([])
        XCTAssertNil(none.entryTitle)
        XCTAssertNil(none.entrySectionID)
    }

    /// Search finds a front-matter section with the units, as on the Mac,
    /// and the hit opens by its place: its id names no unit.
    func testSearchFindsASectionThatOpensByItsPlace() async throws {
        let id = "FMQ\(UUID().uuidString.prefix(6).uppercased())"
        try await install(id: id, series: false)
        var filter = ModuleSearchFilter()
        filter.types = [.commentary]
        filter.moduleIds = [id]
        let page = try await ModuleSearch.shared.searchByKind(query: "\(id) belief", filter: filter, limit: 10)
        let hit = try XCTUnwrap(page.results.first { $0.title == "Themes" }, "\(page.results.map(\.title))")
        XCTAssertEqual(hit.frontMatterPlace, Self.place(id, "themes"))
        XCTAssertNil(hit.verseId)
        XCTAssertTrue(hit.snippet.contains("belief"), hit.snippet)
        let opened = try Self.page(try ModuleDatabase.shared.commentaries.commentaryFrontMatter(XCTUnwrap(hit.frontMatterPlace), fontSize: 17))
        XCTAssertEqual(opened.section.sectionID, "themes")
    }

    /// The outline is core's (0108): a section under one the module lacks is
    /// a top too, so the entry lists both rather than opening the first, and
    /// a second row of an id sits under its own parent.
    func testTheOutlineIsCores() {
        let orphaned = Self.contents([
            Self.section("intro", title: "Introduction to John", order: 0),
            Self.section("stray", parent: "gone", depth: 1, order: 1),
        ])
        XCTAssertEqual(orphaned.entryTitle, "Front Matter")
        XCTAssertNil(orphaned.entrySectionID)

        let twice = Self.contents([
            Self.section("a", title: "A", order: 0),
            Self.section("b", title: "B", order: 1),
            Self.section("n", parent: "a", title: "First", depth: 1, order: 2),
            Self.section("n", parent: "b", title: "Second", depth: 1, order: 3),
        ])
        XCTAssertEqual(twice.below("b").map(\.title), ["Second"])
    }

    // MARK: 3. A commentary's document

    /// The page's blocks are a commentary's: a bare passage target is kept,
    /// as a note in this commentary, and the passages it cites are listed
    /// in the order they are drawn, a figure's too.
    func testThePagesDocumentIsACommentarys() async throws {
        let id = "FMD\(UUID().uuidString.prefix(6).uppercased())"
        try await install(id: id, series: false)

        let author = try Self.page(try ModuleDatabase.shared.commentaries.commentaryFrontMatter(Self.place(id, "author"), fontSize: 17))
        let paragraph = try XCTUnwrap(author.document.blocks.first?.content)
        let styled = author.document.text(for: paragraph)
        let range = try XCTUnwrap(styled.range(of: "the disciple"))
        XCTAssertEqual(styled[range].runs.first?[LampBookTextAttributes.LinkTarget.self], LampLinkTarget(startReference: 43_021_024))

        let themes = try Self.page(try ModuleDatabase.shared.commentaries.commentaryFrontMatter(Self.place(id, "themes"), fontSize: 17))
        XCTAssertEqual(themes.citations.map(\.reference), [43_020_031, 43_002_011, 43_002_001])
        XCTAssertEqual(themes.citations.map(\.text), ["20:31", "2:11", "2:1"])
        XCTAssertEqual(themes.document.fontSize, 17)
        XCTAssertTrue(themes.mediaByID.isEmpty)
    }

    // MARK: 4. Core's statements

    private static func statements(in db: Database, _ body: () throws -> Void) rethrows -> [String] {
        var made: [String] = []
        db.trace { made.append($0.expandedDescription) }
        defer { db.trace() }
        try body()
        return made
    }

    /// A page's read makes the volume's lookup and core's statements, no
    /// others, as a volume and in a series file: its book's pictures once,
    /// core's media list, then the commentaries they are told apart from.
    func testAPagesReadMakesCoresStatementsAndNoOthers() async throws {
        let suffix = UUID().uuidString.prefix(6).uppercased()
        for (id, series) in [("FMQ\(suffix)", false), ("FMR\(suffix)", true)] {
            try await install(id: id, series: series, pictures: true)
            try ModuleDatabase.shared.read { db in
                func lookup() throws -> CommentaryBook {
                    try XCTUnwrap(try CommentaryRows.book(moduleID: id, bookNumber: 43, in: db), id)
                }
                func core() throws {
                    let book = try lookup()
                    let module = LampCommentaryReader.Module(id: id, name: book.seriesFull ?? id, abbreviation: book.seriesAbbrev)
                    _ = try LampCommentaryReader.frontMatterSections(in: db, module: module, bookNumber: 43)
                    _ = try LampCommentaryReader.frontMatterSection(in: db, module: module, bookNumber: 43, sectionID: "themes")
                    _ = try LampCommentaryReader.media(in: db, module: module, bookNumber: 43)
                    _ = try String.fetchAll(db, sql: "SELECT id FROM modules WHERE type = ?", arguments: ["commentary"])
                }
                // Once untraced, so neither traced read pays for a cache
                // the other filled.
                try core()
                let phone = try Self.statements(in: db) {
                    _ = try CommentaryFrontMatterPages.load(in: db, book: try lookup(), place: Self.place(id, "themes"), fontSize: 17)
                }
                let cores = try Self.statements(in: db, core)
                XCTAssertFalse(cores.isEmpty, id)
                XCTAssertEqual(phone, cores, id)
                XCTAssertTrue(phone.first?.contains("COLLATE BINARY") == true, "\(id): \(phone.first ?? "")")
            }
        }
    }

    // MARK: 4b. Pictures

    /// A page's `mediaByID` names its book's pictures, read with it, each
    /// found in the commentary's own folder and never where a book of the
    /// same id keeps its pictures; one not in that folder is named and found
    /// nowhere, drawn as the book reader draws a picture not here. As a
    /// volume and in a series file.
    func testAPagesPicturesAreFoundInTheCommentarysOwnFolder() async throws {
        let suffix = UUID().uuidString.prefix(6).uppercased()
        for (id, series) in [("FMP\(suffix)", false), ("FMU\(suffix)", true)] {
            try await install(id: id, series: series, pictures: true)
            let plate = try CommentaryPictureFixture.keep(for: id)
            let page = try Self.page(try ModuleDatabase.shared.commentaries.commentaryFrontMatter(Self.place(id, "themes"), fontSize: 17))
            XCTAssertEqual(Set(page.mediaByID.keys), ["plate", "absent"], id)
            let found = try XCTUnwrap(page.media.lookup.url(for: try XCTUnwrap(page.mediaByID["plate"]), moduleId: id), id)
            XCTAssertEqual(found.standardizedFileURL.path, plate.standardizedFileURL.path, id)
            XCTAssertTrue(found.path.hasSuffix("/CommentaryMediaCache/\(id)/plate.png"), found.path)
            let absent = try XCTUnwrap(page.mediaByID["absent"], id)
            XCTAssertNotNil(ModuleMediaLookup.book.url(for: absent, moduleId: id), "the decoy is there for a book")
            XCTAssertNil(page.media.lookup.url(for: absent, moduleId: id), id)
        }
    }

    /// The page draws its picture from the commentary's own folder, and not
    /// the book cache's picture of the same name.
    @MainActor
    func testThePageDrawsItsPictureFromTheCommentarysFolder() async throws {
        let id = "FMW\(UUID().uuidString.prefix(6).uppercased())"
        try await install(id: id, series: false, pictures: true)
        try CommentaryPictureFixture.keep(for: id)
        let page = try Self.page(try ModuleDatabase.shared.commentaries.commentaryFrontMatter(Self.place(id, "themes"), fontSize: 17))
        let drawn = await CommentaryPictureFixture.colours(
            CommentaryFrontMatterPageBody(page: page, text: .current, onOpen: { _ in }, onStep: { _ in }, isLazy: false)
        )
        XCTAssertTrue(drawn.plate, "the commentary's picture is drawn")
        XCTAssertFalse(drawn.decoy, "no book's picture is drawn")
    }

    // MARK: 5. Absent, nowhere, top, cancelled

    func testWhatAPlaceOpensWhereItsSectionIsNotOne() async throws {
        let suffix = UUID().uuidString.prefix(6).uppercased()
        let two = "FMT\(suffix)", one = "FMO\(suffix)"
        try await install(id: two, series: false)
        try await install(id: one, series: true, oneRoot: true)
        let bundled = BundledModuleDatabase.shared, user = ModuleDatabase.shared

        // No such section: the book's contents, to say so with.
        guard case .missing(let contents?)? = await CommentaryFrontMatterPages.read(
            CommentaryFrontMatterRequest(place: Self.place(two, "nowhere"), fontSize: 17), bundled: bundled, user: user
        ) else { return XCTFail("a section not there is missing, with its book's contents") }
        XCTAssertEqual(contents.sections.count, 5)

        // A module in neither database.
        guard case .missing(nil)? = await CommentaryFrontMatterPages.read(
            CommentaryFrontMatterRequest(place: Self.place("NOWHERE\(suffix)", nil), fontSize: 17), bundled: bundled, user: user
        ) else { return XCTFail("a module not installed opens nothing") }

        // From the top: the only root's page, or the list of several.
        let root = try Self.page(await CommentaryFrontMatterPages.read(
            CommentaryFrontMatterRequest(place: Self.place(one, nil), fontSize: 17), bundled: bundled, user: user
        ))
        XCTAssertEqual(root.section.sectionID, "intro")
        XCTAssertEqual(root.contents.below("intro").map(\.sectionID), ["author", "themes", "signs"])
        guard case .top(let tops)? = await CommentaryFrontMatterPages.read(
            CommentaryFrontMatterRequest(place: Self.place(two, nil), fontSize: 17), bundled: bundled, user: user
        ) else { return XCTFail("two roots open as a list") }
        XCTAssertEqual(tops.outline.topSections.map(\.sectionID), ["intro", "outline"])

        // Cancelled before it starts.
        let read = Task { () -> CommentaryFrontMatterLoad? in
            withUnsafeCurrentTask { $0?.cancel() }
            return await CommentaryFrontMatterPages.read(
                CommentaryFrontMatterRequest(place: Self.place(two, "themes"), fontSize: 17), bundled: bundled, user: user
            )
        }
        let cancelled = await read.value
        XCTAssertNil(cancelled, "a cancelled read gives nothing, not a missing section")
        let direct = Task { () throws -> CommentaryFrontMatterLoad? in
            withUnsafeCurrentTask { $0?.cancel() }
            return try user.commentaries.commentaryFrontMatter(Self.place(two, "themes"), fontSize: 17)
        }
        switch await direct.result {
        case .success: XCTFail("a cancelled read went on to the end")
        case .failure(let error): XCTAssertTrue(error is CancellationError, "\(error)")
        }
    }

    /// The bundle's load stands where it opens something; where it says
    /// missing, the user's database is asked, as a module installed under a
    /// bundled module's id has its front matter only there.
    func testTheBundleGivesWayWhereItHasNoSuchSection() {
        let contents = Self.fixtureSections
        var asked = 0
        func user(_ load: CommentaryFrontMatterLoad?) -> () -> CommentaryFrontMatterLoad? {
            { asked += 1; return load }
        }
        let fromUser = CommentaryFrontMatterPages.preferring(.missing(contents), else: user(.top(contents)))
        guard case .top? = fromUser else { return XCTFail("the user's load: \(String(describing: fromUser))") }
        guard case .missing(_?)? = CommentaryFrontMatterPages.preferring(.missing(contents), else: user(nil)) else {
            return XCTFail("the bundle's missing stands where the user's database has no volume")
        }
        asked = 0
        guard case .top? = CommentaryFrontMatterPages.preferring(.top(contents), else: user(.missing(nil))) else {
            return XCTFail("the bundle's load stands")
        }
        XCTAssertEqual(asked, 0, "the user's database isn't asked")
        guard case .missing(nil)? = CommentaryFrontMatterPages.preferring(nil, else: user(.missing(nil))) else {
            return XCTFail("nowhere")
        }
    }

    // MARK: 6. The bundle

    /// Each bundled series has its books and no front matter, which the
    /// bundle has no table for.
    func testEachBundledSeriesHasNoFrontMatter() throws {
        let bundled = BundledModuleDatabase.shared
        let names = try bundled.getBundledCommentarySeriesNames()
        XCTAssertFalse(names.isEmpty)
        for name in names {
            let book = try bundled.read { db in
                try (1...66).first { try BundledModuleDatabase.commentaryBook(seriesFull: name, bookNumber: $0, in: db) != nil }
            }
            let bookNumber = try XCTUnwrap(book, "\(name) has a book")
            let contents = try XCTUnwrap(try bundled.commentaryFrontMatterContents(seriesFull: name, bookNumber: bookNumber), name)
            XCTAssertEqual(contents.sections.count, 0, name)
            XCTAssertNil(contents.entryTitle, name)
        }
    }

    // MARK: 7. The panel's entry

    /// The entry takes the bundle's contents where they have front matter;
    /// where the bundle's volume has none, a volume installed under its
    /// series' name supplies its own, or the bundle's empty contents stand.
    func testTheEntryTakesAnInstalledVolumesFrontMatterOverTheBundles() {
        let empty = CommentaryFrontMatterContents(moduleID: "B", bookNumber: 43, seriesName: "S", volumeTitle: nil, sections: [])
        let full = Self.fixtureSections
        var asked = 0
        func user(_ contents: CommentaryFrontMatterContents?) -> () -> CommentaryFrontMatterContents? {
            { asked += 1; return contents }
        }
        XCTAssertEqual(CommentaryFrontMatterEntry.preferring(empty, else: user(full))?.moduleID, full.moduleID)
        XCTAssertEqual(CommentaryFrontMatterEntry.preferring(empty, else: user(nil))?.moduleID, "B")
        XCTAssertEqual(CommentaryFrontMatterEntry.preferring(nil, else: user(full))?.moduleID, full.moduleID)
        XCTAssertEqual(asked, 3)
        asked = 0
        let bundledFull = CommentaryFrontMatterContents(moduleID: "B", bookNumber: 43, seriesName: "S", volumeTitle: nil, sections: full.sections)
        XCTAssertEqual(CommentaryFrontMatterEntry.preferring(bundledFull, else: user(full))?.moduleID, "B")
        XCTAssertEqual(asked, 0, "the user's database isn't asked")
    }

    /// The panel's entry reads a series' volume of a book by the series'
    /// name, as a volume and in a series file: its module and its sections,
    /// and what a tap opens. A book the series lacks gives none; a 2.2
    /// volume, which has no front matter, gives contents with no sections
    /// and no entry.
    func testTheEntryReadsASeriesVolumeByItsName() async throws {
        let suffix = UUID().uuidString.prefix(6).uppercased()
        let volume = "FME\(suffix)", series = "FMF\(suffix)", older = "FMP\(suffix)"
        let volumeName = try await install(id: volume, series: false)
        let seriesName = try await install(id: series, series: true, oneRoot: true)
        let user = ModuleDatabase.shared

        let two = try XCTUnwrap(try user.commentaries.commentaryFrontMatterContents(seriesFull: volumeName, bookNumber: 43))
        XCTAssertEqual(two.moduleID, volume)
        XCTAssertEqual(two.sections.map(\.sectionID), ["intro", "author", "themes", "signs", "outline"])
        XCTAssertEqual(two.entryTitle, "Front Matter")
        let twoEntry = CommentaryFrontMatterEntry(request: CommentaryFrontMatterEntryRequest(series: volumeName, book: 43), contents: two)
        XCTAssertEqual(twoEntry.place, CommentaryFrontMatterPlace(moduleID: volume, bookNumber: 43, sectionID: nil))

        let one = try XCTUnwrap(try user.commentaries.commentaryFrontMatterContents(seriesFull: seriesName, bookNumber: 43))
        XCTAssertEqual(one.moduleID, series)
        XCTAssertEqual(one.sections.map(\.sectionID), ["intro", "author", "themes", "signs"])
        XCTAssertEqual(one.entryTitle, "Introduction to John")
        let oneEntry = CommentaryFrontMatterEntry(request: CommentaryFrontMatterEntryRequest(series: seriesName, book: 43), contents: one)
        XCTAssertEqual(oneEntry.place, CommentaryFrontMatterPlace(moduleID: series, bookNumber: 43, sectionID: "intro"))

        XCTAssertNil(try user.commentaries.commentaryFrontMatterContents(seriesFull: seriesName, bookNumber: 44))

        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let compiled = folder.appendingPathComponent("\(older).lamp")
        let olderName = "Front Matter Notes \(older)"
        _ = try LampModuleCompiler().compile(
            data: Data(#"""
                {"meta":{"schemaVersion":"2.2","id":"\#(older)","type":"commentary","seriesAbbrev":"FMN","seriesFull":"\#(olderName)","title":"John"},
                 "book":"John","bookNumber":43,
                 "chapters":[{"chapter":1,"verses":[{"sv":43001001,"commentary":{"text":"In the beginning."}}]}]}
                """#.utf8),
            sourceFilename: "\(older).json", destinationURL: compiled
        )
        try await Self.skipIfSyncing()
        installed.append(older)
        try await ModuleSyncManager.shared.importModuleFromFile(url: compiled, moduleType: .commentary)
        let none = try XCTUnwrap(try user.commentaries.commentaryFrontMatterContents(seriesFull: olderName, bookNumber: 43))
        XCTAssertEqual(none.moduleID, older)
        XCTAssertTrue(none.sections.isEmpty)
        XCTAssertNil(none.entryTitle)
        XCTAssertNil(CommentaryFrontMatterEntry(request: CommentaryFrontMatterEntryRequest(series: olderName, book: 43), contents: none).place)
    }
}

/// What a front-matter page draws and opens, apart from its read.
final class CommentaryFrontMatterViewTests: XCTestCase {
    private static func section(_ id: String, parent: String? = nil, depth: Int = 0, order: Int) -> LampCommentaryFrontMatterSection {
        LampCommentaryFrontMatterSection(
            moduleID: "M", bookNumber: 43, sectionID: id, parentSectionID: parent,
            title: id.capitalized, depth: depth, orderIndex: order
        )
    }

    private static let contents = CommentaryFrontMatterContents(
        moduleID: "M", bookNumber: 43, seriesName: "Notes", volumeTitle: "John",
        sections: [
            section("intro", order: 0),
            section("author", parent: "intro", depth: 1, order: 1),
            section("themes", parent: "intro", depth: 1, order: 2),
            section("signs", parent: "themes", depth: 2, order: 3),
            section("outline", order: 4),
        ]
    )

    /// A page lists every section below it, indented by how far below it
    /// they are; the list of all of them by how far below the top.
    func testTheListIndentsBySectionsBelow() {
        let below = CommentaryFrontMatterList.entries(Self.contents, below: "intro")
        XCTAssertEqual(below.map(\.section.sectionID), ["author", "themes", "signs"])
        XCTAssertEqual(below.map(\.level), [0, 0, 1])
        XCTAssertEqual(CommentaryFrontMatterList.entries(Self.contents, below: "themes").map(\.level), [0])
        let all = CommentaryFrontMatterList.entries(Self.contents, below: nil)
        XCTAssertEqual(all.map(\.level), [0, 1, 1, 2, 0])

        // A section nested deep is indented no further than four steps.
        let deep = CommentaryFrontMatterContents(
            moduleID: "M", bookNumber: 43, seriesName: "Notes", volumeTitle: "John",
            sections: (0..<8).map { Self.section("s\($0)", parent: $0 == 0 ? nil : "s\($0 - 1)", depth: $0, order: $0) }
        )
        let entries = CommentaryFrontMatterList.entries(deep, below: nil)
        XCTAssertEqual(entries.map(\.level), Array(0..<8))
        XCTAssertEqual(entries.map(\.indent), [0, 1, 2, 3, 4, 4, 4, 4])
    }

    /// A passage tapped on a page opens at its citation, with the page's
    /// others to step through; one naming its translation opens alone.
    func testAPassageOpensAtItsCitationAmongThePages() throws {
        let citations = [
            CommentaryBlockCitation(reference: 43_020_031, endReference: nil, text: "20:31"),
            CommentaryBlockCitation(reference: 43_002_011, endReference: nil, text: "2:11"),
            CommentaryBlockCitation(reference: 43_002_001, endReference: 43_002_011, text: "2:1-11"),
        ]
        let state = CommentaryFrontMatterPageView.preview(sv: 43_002_011, ev: nil, translationID: nil, citations: citations)
        XCTAssertEqual(state.allItems.count, 3)
        XCTAssertEqual(state.currentIndex, 1)
        guard case .verse(let start, let end, _, _) = state.currentItem.type else { return XCTFail("a verse") }
        XCTAssertEqual(start, 43_002_011)
        XCTAssertNil(end)

        let ranged = CommentaryFrontMatterPageView.preview(sv: 43_002_001, ev: 43_002_011, translationID: nil, citations: citations)
        XCTAssertEqual(ranged.currentIndex, 2)

        let named = CommentaryFrontMatterPageView.preview(sv: 43_002_011, ev: nil, translationID: "KJV", citations: citations)
        XCTAssertEqual(named.allItems.count, 1)
        guard case .verse(_, _, _, let translation) = named.currentItem.type else { return XCTFail("a verse") }
        XCTAssertEqual(translation, "KJV")

        let uncited = CommentaryFrontMatterPageView.preview(sv: 43_001_001, ev: nil, translationID: nil, citations: citations)
        XCTAssertEqual(uncited.allItems.count, 1)
    }

    /// Each title of a page's trail links to its own section, and no other
    /// link is taken for one.
    func testTheTrailLinksEachSectionAbove() throws {
        let trail = Self.contents.ancestors(of: "signs")
        let text = CommentaryFrontMatterPageBody.trailText(trail)
        XCTAssertEqual(String(text.characters), "INTRO  ›  THEMES")
        let links = text.runs.compactMap(\.link)
        XCTAssertEqual(links.compactMap(CommentaryFrontMatterPageBody.trailIndex(in:)), [0, 1])
        XCTAssertNil(CommentaryFrontMatterPageBody.trailIndex(in: try XCTUnwrap(URL(string: "lampbible://verse/43002011"))))
        XCTAssertNil(CommentaryFrontMatterPageBody.trailIndex(in: try XCTUnwrap(URL(string: "https://section/1"))))
    }
}

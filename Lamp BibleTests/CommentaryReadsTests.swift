import Foundation
import GRDB
import LampCore
import LampModuleKit
import XCTest
@testable import Lamp_Bible

final class CommentaryReadsTests: XCTestCase {
    private func conversion(_ store: ModuleDatabase) -> LibraryConversion {
        LibraryConversion(database: store, phone: store.phone, support: store.documentsURL.appendingPathComponent("Support"),
                          kinds: [.commentary], exceptionDefaults: conversionDefaults(), availableBytes: { _ in .max })
    }

    private func convert(_ store: ModuleDatabase, fetching server: LibraryServer? = nil) async throws {
        if let server {
            let bundle = await server.file(LampSyncSettingsStore.path)
            let manifest = try LampSyncSettingsBundle.decode(XCTUnwrap(bundle).data).manifest
            await conversion(store).run(.init(source: UserModulesFixture.source, storage: LibraryServerStorage(server: server),
                                               manifest: manifest))
            let paths = await server.fetches
            XCTAssertEqual(paths.sorted(), ["Commentaries/beginnings.lamp", "Commentaries/origins.lamp"])
        } else {
            await conversion(store).run(nil)
        }
        XCTAssertTrue(store.isClaimed(.commentary))
        try store.write { db in
            try db.execute(sql: """
                DELETE FROM commentary_units;
                DELETE FROM commentary_front_matter;
                DELETE FROM commentary_books;
                DELETE FROM modules WHERE type = 'commentary';
                DELETE FROM commentary_series;
                """)
        }
    }

    func testAMovedCommentaryKeepsItsSeriesName() async throws {
        try await checkMovedSeries(includeExodus: true, titles: ["Genesis", "Exodus"], expectedName: "Origins")
    }

    func testAMovedSingleBookSeriesKeepsItsBookTitle() async throws {
        try await checkMovedSeries(includeExodus: false, titles: ["Genesis"], expectedName: "Genesis")
    }

    private func checkMovedSeries(includeExodus: Bool, titles: [String], expectedName: String) async throws {
        let store = try UserModulesFixture.empty(in: self)
        let manager = ModuleSyncManager(database: store)
        let series = try UserModulesFixture.compileSeries(
            in: store.fileURL.deletingLastPathComponent(), includeExodus: includeExodus
        )
        let document = try await ModuleSyncManager.readDocument(at: series.outputURL)
        try UserModulesFixture.copy(series, into: store)

        try await convert(store)
        let books = try store.commentaries.getCommentaryBooks(moduleId: document.id)
        XCTAssertEqual(books.map(\.title), titles)
        let module = try XCTUnwrap(store.commentaries.getModule(id: document.id))
        XCTAssertEqual(module.name, expectedName)
        XCTAssertEqual(module.description, "Origins")
        let importedName = await manager.existingModuleName(of: document)
        XCTAssertEqual(importedName, expectedName)
    }

    // Normalize only registry dates/digests and core's file-local row IDs.
    private func answers(_ store: ModuleDatabase) async throws -> [Data] {
        let reads = store.commentaries
        let encoder = JSONEncoder()
        encoder.outputFormatting = .sortedKeys
        let ids = try reads.commentaryIDs()
        XCTAssertEqual(ids, ["beginnings", "origins"])
        let shelf = LampCommentaryShelf(try reads.shelfModules().map(\.module))
        XCTAssertEqual(shelf.sections.map(\.title), ["First things", "Origins"])
        XCTAssertEqual(shelf.sections.last?.rows.first?.frontMatterBooks, [2])
        let series = try reads.getAllCommentarySeries()
        XCTAssertEqual(series.map(\.id), ["origins"])
        // Written out: the fetched and the rebuilt file are read by the same code.
        let origins = try XCTUnwrap(series.first)
        XCTAssertEqual([origins.name, origins.abbreviation, origins.seriesDescription, origins.editor, origins.publisher,
                        origins.testament, origins.language, origins.website],
                       ["Origins", "OR", "Studies in Genesis", "A. Reader", "Study Press", "OT", "en",
                        "https://fixture.invalid/origins"])
        XCTAssertEqual(try encoder.encode(reads.getCommentarySeries(id: "origins")), try encoder.encode(series.first))
        XCTAssertEqual(try reads.getModulesForSeries(seriesId: "origins").map(\.id), ["origins"])
        let grouped = try reads.getCommentaryBooksForSeries(seriesId: "origins")
        XCTAssertEqual(grouped.map(\.id), ["origins:1", "origins:2"])
        let books = try reads.getAllCommentaryBooks()
        XCTAssertEqual(books.count, 3)
        let names = try reads.getCommentarySeriesNames(onUnavailable: { XCTFail("Skipped a commentary") })
        XCTAssertEqual(names, ["First things", "Origins"])
        var answer = try [encoder.encode(series), encoder.encode(books), encoder.encode(grouped)]
        let modules = try reads.getAllModules()
        XCTAssertEqual(modules.map(\.id), ids)
        XCTAssertEqual(modules.map { [$0.name, $0.description, $0.author, $0.seriesFull, $0.seriesAbbrev, $0.seriesId, $0.filePath] }, [
            ["Beginnings", "First things", nil, "First things", "FT", nil, "beginnings.lamp"],
            ["Origins", "Origins", "J. Smith", nil, nil, "origins", "origins.lamp"]
        ])
        XCTAssertEqual(try store.registry.getAllModules(type: .commentary).map(\.id), ids)
        XCTAssertEqual(try store.registry.getAllModules().filter { $0.type == .commentary }.map(\.id), ids)
        let search = ModuleSearch(database: store)
        let choices = search.getSearchableModules().filter { !$0.isBundled && $0.type == .commentary }
        XCTAssertEqual(choices.map(\.seriesFull), names)
        for (id, number, name) in [("beginnings", 1, "First things"), ("origins", 2, "Origins")] {
            let volumes = try reads.getCommentaryBooks(moduleId: id)
            XCTAssertEqual(try encoder.encode(volumes), try encoder.encode(books.filter { $0.moduleId == id }))
            let book = try XCTUnwrap(reads.getCommentaryBook(moduleId: id, bookNumber: number))
            XCTAssertEqual(try encoder.encode(book), try encoder.encode(volumes.last))
            var module = try XCTUnwrap(reads.getModule(id: id))
            if id == "beginnings" { XCTAssertEqual(module.name, "Beginnings") }
            XCTAssertEqual(try encoder.encode(module), try encoder.encode(store.registry.getModule(id: id)))
            XCTAssertEqual(try encoder.encode(module), try encoder.encode(modules.first { $0.id == id }))
            XCTAssertTrue(try store.registry.contains(id: id))
            XCTAssertTrue(try store.registry.allIDs().contains(id))
            let tables = try reads.recordTables(id: id)
            XCTAssertEqual(tables.first { $0.name == "commentary_books" }?.rows.count, volumes.count)
            let info = ModuleInfo.read(DisplayModule(from: module), storage: nil, database: store)
            XCTAssertTrue(info.details.contains { $0.label == "Module File" })
            module.createdAt = nil
            module.updatedAt = nil
            module.lastSynced = nil
            module.fileHash = nil
            answer.append(try encoder.encode(module))

            let reference = number * 1_000_000 + 1_001
            let units = try reads.getCommentaryUnitsForVerse(moduleId: id, verseId: reference)
            let range = try reads.getCommentaryUnitsForVerseRange(moduleId: id, startVerse: reference, endVerse: reference + 1)
            let sections = try reads.getCommentaryUnitsByType(moduleId: id, unitType: .section)
            XCTAssertFalse(units.isEmpty)
            XCTAssertEqual(range.map(\.id), units.map(\.id))
            XCTAssertTrue(sections.contains { $0.id == units.first?.id })
            answer += try [encoder.encode(units), encoder.encode(sections)]
            let panel = try XCTUnwrap(reads.commentaryPanelPages(
                seriesFull: name, bookNumber: number, chapters: .numbered(1...1), moduleID: nil
            ))
            let exact = try reads.commentaryPanelPages(
                seriesFull: name, bookNumber: number, chapters: .numbered(1...1), moduleID: LampExactID(id)
            )
            XCTAssertEqual(exact?.book.moduleId, id)
            XCTAssertEqual(panel.book.moduleId, id)
            let panelUnits = panel.pages.flatMap(\.units)
            XCTAssertEqual(panelUnits.map(\.title), units.map(\.title))
            let panelIDs = panelUnits.map { module.seriesId != nil ? $0.id : $0.unitID }
            XCTAssertEqual(panelIDs, units.map(\.id))
            answer.append(try encoder.encode(panelIDs))
            let place = CommentaryFrontMatterPlace(moduleID: id, bookNumber: number, sectionID: "places")
            let contents = try XCTUnwrap(reads.commentaryFrontMatterContents(
                seriesFull: name, bookNumber: number, moduleID: nil
            ))
            let entry = try reads.commentaryFrontMatterContents(
                seriesFull: name, bookNumber: number, moduleID: LampExactID(id)
            )
            XCTAssertEqual(entry?.moduleID, id)
            XCTAssertEqual(contents.sections.map(\.sectionID), ["intro", "places"])
            guard case .page(let page)? = try reads.commentaryFrontMatter(place, fontSize: 17) else {
                throw Missing.page
            }
            XCTAssertEqual(page.section.sectionID, "places")
            let front = LampApplicationLink.commentaryFrontMatter(moduleID: id, book: number, sectionID: "places", anchor: nil)
            guard case .frontMatter(let opened)? = try reads.opening(front, fontSize: 17) else { throw Missing.link }
            XCTAssertEqual(opened, place)
            let link = LampApplicationLink.commentaryPassage(moduleID: id, reference: reference, endReference: nil,
                                                             suffix: nil, unit: "opening", anchor: nil)
            guard case .note(let note)? = try reads.opening(link, fontSize: 17) else { throw Missing.link }
            XCTAssertEqual(note.unit.title, units.first?.title)
            let linked = ReaderFootnoteText.LinkedModule(kind: .commentary(bookNumber: number), moduleID: id)
            let held = await ReaderFootnoteText.installed([linked], user: store)
            XCTAssertEqual(held, [linked])
            XCTAssertEqual(try reads.media(moduleID: id).map(\.filename), ["map.png"])
            let installed = try LampBookMediaFiles.installURL(
                forCommentaryRemotePath: "CommentaryMedia/\(id)/map.png",
                ids: .init(commentaries: reads.commentaryIDs(), remotePaths: []),
                folders: ModuleMediaStorage(database: store, forInstallation: true).commentaryFolders(for:among:)
            )
            for media in [panel.media, page.media, note.drawn.media] {
                XCTAssertEqual(media.byID["map"]?.filename, "map.png")
                let folders = try XCTUnwrap(media.folders)
                let image = try XCTUnwrap(LampBookMediaFiles.url(for: "map.png", in: folders))
                XCTAssertEqual(image.standardizedFileURL, installed?.standardizedFileURL)
                answer.append(try Data(contentsOf: image))
            }
            let filter = ModuleSearchFilter(types: [.commentary], moduleIds: [id])
            let found = try await search.search(query: number == 1 ? "First" : "Egypt", filter: filter)
            let hit = try XCTUnwrap(found.first)
            XCTAssertEqual(hit.moduleId, id)
            let unit = try reads.getCommentaryUnit(moduleId: id, id: hit.id)
            XCTAssertEqual(unit?.id, units.first?.id)
            let frontHits = try await search.search(query: "Places", filter: filter)
            XCTAssertEqual(frontHits.first?.frontMatterPlace, place)
            answer += try [encoder.encode(unit), encoder.encode([hit.id, hit.title, hit.snippet])]
        }
        let parents = try reads.getCommentaryUnitsForVerse(moduleId: "origins", verseId: 1_001_001)
        let parent = try XCTUnwrap(parents.first { $0.title == "Creation" })
        let children = try reads.getChildCommentaryUnits(parentId: parent.id)
        XCTAssertEqual(children.first?.title, "The week")
        answer += try [encoder.encode(parents), encoder.encode(children)]
        let sources = try reads.searchDatabases(filter: .default)
        XCTAssertEqual(sources.count, 2)
        var searched: [String] = []
        for source in sources { try source.read { searched += try source.modules($0).map(\.id) } }
        XCTAssertEqual(searched, ids)
        return answer
    }

    private enum Missing: Error { case page, link }

    func testEveryReadAfterFetchAndRebuild() async throws {
        var found: [[Data]] = []
        for fetch in [true, false] {
            let (store, server, _) = try await UserModulesFixture.agreed(in: self)
            try await convert(store, fetching: fetch ? server : nil)
            let files = try await store.phone.library.installedModuleFiles()
            XCTAssertEqual(files.map(\.module.id).sorted(), ["beginnings", "origins"])
            for file in files {
                let id = file.module.id
                try store.phone.read(moduleID: id, kind: .commentary) { db in
                    let row = try XCTUnwrap(Row.fetchOne(db, sql: "SELECT * FROM module_format"))
                    XCTAssertEqual(row["module_id"] as String, id)
                    XCTAssertEqual(row["module_type"] as String, "commentary")
                    XCTAssertEqual(row["format_version"] as String, LampModuleCompiler.formatVersion)
                    XCTAssertEqual(try db.tableExists("series_meta"), id == "origins")
                }
            }
            found.append(try await answers(store))
        }
        XCTAssertEqual(found[0], found[1])
    }

    @MainActor func testToolPanelAndPagesLeaveMain() async throws {
        let store = try UserModulesFixture.settled(in: self)
        try await convert(store)
        XCTAssertThrowsError(try store.commentaries.getCommentarySeriesNames()) { XCTAssertTrue($0 is PhoneLibrary.ReadError) }
        let list = await ToolPanelView.commentarySeriesList(bundled: .shared, user: store)
        XCTAssertTrue(list.names.contains("Origins"))
        let request = CommentaryPanelRequest(series: "Origins", book: 2, chapters: .numbered(1...1), fontSize: 17)
        let rows = await ToolPanelView.readCommentaryRows(request, bundled: .shared, user: store)
        XCTAssertEqual(rows?.1.first?.unit.title, "Egypt")
        let entry = await ToolPanelView.readCommentaryFrontMatterEntry(.init(series: "Origins", book: 2), bundled: .shared, user: store)
        XCTAssertEqual(entry?.contents?.moduleID, "origins")
        let place = CommentaryFrontMatterPlace(moduleID: "origins", bookNumber: 2, sectionID: "places")
        let page = await CommentaryFrontMatterPages.read(.init(place: place, fontSize: 17), bundled: .shared, user: store)
        guard case .page? = page else { return XCTFail("No page") }
        let link = LampApplicationLink.commentaryFrontMatter(moduleID: "origins", book: 2, sectionID: "places", anchor: nil)
        guard case .frontMatter(let target) = try await CommentaryLinkOpener.read(link, fontSize: 17, user: store) else {
            return XCTFail("No link")
        }
        XCTAssertEqual(target, place)
    }

    func testPhoneCommentaryShelf() async throws {
        let store = try UserModulesFixture.empty(in: self)
        try store.write { db in
            for (id, books, series) in [("all", Array(1...67), nil), ("one", [1], "Origins"),
                                        ("single", [67], nil)] {
                try Module(id: id, type: .commentary, name: id, filePath: id + ".lamp").insert(db)
                for book in books {
                    try CommentaryBook(moduleId: id, bookNumber: book, seriesFull: series).insert(db)
                }
            }
        }
        try await convert(store)
        let loaded = try await PhoneCommentaries.load(database: store)
        XCTAssertEqual(loaded.shelf.sections.map(\.title), ["Whole Bible", "Origins", "Single Volumes"])
        let rows = loaded.shelf.sections.flatMap(\.rows)
        XCTAssertEqual(rows.map(\.moduleID), ["all", "one", "single"])
        XCTAssertEqual(rows.first?.coverageLine, "Whole Bible with Apocrypha")
        XCTAssertEqual(rows.last?.books, [67])
        let empty = try await UserModulesFixture.claimed(in: self)
        let none = try await PhoneCommentaries.load(database: empty)
        XCTAssertTrue(none.shelf.sections.isEmpty)

        let picker = await ToolPanelView.commentarySeriesList(bundled: .shared, user: store)
        XCTAssertFalse(picker.failed)
        XCTAssertEqual(picker.names, [
            "OpenBible.info Bible Cross References", "Treasury of Scripture Knowledge, Enhanced v1.2", "Origins",
        ])
    }

    @MainActor
    func testPerBookSeriesFollowsReaderToExodus() async throws {
        let store = try UserModulesFixture.empty(in: self)
        try store.write { db in
            for (id, book) in [("Genesis", 1), ("Exodus", 2)] {
                try Module(id: id, type: .commentary, name: id, filePath: id + ".lamp").insert(db)
                try CommentaryBook(moduleId: id, bookNumber: book, seriesFull: "Origins").insert(db)
                try CommentaryUnit(moduleId: id, book: book, chapter: 1, sv: book * 1_000_000 + 1_001,
                                   unitType: .section, title: id).insert(db)
            }
        }
        try await convert(store)
        let shelf = try await PhoneCommentaries.load(database: store).shelf
        let genesis = try XCTUnwrap(shelf.sections.first?.rows.first)
        XCTAssertEqual(genesis.moduleID, "Genesis")
        let suite = TemporaryDefaults()
        suite.defaults.set("previous", forKey: "selectedCommentaryModuleID")
        let pane = PhoneStudyPane(defaults: suite.defaults, aiEnabled: false)
        pane.showCommentary(.init(row: genesis, in: shelf))
        XCTAssertNil(pane.commentaryModuleID)
        XCTAssertNil(suite.defaults.string(forKey: "selectedCommentaryModuleID"))
        let series = try XCTUnwrap(suite.defaults.string(forKey: "selectedCommentarySeries"))
        let request = CommentaryPanelRequest(moduleID: pane.commentaryModuleID, series: series,
                                             book: 2, chapters: .numbered(1...1), fontSize: 17)
        let rows = await ToolPanelView.readCommentaryRows(request, bundled: .shared, user: store)
        XCTAssertEqual(rows?.1.first?.unit.moduleID, "Exodus")
    }

    @MainActor
    func testOverlappingVolumePrefersSelectionThenFallsBackToSeries() async throws {
        let store = try UserModulesFixture.settled(in: self)
        try store.write { db in
            try db.execute(sql: "UPDATE commentary_books SET series_full = 'Origins' WHERE module_id = 'beginnings'")
        }
        try await convert(store)
        let shelf = try await PhoneCommentaries.load(database: store).shelf
        let genesis = try XCTUnwrap(shelf.sections.flatMap(\.rows).first { $0.moduleID == "beginnings" })
        let suite = TemporaryDefaults()
        let pane = PhoneStudyPane(defaults: suite.defaults, aiEnabled: false)
        pane.showCommentary(.init(row: genesis, in: shelf))
        XCTAssertEqual(pane.commentaryModuleID, genesis.id)
        let restored = PhoneStudyPane(defaults: suite.defaults, aiEnabled: false)
        let lock = try XCTUnwrap(restored.commentaryModuleID)
        XCTAssertEqual(lock, genesis.id)
        for (book, expected) in [(1, "beginnings"), (2, "origins")] {
            let request = CommentaryPanelRequest(moduleID: lock, series: "Origins", book: book,
                                                 chapters: .numbered(1...1), fontSize: 17)
            let rows = await ToolPanelView.readCommentaryRows(request, bundled: .shared, user: store)
            XCTAssertEqual(rows?.1.first?.unit.moduleID, expected)
            let front = await ToolPanelView.readCommentaryFrontMatterEntry(
                .init(moduleID: lock, series: request.series, book: book), bundled: .shared, user: store
            )
            XCTAssertEqual(front?.contents?.moduleID, expected)
        }
        let combined = try XCTUnwrap(shelf.sections.flatMap(\.rows).first { $0.moduleID == "origins" })
        restored.showCommentary(.init(row: combined, in: shelf))
        XCTAssertEqual(restored.commentaryModuleID, combined.id)
        let chosen = restored.commentaryModuleID
        let (panel, front) = try await Task.detached {
            let reads = store.commentaries
            return (try reads.commentaryPanelPages(seriesFull: "Origins", bookNumber: 1,
                                                   chapters: .numbered(1...1), moduleID: chosen)?.book.moduleId,
                    try reads.commentaryFrontMatterContents(seriesFull: "Origins", bookNumber: 1, moduleID: chosen)?.moduleID)
        }.value
        XCTAssertEqual(panel, "origins")
        XCTAssertEqual(front, "origins")
        restored.followCommentarySeries()
        XCTAssertNil(PhoneStudyPane(defaults: suite.defaults, aiEnabled: false).commentaryModuleID)
    }

    #if DEBUG
    /// A read by a series' name opens the volumes in the order of their IDs
    /// and stops at the one with the book, and each stays open for the next.
    /// With a volume chosen, only its own file is opened.
    func testASeriesReadOpensNoVolumePastTheOneWithTheBook() async throws {
        let store = try UserModulesFixture.empty(in: self)
        try store.write { db in
            for book in 1...8 {
                let id = "volume-\(10 + book)"
                try Module(id: id, type: .commentary, name: id, filePath: id + ".lamp").insert(db)
                try CommentaryBook(moduleId: id, bookNumber: book, seriesFull: "Set").insert(db)
                try CommentaryUnit(moduleId: id, book: book, chapter: 1, sv: book * 1_000_000 + 1_001,
                                   unitType: .section, title: id).insert(db)
            }
        }
        try await convert(store)
        let reopened = try ModuleDatabase(at: store.fileURL), phone = reopened.phone
        func opens(_ book: Int, moduleID: String? = nil) throws -> Int {
            let before = phone.openCount
            let read = try reopened.commentaries.commentaryPanelPages(
                seriesFull: "Set", bookNumber: book, chapters: .numbered(1...1), moduleID: moduleID.map(LampExactID.init)
            )
            XCTAssertEqual(read?.pages.first?.units.map(\.title), ["volume-\(10 + book)"])
            return phone.openCount - before
        }
        XCTAssertEqual(try opens(8, moduleID: "volume-18"), 1)
        XCTAssertEqual(try opens(5), 5)
        XCTAssertEqual(try opens(5), 0)
        XCTAssertEqual(try opens(7), 2)
    }
    #endif

    func testBundledSeriesFallbackForMissingBook() throws {
        let bundled = BundledModuleDatabase.shared
        let series = "OpenBible.info Bible Cross References"
        let lock = LampExactID("other-volume")
        let panel = try bundled.commentaryPanelPages(seriesFull: series, bookNumber: 2,
                                                     chapters: .numbered(1...1), moduleID: lock)
        let book = try XCTUnwrap(panel?.book)
        XCTAssertEqual(book.bookNumber, 2)
        let front = try bundled.commentaryFrontMatterContents(seriesFull: series, bookNumber: 2, moduleID: lock)
        XCTAssertEqual(front?.moduleID, book.moduleId)
    }

    func testCommentaryWithoutSeriesOpensByModule() async throws {
        let store = try UserModulesFixture.settled(in: self)
        try store.write { db in
            try db.execute(sql: "UPDATE commentary_books SET series_full = NULL WHERE module_id = 'beginnings'")
        }
        try await convert(store)
        let shelf = try await PhoneCommentaries.load(database: store).shelf
        let row = try XCTUnwrap(shelf.sections.flatMap(\.rows).first { $0.moduleID == "beginnings" })
        XCTAssertNil(row.series)
        XCTAssertEqual(row.abbreviation, "FT")
        XCTAssertTrue(PhoneCommentaries.Selection(row: row, in: shelf).lockToModule)
        let request = CommentaryPanelRequest(moduleID: row.id, series: row.name,
                                             book: 1, chapters: .numbered(1...1), fontSize: 17)
        let rows = await ToolPanelView.readCommentaryRows(request, bundled: .shared, user: store)
        XCTAssertEqual(rows?.1.first?.unit.moduleID, "beginnings")
        let front = await ToolPanelView.readCommentaryFrontMatterEntry(
            .init(moduleID: request.moduleID, series: request.series, book: 1), bundled: .shared, user: store
        )
        XCTAssertEqual(front?.contents?.moduleID, "beginnings")
    }

    func testSelectionRequiresCompleteNonemptyList() {
        typealias List = ToolPanelView.SeriesList
        XCTAssertNil(List(names: [], failed: false).replacement(for: "Saved", preferred: nil))
        let names = ["First", "Preferred"]
        XCTAssertNil(List(names: names, failed: true).replacement(for: "Saved", preferred: "Preferred"))
        let complete = List(names: names, failed: false)
        XCTAssertNil(complete.replacement(for: "First", preferred: "Preferred"))
        XCTAssertEqual(complete.replacement(for: "Missing", preferred: "Preferred"), "Preferred")
        XCTAssertEqual(complete.replacement(for: "Missing", preferred: nil), "First")
    }

    func testRetryOnlyOnFailureAndOnlyOnce() throws {
        var attempts = 0
        let value = try CommentaryReadRetry.once("link") {
            attempts += 1
            if attempts == 1 { throw Missing.link }
            return "note"
        }
        XCTAssertEqual(value, "note")
        XCTAssertEqual(attempts, 2)
        attempts = 0
        XCTAssertThrowsError(try CommentaryReadRetry.once("link") { () -> Void in
            attempts += 1
            throw Missing.link
        })
        XCTAssertEqual(attempts, 2)
        attempts = 0
        XCTAssertThrowsError(try CommentaryReadRetry.once("link") { () -> Void in
            attempts += 1
            throw CancellationError()
        }) { XCTAssertTrue($0 is CancellationError) }
        XCTAssertEqual(attempts, 1)
    }

    private func origins(_ store: ModuleDatabase, source: String?) throws -> LibraryConversionPreflight.ModuleCheck {
        let reports = try LibraryConversionPreflight.read(store, kind: .commentary, source: source, availableBytes: .max)
        return try XCTUnwrap(reports.first?.modules.first { $0.id == "origins" })
    }

    func testFetchSkipsOnlyRebuildChecks() async throws {
        let (store, server, _) = try await UserModulesFixture.agreed(in: self)
        try store.write { db in
            try db.execute(sql: "UPDATE commentary_units SET parent_id = 'another:parent' WHERE module_id = 'origins'")
        }
        let fetch = try origins(store, source: UserModulesFixture.source)
        XCTAssertFalse(fetch.noRecord)
        XCTAssertTrue(fetch.blockers.isEmpty)
        for source in [nil, "webdav:https://other.invalid/Lamp|reader"] {
            let rebuild = try origins(store, source: source)
            XCTAssertEqual(rebuild.noRecord, source != nil)
            XCTAssertTrue(rebuild.blockers.contains(.notRebuildable))
            XCTAssertEqual(rebuild.missingColumn, "commentary_units.parent_id")
        }
        try await convert(store, fetching: server)
    }

    func testWrongSeriesRegistrationBlocksFetchAndRebuild() async throws {
        let (store, _, _) = try await UserModulesFixture.agreed(in: self)
        try store.write { db in
            try db.execute(sql: """
                INSERT INTO commentary_series(id, name, abbreviation) VALUES ('other', 'Other', 'OT');
                UPDATE modules SET series_id = 'other' WHERE id = 'origins';
                """)
        }
        for source in [nil, UserModulesFixture.source] {
            let check = try origins(store, source: source)
            XCTAssertTrue(check.blockers.contains(.notRebuildable))
            XCTAssertEqual(check.missingColumn, "modules.series_id")
        }
    }

    func testRebuildRejectsArbitraryUnitAndSectionPrefixes() throws {
        let store = try UserModulesFixture.settled(in: self)
        try store.write { db in
            for table in ["commentary_units", "commentary_front_matter"] {
                for column in ["id", "parent_id"] {
                    try db.execute(sql: "SAVEPOINT bad_key")
                    try db.execute(sql: """
                        UPDATE \(table) SET \(column) = 'another:' || substr(\(column), 9)
                        WHERE module_id = 'origins' AND \(column) IS NOT NULL
                        """)
                    XCTAssertGreaterThan(db.changesCount, 0)
                    XCTAssertEqual(try ModuleRebuild.missingCommentaryColumn("origins", in: db, schema: "main"),
                                   "\(table).\(column)")
                    try db.execute(sql: "ROLLBACK TO bad_key; RELEASE bad_key")
                }
            }
        }
    }

    func testSeriesLookupsRejectAnotherModulesPrefix() async throws {
        let store = try UserModulesFixture.settled(in: self)
        try await convert(store)
        let reads = store.commentaries
        let units = try reads.getCommentaryUnitsForVerse(moduleId: "origins", verseId: 1_001_001)
        let parent = try XCTUnwrap(units.first { $0.title == "Creation" })
        XCTAssertEqual(try reads.getCommentaryUnit(moduleId: "origins", id: parent.id)?.title, "Creation")
        XCTAssertEqual(try reads.getChildCommentaryUnits(parentId: parent.id).first?.title, "The week")
        let wrong = "another:" + parent.id.dropFirst("origins:".count)
        XCTAssertNil(try reads.getCommentaryUnit(moduleId: "origins", id: wrong))
        XCTAssertTrue(try reads.getChildCommentaryUnits(parentId: wrong).isEmpty)
    }

    func testInstalledSeriesUsesMetadataRegardlessOfRowID() async throws {
        let store = try UserModulesFixture.settled(in: self)
        try await convert(store)
        try await UserModulesFixture.alter("origins", in: store) { try $0.execute(sql: "UPDATE series_meta SET id = 'different'") }
        let reads = store.commentaries
        XCTAssertEqual(try reads.getCommentarySeries(id: "origins")?.name, "Origins")
        XCTAssertEqual(try reads.getAllCommentarySeries().map(\.id), ["origins"])
        XCTAssertEqual(try reads.getCommentarySeriesNames(), ["First things", "Origins"])
        XCTAssertEqual(try reads.getModule(id: "origins")?.seriesId, "origins")
        let book = try XCTUnwrap(reads.getCommentaryBook(moduleId: "origins", bookNumber: 2))
        XCTAssertEqual(book.id, "origins:2")
        XCTAssertEqual(book.moduleId, "origins")
        XCTAssertEqual(book.seriesFull, "Origins")
    }

    func testAnotherModulesPrefixSetsAsideOnlyTheAffectedModule() async throws {
        let store = try UserModulesFixture.settled(in: self)
        try store.write { try $0.execute(sql: "UPDATE commentary_units SET parent_id = 'another:parent' WHERE module_id = 'origins'") }
        await conversion(store).run(nil)
        XCTAssertTrue(store.isClaimed(.commentary))
        XCTAssertEqual(try store.phone.installedModules().map(\.module.id), ["beginnings"])
        do {
            try await ModuleRebuild.withDatabase(kind: .commentary, moduleID: "origins", from: store.fileURL) { _ in
                XCTFail("Allowed another module's prefix")
            }
        } catch ModuleRebuild.Failure.notRebuildable(.commentary, "origins", "commentary_units.parent_id") {}
    }

    func testSeriesWithoutFormatCannotPassVerification() async throws {
        let store = try UserModulesFixture.settled(in: self)
        try await ModuleRebuild.withDatabase(kind: .commentary, moduleID: "origins", from: store.fileURL) {
            _ = try await store.phone.library.installReporting(compiledDatabaseAt: $0)
        }
        try await store.phone.load()
        func verify() throws {
            try ConversionInventory.checkCounts(in: store, phone: store.phone, kind: .commentary, id: "origins")
        }
        try verify()
        let url = try XCTUnwrap(store.phone.library.installedDatabaseURL(moduleID: "origins"))
        let writer = try DatabaseQueue(path: url.path)
        try await writer.write { try $0.execute(sql: "DROP TABLE module_format") }
        try writer.close()
        // Publish the changed file identity. Otherwise PhoneLibrary rejects
        // the replacement before conversion can check the missing table.
        let files = try store.phone.installedModules()
        try await store.phone.load { files }
        do {
            try verify()
            XCTFail("Accepted a series without module_format")
        } catch LibraryConversion.Failure.identity {}
    }

    func testChangedSeriesMetadataBlocksFlip() async throws {
        let store = try UserModulesFixture.settled(in: self)
        var job = conversion(store)
        var reached = false
        job.hook = { step in
            if step == .beforeFlip {
                reached = true
                try store.write { try $0.execute(sql: "UPDATE commentary_series SET editor = 'New'") }
            }
        }
        await job.run(nil)
        XCTAssertTrue(reached)
        XCTAssertFalse(store.isClaimed(.commentary))
    }

    func testTiesExactIDsAndLostFiles() async throws {
        for damage in [false, true] {
            let store = try UserModulesFixture.settled(in: self)
            try store.write { db in
                try db.execute(sql: """
                    INSERT INTO modules(id, type, name, file_path) VALUES ('Café', 'commentary', 'Beginnings', 'Café.lamp');
                    INSERT INTO commentary_books(id, module_id, book_number, series_full, title)
                    VALUES ('other', 'Café', 1, 'First things', 'Beginnings');
                    INSERT INTO commentary_units(id, module_id, book, chapter, sv, unit_type, title, search_text, footnotes_text)
                    VALUES ('Café', 'Café', 1, 1, 1001001, 'section', 'First things', 'Compare Mark 1.', '');
                    """)
            }
            let filter = ModuleSearchFilter(types: [.commentary], moduleIds: ["Café", "beginnings"])
            let search = ModuleSearch(database: store)
            func check(_ expected: [String]) async throws {
                let reads = store.commentaries
                XCTAssertEqual(try reads.getAllModules().map(\.id), expected + ["origins"])
                XCTAssertEqual(try reads.getAllCommentaryBooks().prefix(expected.count).map(\.moduleId), expected)
                XCTAssertEqual(try reads.commentaryPanelPages(seriesFull: "First things", bookNumber: 1,
                                                              chapters: .numbered(1...1))?.book.moduleId, expected.first)
                XCTAssertEqual(try reads.searchDatabases(filter: filter).count, expected.count)
                let hits = try await search.search(query: "first", filter: filter)
                XCTAssertEqual(hits.map(\.moduleId), expected)
                let page = try await search.searchByKind(query: "first", filter: filter, limit: 1)
                XCTAssertEqual(page.results.first?.moduleId, expected.first)
                XCTAssertEqual(page.moreIn, expected.count == 1 ? [] : [.commentary])
                XCTAssertNil(try reads.getCommentaryBook(moduleId: "Cafe\u{301}", bookNumber: 1))
                XCTAssertNil(try reads.getCommentaryBook(moduleId: "beginnings\u{0}x", bookNumber: 1))
                XCTAssertTrue(try reads.searchDatabases(filter: .init(moduleIds: ["Cafe\u{301}"])).isEmpty)
            }
            try await convert(store)
            let files = try store.phone.installedModules().sorted { $0.module.id > $1.module.id }
            try await store.phone.load { files }
            try await check(["Café", "beginnings"])
            XCTAssertNil(try store.commentaries.getCommentaryUnit(moduleId: "Café", id: "Cafe\u{301}"))
            let sources = try store.commentaries.searchDatabases(filter: filter)
            let all = LampModuleSearchSources(
                shape: ModuleSearch.resultShape, databases: { _ in sources },
                results: { hits, _, _, _ in hits.map { ModuleSearch.commentaryResult($0) } },
                translations: { [] }, verses: nil, dictionaries: nil, plans: nil, highlights: nil
            )
            let request = LampModuleSearchRequest(query: "compare", kinds: [.commentary])
            let ranked = try XCTUnwrap(LampModuleSearch.gather(request, perKind: 3, from: all))
            if damage {
                let database = try XCTUnwrap(store.phone.library.installedDatabaseURL(moduleID: "Café"))
                try Data("broken".utf8).write(to: database, options: .atomic)
                XCTAssertThrowsError(try store.commentaries.getModule(id: "Café"))
                XCTAssertTrue(try store.registry.contains(id: "Café"))
            } else {
                let file = try XCTUnwrap(files.first { $0.module.id == "Café" })
                try FileManager.default.removeItem(at: file.fileURL)
                XCTAssertNil(try store.commentaries.getModule(id: "Café"))
            }
            let list = await ToolPanelView.commentarySeriesList(bundled: .shared, user: store)
            XCTAssertTrue(list.failed)
            XCTAssertTrue(list.names.contains("Origins"))
            let surviving = try ranked.ranked(limit: 2).first { $0.moduleId == "beginnings" }
            XCTAssertTrue(try XCTUnwrap(surviving).snippet.contains("<mark>"))
            var remaining: [String] = []
            for source in sources { try source.read { remaining += try source.modules($0).map(\.id) } }
            XCTAssertEqual(remaining, ["beginnings"])
            try await check(["beginnings"])
        }
    }

    func testListingFailureStopsIDChecks() async throws {
        let store = try UserModulesFixture.settled(in: self)
        try store.write { for kind in [ModuleType.commentary, .notes] { try store.recordClaim(kind, in: $0) } }
        try await store.phone.refreshEditableNotes()
        let modules = store.phone.library.rootURL.appendingPathComponent("Modules")
        try FileManager.default.removeItem(at: modules)
        try Data().write(to: modules)
        XCTAssertThrowsError(try store.registry.getAllModules(type: .commentary))
        XCTAssertThrowsError(try store.registry.allIDs())
        XCTAssertThrowsError(try store.commentaries.searchDatabases(filter: .default))
        XCTAssertThrowsError(try store.registry.contains(id: "absent"))
        let bundled = BundledModuleDatabase.shared
        let expected = try bundled.getBundledCommentarySeriesNames()
        XCTAssertFalse(expected.isEmpty)
        let list = await ToolPanelView.commentarySeriesList(bundled: bundled, user: store)
        XCTAssertTrue(list.failed)
        XCTAssertEqual(list.names, expected)
        let mixed = try store.registry.getAllModules()
        XCTAssertTrue(mixed.contains { $0.type == .notes })
        XCTAssertFalse(mixed.contains { $0.type == .commentary })
        let place = CommentaryFrontMatterPlace(moduleID: "origins", bookNumber: 2, sectionID: "places")
        let request = CommentaryFrontMatterRequest(place: place, fontSize: 17)
        guard case .failed? = await CommentaryFrontMatterPages.read(request, bundled: .shared, user: store) else {
            return XCTFail("A failed listing should offer retry")
        }
    }

    func testSeriesIDReservedBeforeFirstListingAndOldRowProtected() async throws {
        let store = try UserModulesFixture.settled(in: self)
        await conversion(store).run(nil)
        let reopened = try ModuleDatabase(at: store.fileURL)
        XCTAssertNil(reopened.phone.installedModuleFiles)
        let id = try await reopened.registry.availableID(base: "origins")
        XCTAssertEqual(id, "origins-2")
        try await reopened.phone.remove(moduleID: "origins", kind: .commentary)
        XCTAssertNil(try reopened.registry.getModule(id: "origins"))
        XCTAssertTrue(try reopened.registry.contains(id: "origins"))
        do {
            try await reopened.insertModule(Module(id: "origins", type: .notes, name: "New", filePath: "origins.lamp"))
            XCTFail("Overwrote the retained series registration")
        } catch let error as GRDB.DatabaseError {
            XCTAssertEqual(error.resultCode, .SQLITE_CONSTRAINT)
        }
        XCTAssertEqual(try reopened.registry.oldModule(id: "origins", excluding: [])?.type, .commentary)
    }

    #if DEBUG
    func testCancellationEscapesListAndSearch() async throws {
        let store = try UserModulesFixture.settled(in: self)
        try await convert(store)
        let reopened = try ModuleDatabase(at: store.fileURL)
        reopened.phone.afterOpen.withLock { hook in hook = { throw CancellationError() } }
        XCTAssertThrowsError(try reopened.commentaries.getAllCommentaryBooks()) { XCTAssertTrue($0 is CancellationError) }
        XCTAssertThrowsError(try reopened.registry.getAllModules()) { XCTAssertTrue($0 is CancellationError) }
        do {
            _ = try await ModuleSearch(database: reopened).search(query: "first", filter: .init(types: [.commentary]))
            XCTFail("Cancelled")
        } catch { XCTAssertTrue(error is CancellationError, "\(error)") }
    }
    #endif

    func testGatherErrorsEscapeFileFallback() async throws {
        let store = try UserModulesFixture.settled(in: self)
        try await convert(store)
        let sources = LampModuleSearchSources(
            shape: ModuleSearch.resultShape,
            databases: { _ in try store.commentaries.searchDatabases(filter: .default) },
            results: { _, _, _, _ in [] },
            translations: { [] }, verses: nil, dictionaries: nil, plans: nil, highlights: nil
        )
        let request = LampModuleSearchRequest(query: "compare", kinds: [.commentary])
        XCTAssertThrowsError(try LampModuleSearch.gather(request, perKind: 2, from: sources)) {
            XCTAssertTrue($0 is LampModuleSearch.ResultsNotOneForEachHit)
        }
    }

}

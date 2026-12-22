import Foundation
import GRDB
import LampCore
import LampModuleKit
import XCTest
@testable import Lamp_Bible

final class BookReadsTests: XCTestCase {
    private func conversion(_ store: ModuleDatabase) -> LibraryConversion {
        LibraryConversion(database: store, phone: store.phone,
                          support: store.documentsURL.appendingPathComponent("Support"),
                          kinds: [.book], finalMode: false, availableBytes: { _ in .max })
    }

    private func convert(_ store: ModuleDatabase, fetching server: LibraryServer? = nil) async throws {
        let job = conversion(store)
        if let server {
            let bundle = await server.file(LampSyncSettingsStore.path)
            let manifest = try LampSyncSettingsBundle.decode(XCTUnwrap(bundle).data).manifest
            await job.run(.init(source: UserModulesFixture.source, storage: LibraryServerStorage(server: server),
                                manifest: manifest))
            let paths = await server.fetches
            XCTAssertEqual(paths, ["Books/guide.lamp"])
        } else {
            await job.run(nil)
        }
        XCTAssertTrue(store.isClaimed(.book))
        try store.write { db in
            try db.execute(sql: """
                DELETE FROM book_sections;
                DELETE FROM book_modules;
                DELETE FROM modules WHERE type = 'book';
                """)
        }
    }

    private func answers(_ store: ModuleDatabase) async throws -> [Data] {
        let reads = store.books
        let encoder = JSONEncoder()
        encoder.outputFormatting = .sortedKeys
        let ids = try reads.bookIDs()
        XCTAssertEqual(ids, ["guide"])
        let books = try reads.getBookModules()
        XCTAssertEqual(books.map(\.id), ids)
        let book = try XCTUnwrap(reads.getBookModule(id: "guide"))
        XCTAssertEqual(try encoder.encode(book), try encoder.encode(books.first))
        let sections = try reads.getBookSections(moduleId: "guide")
        let keys = try reads.getBookSectionKeys(moduleId: "guide")
        XCTAssertEqual(keys, sections.map(BookSectionKey.init))
        XCTAssertEqual(keys.map(\.sectionId), ["first", "read"])
        XCTAssertEqual(sections.last?.parentId, "guide:first")
        let section = try reads.getBookSection(id: "guide:read")
        XCTAssertEqual(try encoder.encode(section), try encoder.encode(sections.last))
        XCTAssertEqual(try reads.getBookSectionTitle(id: "guide:read", moduleId: "guide"), "Read")
        XCTAssertEqual(try reads.getBookSectionTitle(id: "guide:read", moduleId: nil), "Read")
        XCTAssertNil(try reads.getBookSection(id: "absent"))
        XCTAssertNil(try reads.getBookModule(id: "guide\u{0}x"))
        let modules = try reads.getAllModules()
        var module = try XCTUnwrap(reads.getModule(id: "guide"))
        XCTAssertEqual(try encoder.encode(modules), try encoder.encode([module]))
        XCTAssertEqual(try encoder.encode(store.registry.getModule(id: "guide")), try encoder.encode(module))
        XCTAssertEqual(try store.registry.getAllModules(type: .book).map(\.id), ids)
        XCTAssertEqual(try store.registry.getAllModules().filter { $0.type == .book }.map(\.id), ids)
        XCTAssertTrue(try store.registry.contains(id: "guide"))
        XCTAssertTrue(try store.registry.allIDs().contains("guide"))
        XCTAssertEqual(module.filePath, "guide.lamp")
        let tables = try reads.recordTables(id: "guide")
        let fields = try XCTUnwrap(tables.first { $0.name == "book_modules" }?.rows.first)
        XCTAssertEqual(fields.first { $0.name == "isbn" }?.value, .text("9780306406157"))
        let info = ModuleInfo.read(DisplayModule(from: module), storage: nil, database: store)
        XCTAssertEqual(info.about.first { $0.label == "Publisher" }?.value, "Study Press")
        XCTAssertEqual(info.details.contains { $0.label == "Module File" }, reads.claimed)
        // The compiled file carries no sync ledger or registry dates.
        module.createdAt = nil
        module.updatedAt = nil
        module.fileHash = nil
        module.lastSynced = nil
        let media = ModuleMediaStorage(documentsURL: store.documentsURL)
        let cover = try XCTUnwrap(book.coverMediaReference)
        let image = try XCTUnwrap(media.bookMediaURL(for: cover, moduleId: book.id))
        let items = try ModuleSyncManager.forPass(in: store).bookMediaItems(moduleId: book.id)
        XCTAssertEqual(items.map(\.item.remotePath), ["BookMedia/guide/map.png"])
        XCTAssertEqual(items.first?.item.localURL.standardizedFileURL, image.standardizedFileURL)
        let link = ReaderFootnoteText.LinkedModule(kind: .book, moduleID: "guide")
        let installed = await ReaderFootnoteText.installed([link], user: store)
        XCTAssertEqual(installed, [link])

        let filter = ModuleSearchFilter(types: [.book], moduleIds: ["guide"])
        let sources = try reads.searchDatabases(filter: filter)
        XCTAssertEqual(sources.count, 1)
        for source in sources {
            try source.read { db in
                let searched = try BookReads.searchedModules(in: db, filter: filter)
                XCTAssertEqual(searched.map(\.id), ids)
                XCTAssertEqual(try source.modules(db), searched)
            }
        }
        let hits = try ModuleSearch(database: store).search(query: "connections", filter: filter)
        XCTAssertEqual(hits.map(\.id), ["guide:first"])
        let hit = try XCTUnwrap(hits.first)
        XCTAssertEqual(hit.verseId, 1_001_001)
        XCTAssertTrue(hit.snippet.contains("<mark>"))
        return [try encoder.encode(books), try encoder.encode(sections), try encoder.encode(module),
                try Data(contentsOf: image), try encoder.encode([hit.id, hit.moduleId, hit.moduleName, hit.title, hit.snippet])]
    }

    func testEveryReadAfterFetchAndRebuild() async throws {
        for fetch in [true, false] {
            let (store, server, _) = try await UserModulesFixture.agreed(in: self, editableBook: false)
            let before = try await answers(store)
            try await convert(store, fetching: fetch ? server : nil)
            let after = try await answers(store)
            XCTAssertEqual(after, before)
        }
    }

    @MainActor func testBookModuleViewAndBookPlaceLinksReadOffMain() async throws {
        let store = try UserModulesFixture.settled(in: self, editableBook: false)
        try await convert(store)
        XCTAssertThrowsError(try store.books.getBookModules()) { XCTAssertTrue($0 is PhoneLibrary.ReadError) }
        let loaded = try await BookModuleView.readBook(moduleId: "guide", user: store)
        XCTAssertEqual(loaded?.sections.map(\.sectionId), ["first", "read"])
        XCTAssertEqual(loaded?.mediaByID["map"]?.filename, "map.png")
        let linked = try await BookPlaces.readPlaceBook(moduleID: "guide", user: store)
        XCTAssertEqual(linked?.sections.map(\.id), ["guide:first", "guide:read"])
        XCTAssertEqual(linked?.title, "Study guide")
    }

    func testRepeatedSectionIDsKeepEachBooksSnippet() throws {
        let search = ModuleSearch(database: try UserModulesFixture.empty(in: self))
        func hit(_ book: String, _ snippet: String = "") -> ModuleSearchResult {
            ModuleSearchResult(id: "first", moduleId: book, moduleName: book, moduleType: .book,
                               title: "First", snippet: snippet, verseId: nil, rank: 0)
        }
        let results = try search.sharedSnippets(
            for: [hit("alpha"), hit("guide"), hit("alpha")],
            using: [hit("guide", "John"), hit("alpha", "Luke"), hit("alpha", "Luke")],
            query: LampSearchQuery("first")
        )
        XCTAssertEqual(results.map(\.snippet), ["Luke", "John", "Luke"])
    }

    func testTiesVanishedAndDamagedFilesInListsAndSearch() async throws {
        for damage in [false, true] {
            let store = try UserModulesFixture.settled(in: self, editableBook: false)
            try store.write { db in
                try db.execute(sql: """
                    INSERT INTO modules(id, type, name, file_path) VALUES ('alpha', 'book', 'Study guide', 'alpha.lamp');
                    INSERT INTO book_modules(id, title, language, schema_version) VALUES ('alpha', 'Study guide', 'en', '1.0');
                    INSERT INTO book_sections(id, module_id, section_id, section_type, title, subtitle, depth,
                                              order_index, content_json, search_text)
                    VALUES ('legacy', 'alpha', 'first', 'chapter', 'Connections', 'John', 0, 0, '[]', 'Connections Luke');
                    """)
            }
            let search = ModuleSearch(database: store)
            let filter = ModuleSearchFilter(types: [.book], moduleIds: ["guide", "alpha"])
            func check(_ expected: [String]) throws {
                let sources = try store.books.searchDatabases(filter: filter)
                XCTAssertEqual(sources.count, store.books.claimed ? expected.count : 1)
                var searched: [String] = []
                for source in sources { try source.read { searched += try source.modules($0).map(\.id) } }
                XCTAssertEqual(searched, expected)
                XCTAssertEqual(try store.books.getBookModules().map(\.id), expected)
                XCTAssertEqual(try store.registry.getAllModules(type: .book).map(\.id), expected)
                let hits = try search.search(query: "connections", filter: filter)
                XCTAssertEqual(hits.map(\.moduleId), expected)
                XCTAssertEqual(hits.map(\.id), expected.map { $0 == "alpha" ? "legacy" : "guide:first" })
                XCTAssertTrue(hits.allSatisfy { $0.snippet.contains("<mark>") })
                let page = try search.searchByKind(query: "connections", filter: filter, limit: 1)
                XCTAssertEqual(page.results.map(\.moduleId), [expected[0]])
                XCTAssertEqual(page.results.first?.snippet, hits.first?.snippet)
                if expected.first == "alpha" {
                    XCTAssertTrue(try XCTUnwrap(page.results.first).snippet.contains("Luke"))
                    XCTAssertTrue(try XCTUnwrap(hits.last).snippet.contains("John"))
                }
                XCTAssertEqual(page.results.first?.verseId, expected[0] == "guide" ? 1_001_001 : nil)
                XCTAssertEqual(page.moreIn, expected.count == 1 ? [] : [.book])
            }
            try check(["alpha", "guide"])
            try await convert(store)
            let files = try store.phone.installedModules().sorted { $0.module.id > $1.module.id }
            try await store.phone.load { files }
            try check(["alpha", "guide"])
            XCTAssertEqual(try store.books.getBookSection(id: "legacy")?.moduleId, "alpha")
            let sources = try store.books.searchDatabases(filter: filter)
            let all = LampModuleSearchSources(
                shape: ModuleSearch.resultShape, databases: { _ in sources },
                results: { hits, _, _, _ in hits.map(ModuleSearch.bookResult) },
                translations: { [] }, verses: nil, dictionaries: nil, plans: nil, highlights: nil
            )
            let request = LampModuleSearchRequest(query: "connections", kinds: [.book])
            let ranked = try XCTUnwrap(LampModuleSearch.gather(request, perKind: 3, from: all))
            if damage {
                let database = try XCTUnwrap(store.phone.library.installedDatabaseURL(moduleID: "alpha"))
                try Data("broken".utf8).write(to: database, options: .atomic)
                XCTAssertThrowsError(try store.books.getBookModule(id: "alpha"))
                XCTAssertTrue(try store.registry.contains(id: "alpha"))
            } else {
                let file = try XCTUnwrap(files.first { $0.module.id == "alpha" })
                try FileManager.default.removeItem(at: file.fileURL)
                XCTAssertNil(try store.books.getBookModule(id: "alpha"))
                XCTAssertTrue(try store.books.getBookSections(moduleId: "alpha").isEmpty)
            }
            let guide = try ranked.ranked(limit: 2).first { $0.moduleId == "guide" }
            XCTAssertTrue(try XCTUnwrap(guide).snippet.contains("<mark>"))
            var remaining: [String] = []
            for source in sources { try source.read { remaining += try source.modules($0).map(\.id) } }
            XCTAssertEqual(remaining, ["guide"])
            try check(["guide"])
            XCTAssertNil(try store.books.getBookSection(id: "legacy"))
        }
    }

    func testExactModuleAndSectionIDs() async throws {
        let store = try UserModulesFixture.settled(in: self, editableBook: false)
        let id = "Café"
        let other = "Cafe\u{301}"
        try store.write { db in
            try db.execute(sql: """
                INSERT INTO modules(id, type, name, file_path) VALUES (?, 'book', 'Other', 'Café.lamp');
                INSERT INTO book_modules(id, title, language, schema_version) VALUES (?, 'Other', 'en', '1.0');
                INSERT INTO book_sections(id, module_id, section_id, section_type, title, depth,
                                          order_index, content_json, search_text)
                VALUES (?, ?, 'first', 'chapter', 'Other', 0, 0, '[]', 'Other');
                """, arguments: [id, id, id, id])
        }
        for claimed in [false, true] {
            if claimed { try await convert(store) }
            XCTAssertEqual(try store.books.getBookModule(id: id)?.title, "Other")
            XCTAssertNil(try store.books.getBookModule(id: other))
            XCTAssertNil(try store.books.getBookSection(id: other))
            XCTAssertFalse(try store.registry.contains(id: other))
            XCTAssertTrue(try store.books.searchDatabases(filter: .init(moduleIds: [other])).isEmpty)
        }
    }

    func testEditableBookBlocksTheWholeKindByName() async throws {
        for fetch in [true, false] {
            let (store, server, _) = try await UserModulesFixture.agreed(in: self)
            try store.write { db in
                try db.execute(sql: """
                    UPDATE modules SET is_editable = 0 WHERE id = 'guide';
                    INSERT INTO modules(id, type, name, file_path) VALUES ('atlas', 'book', 'Atlas', 'atlas.lamp');
                    INSERT INTO book_modules(id, title, language, schema_version) VALUES ('atlas', 'Atlas', 'en', '1.0');
                    """)
            }
            var job = conversion(store)
            var lines: [LibraryConversionPreflight.LogLine] = []
            job.logBlocker = { lines.append($0) }
            let bundle = await server.file(LampSyncSettingsStore.path)
            let manifest = try LampSyncSettingsBundle.decode(XCTUnwrap(bundle).data).manifest
            let evidence = LibraryConversion.Server(source: UserModulesFixture.source,
                                                    storage: LibraryServerStorage(server: server), manifest: manifest)
            await job.run(fetch ? evidence : nil)
            // A run that rests the kind says for how long; the rest follows
            // the attempt's own cost, so only the blocker itself is fixed here.
            func withoutRest(_ lines: [LibraryConversionPreflight.LogLine]) -> [LibraryConversionPreflight.LogLine] {
                lines.map {
                    LibraryConversionPreflight.LogLine(
                        publicText: $0.publicText.replacingOccurrences(
                            of: #" retryAfter=\d+$"#, with: "", options: .regularExpression),
                        moduleID: $0.moduleID, path: $0.path)
                }
            }
            let blocker = LibraryConversionPreflight.LogLine(publicText: "Library conversion book blocked: editableBook",
                                                             moduleID: "guide")
            XCTAssertEqual(withoutRest(lines), [blocker])
            let gets = await server.fetches
            XCTAssertTrue(gets.isEmpty)
            XCTAssertFalse(store.isClaimed(.book))
            XCTAssertEqual(try store.books.bookIDs(), ["atlas", "guide"])
            XCTAssertTrue(try store.phone.installedModules().isEmpty)
            if fetch {
                // Even if both local flags are wrong, don't stage the editable server file.
                try store.write { try $0.execute(sql: "UPDATE book_modules SET is_editable = 0") }
                lines.removeAll()
                await job.run(evidence)
                XCTAssertEqual(withoutRest(lines), [blocker])
                XCTAssertFalse(store.isClaimed(.book))
                try await store.phone.load()
                XCTAssertFalse(try store.phone.installedModules().contains { $0.module.id == "guide" })
            }
        }
    }

    func testNullBlocksKindAndNamesColumn() async throws {
        for (table, column) in [("book_modules", "schema_version"), ("book_sections", "content_json")] {
            let store = try UserModulesFixture.settled(in: self, editableBook: false)
            try store.write { db in
                try db.execute(sql: """
                    ALTER TABLE \(table) RENAME COLUMN \(column) TO original;
                    ALTER TABLE \(table) ADD COLUMN \(column) TEXT;
                    """)
            }
            var job = conversion(store)
            var lines: [LibraryConversionPreflight.LogLine] = []
            job.logBlocker = { lines.append($0) }
            await job.run(nil)
            XCTAssertEqual(lines, [.init(publicText: "Library conversion book blocked: notRebuildable \(table).\(column)",
                                         moduleID: "guide")])
            XCTAssertFalse(store.isClaimed(.book))
            do {
                try await ModuleRebuild.withDatabase(kind: .book, moduleID: "guide", from: store.fileURL) { _ in
                    XCTFail("Rebuilt with NULL \(column)")
                }
            } catch ModuleRebuild.Failure.notRebuildable(let kind, let id, let reason) {
                XCTAssertEqual(kind, .book)
                XCTAssertEqual(id, "guide")
                XCTAssertEqual(reason, "\(table).\(column)")
            }
        }
    }

    func testChangedBookOrSectionPreventsFlip() async throws {
        for sql in ["UPDATE book_modules SET media_json = NULL", "UPDATE book_sections SET content_json = '[]'",
                    "UPDATE modules SET is_editable = 1 WHERE id = 'guide'"] {
            let store = try UserModulesFixture.settled(in: self, editableBook: false)
            var job = conversion(store)
            var reached = false
            job.hook = { step in
                if step == .beforeFlip {
                    reached = true
                    try store.write { try $0.execute(sql: sql) }
                }
            }
            await job.run(nil)
            XCTAssertTrue(reached)
            XCTAssertFalse(store.isClaimed(.book))
        }
    }

    func testPassReadsNewBookForPicturesBeforeBatchEnds() async throws {
        let (store, server, _) = try await UserModulesFixture.agreed(in: self, editableBook: false)
        try await convert(store)
        try await store.phone.remove(moduleID: "guide", kind: .book)
        let path = "Books/guide.lamp"
        let body = await server.file(path)
        let url = store.documentsURL.appendingPathComponent("new.lamp")
        try XCTUnwrap(body).data.write(to: url)
        let image = store.documentsURL.appendingPathComponent("ModuleMediaCache/guide/map.png")
        let expected = try Data(contentsOf: image)
        try FileManager.default.removeItem(at: image)
        let pass = PhonePassLibrary(storage: LibraryServerStorage(server: server), source: UserModulesFixture.source,
                                    deviceName: "Phone", database: store)
        _ = try await pass.gather()
        _ = try await pass.install(path, from: url)
        await pass.finishInstalling()
        await pass.cleanUp()
        XCTAssertEqual(try Data(contentsOf: image), expected)
    }

    func testListingFailureKeepsOtherKindsButStopsIDChecks() async throws {
        let store = try UserModulesFixture.settled(in: self, editableBook: false)
        try store.write { try store.recordClaim(.book, in: $0) }
        let root = store.phone.library.rootURL
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        try Data().write(to: root.appendingPathComponent("Modules"))
        XCTAssertThrowsError(try store.registry.getAllModules(type: .book))
        XCTAssertThrowsError(try store.registry.allIDs())
        XCTAssertThrowsError(try store.registry.contains(id: "new"))
        let modules = try store.registry.getAllModules()
        XCTAssertTrue(modules.contains { $0.type == .notes })
        XCTAssertTrue(modules.contains { $0.type == .dictionary })
        XCTAssertFalse(modules.contains { $0.type == .book })
    }

    func testBookIDReservedBeforeFirstListingAndStaleRowCannotBeReplaced() async throws {
        let store = try UserModulesFixture.settled(in: self, editableBook: false)
        await conversion(store).run(nil)
        let reopened = try ModuleDatabase(at: store.fileURL)
        XCTAssertNil(reopened.phone.installedModuleFiles)
        let id = try await reopened.registry.availableID(base: "guide")
        XCTAssertEqual(id, "guide-2")
        try await reopened.phone.remove(moduleID: "guide", kind: .book)
        XCTAssertNil(try reopened.registry.getModule(id: "guide"))
        XCTAssertTrue(try reopened.registry.contains(id: "guide"))
        do {
            try await reopened.insertModule(Module(id: "guide", type: .notes, name: "New", filePath: "guide.lamp"))
            XCTFail("Overwrote the retained book registration")
        } catch let error as GRDB.DatabaseError {
            XCTAssertEqual(error.resultCode, .SQLITE_CONSTRAINT)
        }
        XCTAssertEqual(try reopened.registry.oldModule(id: "guide", excluding: [])?.type, .book)
    }

    #if DEBUG
    func testCancellationEscapesListAndSearch() async throws {
        let store = try UserModulesFixture.settled(in: self, editableBook: false)
        try await convert(store)
        let reopened = try ModuleDatabase(at: store.fileURL)
        reopened.phone.afterOpen.withLock { hook in hook = { throw CancellationError() } }
        XCTAssertThrowsError(try reopened.books.getBookModules()) { XCTAssertTrue($0 is CancellationError) }
        XCTAssertThrowsError(try reopened.registry.getAllModules()) { XCTAssertTrue($0 is CancellationError) }
        XCTAssertThrowsError(try ModuleSearch(database: reopened).search(query: "connections", filter: .init(types: [.book]))) {
            XCTAssertTrue($0 is CancellationError)
        }
    }
    #endif

    func testGatherErrorsEscapeTheFileFallback() async throws {
        let store = try UserModulesFixture.settled(in: self, editableBook: false)
        try await convert(store)
        let sources = LampModuleSearchSources(
            shape: ModuleSearch.resultShape,
            databases: { _ in try store.books.searchDatabases(filter: .default) },
            results: { _, _, _, _ in [] },
            translations: { [] }, verses: nil, dictionaries: nil, plans: nil, highlights: nil
        )
        let request = LampModuleSearchRequest(query: "connections", kinds: [.book])
        XCTAssertThrowsError(try LampModuleSearch.gather(request, perKind: 2, from: sources)) {
            XCTAssertTrue($0 is LampModuleSearch.ResultsNotOneForEachHit)
        }
    }
}

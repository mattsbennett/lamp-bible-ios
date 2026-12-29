import Combine
import GRDB
import LampCore
import LampModuleKit
import XCTest
@testable import Lamp_Bible

final class DictionaryArticlePagesTests: XCTestCase {
    /// A library of these two dictionaries and what `adding` writes beside
    /// them.
    private func database(_ adding: @escaping @Sendable (Database) throws -> Void = { _ in }) async throws -> ModuleDatabase {
        let database = try UserModulesFixture.empty(in: self)
        try await database.write { db in
            try db.execute(sql: """
                INSERT INTO modules (id, type, name, key_type, file_path) VALUES
                    ('sample', 'dictionary', 'Sample', 'headword', 'sample.lamp'),
                    ('older', 'dictionary', 'Older', 'headword', 'older.lamp');
                INSERT INTO dictionary_entries (id, module_id, key, lemma, senses_json) VALUES
                    ('old', 'older', 'alpha', 'Alpha', '[{"id":"1","gloss":"first"}]');
                """)
            try adding(db)
        }
        try await UserModulesFixture.move([.dictionary], in: database)
        return database
    }

    private static func insert(
        _ db: Database, key: String, title: String = "Sample", division: String? = nil, order: Int = 0
    ) throws {
        let blocks = #"""
            [{"type":"paragraph","content":{"text":"An invented spindle."}},
             {"type":"figure","id":"plate","children":[
                {"type":"paragraph","id":"part","content":{"text":"An example."}}]}]
            """#
        try db.execute(sql: """
            INSERT INTO dictionary_entries (id, module_id, key, lemma, senses_json)
            VALUES (?, 'sample', ?, ?, '[{"id":"1","gloss":"sample gloss"}]')
            """, arguments: [key, key, title])
        try db.execute(sql: """
            INSERT INTO dictionary_articles (id, module_id, key, title, division, order_index, blocks_json, search_text)
            VALUES (?, 'sample', ?, ?, ?, ?, ?, 'An invented spindle.')
            """, arguments: [key, key, title, division, order, blocks])
    }

    private func place(_ key: String, module: String = "sample", anchor: String? = nil) throws -> DictionaryArticlePlace {
        try XCTUnwrap(DictionaryArticlePlace(.dictionaryEntry(moduleID: module, key: key, anchor: anchor)))
    }

    func testBundledGreekLinkOpensTheNamedLexicon() async throws {
        let user = try await database()
        let url = try XCTUnwrap(URL(string: "lampbible://dictionary?module=strongs_greek&entry=G26"))
        let target = try XCTUnwrap(DictionaryArticlePlace(XCTUnwrap(LampApplicationLink(url: url))))
        let available = try await DictionaryArticlePages.contains(target, user: user)
        XCTAssertTrue(available)
        let result = try await DictionaryArticlePages.read(target, fontSize: 17, user: user)
        let page = try XCTUnwrap(result)
        XCTAssertEqual(page.entry.moduleID, "strongs_greek")
        XCTAssertEqual(page.lexicon?.strongsId, "G26")
        XCTAssertEqual(page.lexicon?.lemma, "ἀγάπη")
        XCTAssertFalse(page.senses.isEmpty)
    }

    @MainActor
    func testPinnedLinkResolvesKindAndTitleBeforeFollowing() async throws {
        let user = try await database { try Self.insert($0, key: "alpha", title: "Alpha") }
        let opener = ModulePlaceOpener()
        let target = try place("alpha", anchor: "part")
        var pin: LampPinnedItem?
        await opener.openDictionary(target.link, url: try XCTUnwrap(target.link.placeURL), user: user,
                                    follow: { item, place in pin = item; XCTAssertEqual(place, target) },
                                    local: { _ in XCTFail("Opened a sheet") }, web: { _ in XCTFail("Opened the web") }).value
        XCTAssertEqual(pin, LampPinnedItem(kind: .bibleDictionaryEntry, moduleID: "sample", key: "alpha", title: "Alpha"))
        let page = try await DictionaryArticlePages.read(target, fontSize: 17, user: user)
        XCTAssertEqual(pin, page?.pin)
    }

    func testCatalogListsSensesWithoutArticles() async throws {
        let user = try await database()
        let catalog = try await PhoneDictionaryCatalog.load(user: user)
        let older = try XCTUnwrap(catalog.shelf.dictionaries.first { $0.moduleID == "older" })
        XCTAssertTrue(older.listsEntries)
        guard case .dictionaries(let index) = try await catalog.listing(.source(older.id), user: user)
        else { return XCTFail("Expected a Bible dictionary") }
        XCTAssertEqual(index.sections.flatMap(\.entries).map(\.title), ["Alpha"])
    }

    @MainActor
    func testDictionaryTapPrefersHostAndFallsBackToLocalSheet() async throws {
        let user = try await database { try Self.insert($0, key: "alpha") }
        let places = ModulePlaceOpener()
        let target = try place("alpha", anchor: "part")
        let url = try XCTUnwrap(target.link.placeURL)
        var hosted: [LampApplicationLink] = []
        var local: [DictionaryArticlePlace] = []
        await places.openDictionary(
            target.link, url: url, user: user, onDictionaryPlace: { hosted.append($0) },
            local: { local.append($0) }, web: { XCTFail($0.absoluteString) }
        ).value
        XCTAssertEqual(hosted, [target.link])
        XCTAssertTrue(local.isEmpty)

        await places.openDictionary(
            target.link, url: url, user: user,
            local: { local.append($0) }, web: { XCTFail($0.absoluteString) }
        ).value
        XCTAssertEqual(local, [target])
    }

    @MainActor
    func testCancelDictionarySuppressesHostLocalAndWeb() async throws {
        let user = try await database { try Self.insert($0, key: "alpha") }
        let places = ModulePlaceOpener()
        let present = try place("alpha")
        let missing = try place("missing")
        let host: (LampApplicationLink) -> Void = { _ in XCTFail("Opened the host article") }
        for (target, hosted) in [(present, true), (present, false), (missing, false)] {
            let url = try XCTUnwrap(target.link.placeURL).appending(queryItems: [
                URLQueryItem(name: "otherwise", value: "https://example.org/entry")
            ])
            let task = places.openDictionary(
                target.link, url: url, user: user, onDictionaryPlace: hosted ? host : nil,
                local: { _ in XCTFail("Opened the local article") }, web: { _ in XCTFail("Opened the web fallback") }
            )
            places.cancelDictionary()
            await task.value
            XCTAssertTrue(task.isCancelled)
        }
    }

    @MainActor
    func testSecondDictionaryTapCancelsFirst() async throws {
        let user = try await database { try Self.insert($0, key: "alpha") }
        let places = ModulePlaceOpener()
        let first = try place("alpha")
        let second = try place("alpha", anchor: "part")
        var opened: [DictionaryArticlePlace] = []
        func tap(_ target: DictionaryArticlePlace) throws -> Task<Void, Never> {
            places.openDictionary(
                target.link, url: try XCTUnwrap(target.link.placeURL), user: user,
                local: { opened.append($0) }, web: { XCTFail($0.absoluteString) }
            )
        }
        let earlier = try tap(first)
        let later = try tap(second)
        XCTAssertTrue(earlier.isCancelled)
        await earlier.value
        await later.value
        XCTAssertEqual(opened, [second])
    }

    @MainActor
    func testDictionaryTapCancelsPendingCommentaryAndBookReads() async throws {
        let user = try await database()
        let places = ModulePlaceOpener()
        let target = try place("alpha")
        let url = try XCTUnwrap(target.link.placeURL)
        // No suspension between taps. Both main-actor tasks are still pending.
        places.commentaries.open(
            .commentaryFrontMatter(moduleID: "notes", book: 1, sectionID: "intro", anchor: nil), fontSize: 17
        ) { _ in XCTFail("Opened the earlier commentary") }
        places.books.open(BookPlaceLink(moduleID: "guide", sectionID: nil, blockID: nil)) { _ in
            XCTFail("Opened the earlier book")
        }
        let commentary = try XCTUnwrap(places.commentaries.task)
        let book = try XCTUnwrap(places.books.task)
        places.openDictionary(target.link, url: url, user: user, local: { _ in }, web: { _ in })
        XCTAssertTrue(commentary.isCancelled)
        XCTAssertTrue(book.isCancelled)
        places.cancel()
    }

    @MainActor
    func testDictionaryTargetUsesWebOnlyWhenModuleOrEntryIsMissing() async throws {
        let without = try await database()
        let places = ModulePlaceOpener()
        let address = try XCTUnwrap(URL(string: "https://example.org/read?q=a%26b&lang=en#part"))
        let target = try place("ALPHA", anchor: "part")
        func tap(in kind: String, module: String, web: URL?, user: ModuleDatabase) async throws -> [ModuleTextLink] {
            let entry = LampLinkTarget(kind: "dictionary", module: module, anchor: "part", entry: "ALPHA")
            let content = BookAnnotatedText(text: "See", annotations: [
                LampBookAnnotation(type: "link", start: 0, end: 3, data: .init(url: web?.absoluteString, target: entry))
            ])
            let text = BookTextStyler(footnoteNumbers: [:], fontSize: 17, moduleID: "source", containingKind: kind)
                .text(content)
            let url = try XCTUnwrap(text.runs.first?.link)
            guard case .dictionaryPlace(let link) = ModuleTextLink(url) else {
                XCTFail("Expected the dictionary target in a \(kind)")
                return []
            }
            var opened: [ModuleTextLink] = []
            await places.openDictionary(
                link, url: url, user: user,
                local: { opened.append(.dictionaryPlace($0.link)) }, web: { opened.append(.web($0)) }
            ).value
            return opened
        }
        for kind in ["book", "commentary"] {
            let absent = try await tap(in: kind, module: "absent", web: address, user: without)
            XCTAssertEqual(absent, [.web(address)])
            let alone = try await tap(in: kind, module: "absent", web: nil, user: without)
            XCTAssertTrue(alone.isEmpty)
            let missing = try await tap(in: kind, module: "sample", web: address, user: without)
            XCTAssertEqual(missing, [.web(address)])
        }
        let with = try await database { try Self.insert($0, key: "alpha") }
        for kind in ["book", "commentary"] {
            let installed = try await tap(in: kind, module: "sample", web: address, user: with)
            XCTAssertEqual(installed, [.dictionaryPlace(target.link)])
        }
    }

    func testPlaceUsesExactBytes() throws {
        let composed = "é", decomposed = "e\u{301}"
        let first = try place(composed, module: composed, anchor: composed)
        XCTAssertNotEqual(first, try place(decomposed, module: composed, anchor: composed))
        XCTAssertNotEqual(first, try place(composed, module: decomposed, anchor: composed))
        XCTAssertNotEqual(first, try place(composed, module: composed, anchor: decomposed))
    }

    func testResolveFindsStoredCaseBlockChildAndMissingAnchor() async throws {
        let user = try await database { try Self.insert($0, key: "alpha") }
        func read(_ anchor: String) async throws -> DictionaryArticlePage {
            let result = try await DictionaryArticlePages.read(place("ALPHA", anchor: anchor), fontSize: 19, user: user)
            return try XCTUnwrap(result)
        }
        let block = try await read("plate")
        XCTAssertEqual(block.entry.moduleName, "Sample")
        XCTAssertEqual(block.entry.key, "alpha")
        XCTAssertFalse(block.entry.senses.isEmpty)
        XCTAssertEqual(block.document?.styler.containingKind, "dictionary")
        XCTAssertEqual(block.document?.fontSize, 19)
        XCTAssertEqual(block.anchor, LampBlockAnchor(block: 1))
        let child = try await read("part")
        XCTAssertEqual(child.anchor, LampBlockAnchor(block: 1, child: 0))
        let top = try await read("gone")
        XCTAssertNil(top.anchor)
        XCTAssertEqual(top.document?.blocks.count, 2)
    }

    func testFigureUsesOnlyItsDictionaryFolderAndKeepsItsCaption() async throws {
        let id = "article-\(UUID().uuidString)"
        let blocks = #"[{"type":"figure","caption":"A spindle.","children":[{"type":"image","mediaId":"K"}]}]"#
        let media = #"""
            [{"id":"K","type":"image","filename":"wrong.png","mimeType":"image/png"},
             {"id":"K","type":"image","filename":"plate.png","mimeType":"image/png"}]
            """#
        let user = try await database { db in
            try db.execute(sql: """
                INSERT INTO modules (id, type, name, key_type, file_path) VALUES (?, 'dictionary', 'Sample', 'headword', ?);
                INSERT INTO dictionary_entries (id, module_id, key, lemma) VALUES ('one', ?, 'one', 'One');
                INSERT INTO dictionary_articles (id, module_id, key, title, order_index, blocks_json, media_json)
                VALUES ('one', ?, 'one', 'One', 0, ?, ?);
                """, arguments: [id, "\(id).lamp", id, id, blocks, media])
        }
        let documents = user.documentsURL
        let folder = documents.appendingPathComponent("DictionaryMediaCache/\(id)", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let target = try place("one", module: id)
        let loaded = try await DictionaryArticlePages.read(target, fontSize: 17, user: user)
        let page = try XCTUnwrap(loaded)
        let figure = try XCTUnwrap(page.document?.blocks.first)
        let key = try XCTUnwrap(figure.children.first?.mediaID)
        let image = try XCTUnwrap(page.mediaByID[key])
        XCTAssertEqual(image.filename, "plate.png")
        XCTAssertNil(page.mediaLookup.url(for: image, moduleId: id))
        XCTAssertEqual(BookFigureParts.drawnTexts(of: figure).map(\.text), ["A spindle."])

        let file = folder.appendingPathComponent("plate.png")
        try Data("plate".utf8).write(to: file)
        XCTAssertEqual(page.mediaLookup.url(for: image, moduleId: id)?.standardizedFileURL, file.standardizedFileURL)
        let other = id.uppercased()
        let twin = """
            {"meta":{"schemaVersion":"3.1","id":"\(other)","type":"dictionary","name":"Other",
                     "keyType":"headword","language":"english"},
             "entries":[{"key":"one","lemma":"One","senses":[{"id":"1","gloss":"one"}]}]}
            """
        let compiled = try LampModuleCompiler().compile(
            data: Data(twin.utf8), sourceFilename: "\(other).json", destinationURL: documents.appendingPathComponent("\(other).lamp")
        )
        _ = try await user.phone.conversionLibrary.install(from: compiled.outputURL)
        try await user.phone.load()
        let collision = try await DictionaryArticlePages.read(target, fontSize: 17, user: user)
        XCTAssertNil(try XCTUnwrap(collision).mediaLookup.url(for: image, moduleId: id))
    }

    func testRecordingDurationOutsideIntegerRangeHasAFallback() {
        XCTAssertEqual(AudioPlayer.formatTime(Double(Int.max)), "0:00")
        XCTAssertEqual(AudioPlayer.formatTime(61), "1:01")
    }

    func testHeadwordRejectsStrongsAndOlderEntryHasNoArticle() async throws {
        let user = try await database { try Self.insert($0, key: "G42") }
        let excluded = try await DictionaryArticlePages.read(place("G42"), fontSize: 17, user: user)
        XCTAssertNil(excluded)
        let older = try await DictionaryArticlePages.read(place("alpha", module: "older"), fontSize: 17, user: user)
        XCTAssertNil(try XCTUnwrap(older).document)
        let page = try await DictionaryArticlePages.browse(moduleID: "older", after: nil, user: user)
        XCTAssertTrue(try XCTUnwrap(page).divisions.isEmpty)
        XCTAssertNil(page?.next)
    }

    func testBrowseFollowsEmptyPageAndKeepsDivisionAndPrintOrder() async throws {
        let user = try await database { db in
            for n in 1...200 { try Self.insert(db, key: "G\(n)", order: n) }
            try Self.insert(db, key: "preface", order: 201)
            for n in (1...201).reversed() { try Self.insert(db, key: "item-\(n)", division: "A", order: n) }
            try Self.insert(db, key: "last", division: "B")
        }
        let first = try await DictionaryArticlePages.browse(moduleID: "sample", after: nil, user: user)
        let page = try XCTUnwrap(first)
        XCTAssertEqual(page.divisions.map(\.name), [nil, "A"])
        XCTAssertEqual(page.divisions.flatMap(\.articles).map(\.key), ["preface"] + (1...199).map { "item-\($0)" })
        let next = try await DictionaryArticlePages.browse(moduleID: "sample", after: XCTUnwrap(page.next), user: user)
        let last = try XCTUnwrap(next)
        XCTAssertEqual(last.divisions.map(\.name), ["A", "B"])
        XCTAssertEqual(last.divisions.flatMap(\.articles).map(\.key), ["item-200", "item-201", "last"])
        XCTAssertNil(last.next)
        var list = LampDictionaryArticleList()
        list.append(page)
        list.append(last)
        XCTAssertEqual(list.divisions.map { $0.id?.string }, [nil, "A", "B"])
        XCTAssertEqual(list.divisions.map { $0.articles.count }, [1, 201, 1])
        XCTAssertFalse(list.hasMore)
    }

    func testSearchPreservesPlaceAndSnippetAndReplacesTheEntry() async throws {
        let user = try await database { db in
            try Self.insert(db, key: "wheel", title: "Wheel")
            try Self.insert(db, key: "G42", title: "Hidden")
        }
        let search = ModuleSearch(database: user)
        var filter = ModuleSearchFilter()
        filter.types = [.dictionary]
        filter.includeBundledDictionaries = false
        let word = try search.search(query: "spindle", filter: filter)
        XCTAssertEqual(word.count, 1)
        let hit = try XCTUnwrap(word.first)
        XCTAssertEqual(hit.moduleType, .dictionary)
        XCTAssertEqual(hit.strongsKey, "wheel")
        XCTAssertEqual(hit.articlePlace, try place("wheel"))
        XCTAssertTrue(hit.snippet.contains("invented <mark>spindle</mark>"), hit.snippet)
        let title = try search.search(query: "Wheel", filter: filter)
        XCTAssertEqual(title.map(\.articlePlace), [try place("wheel")])
        let older = try search.search(query: "Alpha", filter: filter)
        XCTAssertEqual(older.map(\.strongsKey), ["alpha"])
        XCTAssertNil(older.first?.articlePlace)

        filter.strongsKey = "G42"
        XCTAssertTrue(try search.search(query: "spindle", filter: filter).isEmpty)
        XCTAssertTrue(try search.search(query: "", filter: filter).isEmpty)
    }

    /// Laid out as lamp-bible-modules' `bundle_lexicons.py` writes it.
    private func bundle() throws -> BundledModuleDatabase {
        let queue = try DatabaseQueue()
        try queue.write { db in
            try db.execute(sql: """
                CREATE TABLE lexicons (id TEXT PRIMARY KEY, name TEXT NOT NULL, description TEXT,
                    key_type TEXT NOT NULL, language TEXT NOT NULL);
                CREATE TABLE dictionary_entries (id INTEGER PRIMARY KEY AUTOINCREMENT, module_id TEXT NOT NULL,
                    key TEXT NOT NULL, lemma TEXT, transliteration TEXT, pronunciation TEXT,
                    senses_json TEXT NOT NULL, metadata_json TEXT, search_text TEXT, UNIQUE(module_id, key));
                CREATE TABLE dictionary_articles (id TEXT PRIMARY KEY, module_id TEXT NOT NULL, key TEXT NOT NULL,
                    title TEXT NOT NULL, division TEXT, order_index INTEGER NOT NULL, blocks_json TEXT NOT NULL,
                    search_text TEXT NOT NULL DEFAULT '', media_json TEXT);
                CREATE VIRTUAL TABLE dictionary_articles_fts USING fts5(
                    title, search_text, content='dictionary_articles', content_rowid='rowid');
                INSERT INTO lexicons VALUES
                    ('strongs_greek', 'Strong''s Greek', NULL, 'strongs-greek', 'greek'),
                    ('sample', 'Bundled Sample', NULL, 'headword', 'english'),
                    ('crafts', 'Crafts', NULL, 'headword', 'english');
                INSERT INTO dictionary_entries (module_id, key, lemma, senses_json, search_text) VALUES
                    ('strongs_greek', 'G42', 'σπινδλ', '[{"id":"1","gloss":"spindle"}]', 'spindle'),
                    ('sample', 'wheel', 'Wheel', '[]', ''),
                    ('sample', 'hub', 'Hub', '[{"id":"1","definition":"Turns about the spindle."}]',
                     'Turns about the spindle.'),
                    ('crafts', 'loom', 'Loom', '[]', ''),
                    ('crafts', 'distaff', 'Distaff', '[{"id":"1","definition":"Held beside the spindle."}]',
                     'Held beside the spindle.');
                INSERT INTO dictionary_articles (id, module_id, key, title, order_index, blocks_json, search_text) VALUES
                    ('sample:wheel', 'sample', 'wheel', 'Wheel', 0,
                     '[{"type":"paragraph","content":{"text":"A bundled spindle."}}]', 'A bundled spindle.'),
                    ('crafts:loom', 'crafts', 'loom', 'Loom', 0,
                     '[{"type":"paragraph","content":{"text":"Fed by a spindle."}}]', 'Fed by a spindle.');
                INSERT INTO dictionary_articles_fts(dictionary_articles_fts) VALUES ('rebuild');
                """)
        }
        return BundledModuleDatabase(database: queue)
    }

    func testBundledDictionariesAreSearchedAndOpenAsArticles() async throws {
        let user = try await UserModulesFixture.claimed(in: self)
        let bundle = try bundle()
        let search = ModuleSearch(database: user, bundle: bundle)
        var filter = ModuleSearchFilter(types: [.dictionary])
        let hits = try search.search(query: "spindle", filter: filter)
        XCTAssertEqual(Set(hits.map { "\($0.moduleId) \($0.strongsKey ?? "")" }),
                       ["strongs-greek G42", "sample wheel", "sample hub", "crafts loom", "crafts distaff"])
        XCTAssertEqual(hits.count, 5)
        let modules = search.getSearchableModules()
        for hit in hits where hit.moduleId != "strongs-greek" {
            XCTAssertEqual(hit.articlePlace, try place(XCTUnwrap(hit.strongsKey), module: hit.moduleId))
            XCTAssertNil(hit.bundledLexiconKey)
            XCTAssertTrue(hit.snippet.contains("<mark>spindle</mark>"), hit.snippet)
            XCTAssertFalse(hit.isLexiconHit(in: modules))
            var reads = user.dictionaries
            reads.bundle = bundle
            XCTAssertNotNil(try reads.resolve(XCTUnwrap(hit.articlePlace)))
        }
        let greek = try XCTUnwrap(hits.first { $0.moduleId == "strongs-greek" })
        XCTAssertNil(greek.articlePlace)
        XCTAssertEqual(greek.bundledLexiconKey, "strongs")
        XCTAssertTrue(greek.isLexiconHit(in: modules))

        // Its entry has the same name, and gives way to the article.
        XCTAssertEqual(try search.search(query: "Loom", filter: filter).map(\.articlePlace), [try place("loom", module: "crafts")])
        let looms = try await search.searchByKind(query: "Loom", filter: filter, limit: 5)
        XCTAssertEqual(looms.results.count, 1)

        filter.moduleIds = ["sample"]
        XCTAssertEqual(try search.search(query: "spindle", filter: filter).map(\.moduleId), ["sample", "sample"])
        filter.includeBundledDictionaries = false
        XCTAssertTrue(try search.search(query: "spindle", filter: filter).isEmpty)

        let key = ModuleSearchFilter(types: [.dictionary], strongsKey: "G42")
        XCTAssertEqual(try search.search(query: "", filter: key).map(\.moduleId), ["strongs-greek"])
    }

    func testAnInstalledDictionaryReplacesTheBundledCopyInSearch() async throws {
        let user = try await database { try Self.insert($0, key: "wheel", title: "Wheel") }
        let search = ModuleSearch(database: user, bundle: try bundle())
        // The bundled copy's Hub, which the installed one lacks, stays hidden.
        for chosen in [nil, Set(["sample"])] {
            let filter = ModuleSearchFilter(types: [.dictionary], moduleIds: chosen)
            for query in ["spindle", "Wheel"] {
                let hits = try search.search(query: query, filter: filter).filter { $0.moduleId == "sample" }
                XCTAssertEqual(hits.map(\.moduleName), ["Sample"], query)
            }
        }
        let filter = ModuleSearchFilter(types: [.dictionary], moduleIds: ["sample"])
        XCTAssertTrue(try search.search(query: "bundled", filter: filter).isEmpty)
        // Found by its senses alone, with no article hit to stand in for it.
        XCTAssertEqual(try search.search(query: "gloss", filter: filter).map(\.moduleName), ["Sample"])
        let listed = search.getSearchableModules().filter { $0.type == .dictionary }
        XCTAssertEqual(listed.filter { $0.id == "sample" }.map(\.isBundled), [false])
        XCTAssertEqual(listed.first { $0.id == "crafts" }?.seriesAbbrev, "Dictionaries")
        XCTAssertEqual(listed.first { $0.id == "strongs-greek" }?.seriesAbbrev, "Greek")
    }

    func testDeferredSnippetKeepsTheArticlePlace() async throws {
        let user = try await database { try Self.insert($0, key: "wheel") }
        let sources = try user.dictionaries.searchDatabases(filter: .init(moduleIds: ["sample"]))
        let source = try XCTUnwrap(sources.first)
        try source.read { db in
            let query = LampSearchQuery("spindle")
            let modules = try source.modules(db)
            let hits = try LampModuleSearch.dictionaryArticles(in: db, modules: modules, query: query, limit: 1, snippets: false)
            let filled = try ModuleSearch.snippets(for: hits, in: db, query: query)
            let hit = try XCTUnwrap(filled.first)
            XCTAssertTrue(hit.snippet.contains("invented <mark>spindle</mark>"), hit.snippet)
            XCTAssertEqual(hit.place, .dictionaryEntry(moduleID: "sample", key: "wheel", anchor: nil))
        }
    }

    @MainActor
    func testEntryFilterAndSensesStayInTheExactDictionary() async throws {
        let ids = ["é", "e\u{301}"]
        let user = try await database { db in
            for (index, id) in ids.enumerated() {
                try db.execute(sql: """
                    INSERT INTO modules (id, type, name, key_type, file_path)
                    VALUES (?, 'dictionary', ?, 'headword', ?)
                    """, arguments: [id, "Volume \(index)", "\(id).lamp"])
                try db.execute(sql: """
                    INSERT INTO dictionary_entries (id, module_id, key, lemma, senses_json)
                    VALUES (?, ?, 'cogwheel', ?, '[{"id":"1","gloss":"gear"}]')
                    """, arguments: ["row-\(index)", id, "Cogwheel \(index)"])
            }
        }
        let search = ModuleSearch(database: user)
        var filter = ModuleSearchFilter()
        filter.types = [.dictionary]
        filter.includeBundledDictionaries = false
        let unfiltered = filter
        let all = try await Task.detached { try search.search(query: "cogwheel", filter: unfiltered) }.value
        XCTAssertEqual(Set(all.map(\.moduleName)), ["Volume 0", "Volume 1"])
        let both = LexiconLoader()
        both.load(strongs: ["cogwheel"], restrictToLexicon: nil,
                  hebrewLexiconOrder: "", greekLexiconOrder: "", database: user)
        await until("the entries have loaded") { !both.isLoading }
        for (index, id) in ids.enumerated() {
            let key = LampExactID("user-\(id)")
            XCTAssertEqual(both.cachedParsedData[key]?.first?.entry.lemma, "Cogwheel \(index)")
        }
        for (index, id) in ids.enumerated() {
            filter.moduleIds = [id]
            let hits = try await Task.detached { [filter] in try search.search(query: "cogwheel", filter: filter) }.value
            XCTAssertEqual(hits.map { LampExactID($0.moduleId) }, [LampExactID(id)])
            let loader = LexiconLoader()
            let lexicon = "user-\(id)"
            loader.load(strongs: ["cogwheel"], restrictToLexicon: lexicon,
                        hebrewLexiconOrder: "", greekLexiconOrder: "", database: user)
            await until("the entries have loaded") { !loader.isLoading }
            let entries = try XCTUnwrap(loader.cachedParsedData[LampExactID(lexicon)])
            XCTAssertEqual(entries.map { $0.entry.lemma }, ["Cogwheel \(index)"])
        }
    }
}

import Combine
import Foundation
import GRDB
import LampCore
import LampModuleKit
import XCTest
@testable import Lamp_Bible

final class DictionaryReadsTests: XCTestCase {
    func testEntrySelectionKeepsIndexOrderFromASearchHit() throws {
        let words = [
            LampDictionaryIndex.Headword(moduleID: "names", key: "é", title: "Mary"),
            LampDictionaryIndex.Headword(moduleID: "names", key: "e\u{301}", title: "MARY"),
            LampDictionaryIndex.Headword(moduleID: "people", key: "é", title: "Mary")
        ]
        let hit = DictionaryArticlePlace(moduleID: "names", key: "e\u{301}")
        let sources = [
            LampDictionarySource(moduleID: "names", name: "Bible Names", isHeadword: true, abbreviation: "BN"),
            LampDictionarySource(moduleID: "people", name: "People", isHeadword: true)
        ]
        let row = try XCTUnwrap(DictionaryEntrySelection(words, opening: hit, sources: sources))
        XCTAssertEqual(row.index, 1, "Open the byte-exact search hit")
        XCTAssertEqual(row.place, hit)
        XCTAssertEqual(row.labels.map(\.word), words)
        XCTAssertEqual(row.labels.map(\.label), ["Bible Names 1", "Bible Names 2", "People"])
        XCTAssertEqual(row.labels.map(\.compactLabel), ["BN 1", "BN 2", "People"])
        let screens: Set = [row]
        row.select(2)
        XCTAssertTrue(screens.contains(row))
        XCTAssertEqual(row.place, DictionaryArticlePlace(moduleID: "people", key: "é"))
        row.select(3)
        XCTAssertEqual(row.index, 2)
        row.select(0)
        row.select(-1)
        XCTAssertEqual(row.index, 0)
        XCTAssertNil(DictionaryEntrySelection([words[1]], opening: hit, sources: sources))
        XCTAssertNil(DictionaryEntrySelection(words, opening: .init(moduleID: "missing", key: "é"), sources: sources))
    }

    func testDictionaryRefreshFiltersLibraryChanges() {
        func refreshes(_ types: Set<ModuleType>) -> Bool {
            DictionariesView.shouldRefresh(for: Notification(
                name: .libraryModulesDidChange, userInfo: [LibraryModulesChange.typesKey: types]
            ))
        }
        XCTAssertFalse(refreshes([.devotional]))
        XCTAssertFalse(refreshes([.notes]))
        XCTAssertTrue(refreshes([.dictionary]))
        XCTAssertTrue(refreshes([.dictionary, .devotional]))
        XCTAssertTrue(DictionariesView.shouldRefresh(for: Notification(name: .libraryModulesDidChange)))
    }

    private func conversion(_ store: ModuleDatabase) -> LibraryConversion {
        LibraryConversion(database: store, phone: store.phone,
                          support: store.documentsURL.appendingPathComponent("Support"),
                          kinds: [.dictionary], exceptionDefaults: conversionDefaults(), availableBytes: { _ in .max })
    }

    private func convert(_ store: ModuleDatabase, fetching server: LibraryServer? = nil) async throws {
        let job = conversion(store)
        if let server {
            let bundle = await server.file(LampSyncSettingsStore.path)
            let manifest = try LampSyncSettingsBundle.decode(XCTUnwrap(bundle).data).manifest
            await job.run(.init(source: UserModulesFixture.source, storage: LibraryServerStorage(server: server),
                                manifest: manifest))
            let paths = await server.fetches.sorted()
            XCTAssertEqual(paths, ["Dictionaries/roots.lamp", "Dictionaries/terms.lamp"])
        } else {
            await job.run(nil)
        }
        XCTAssertTrue(store.isClaimed(.dictionary))
        try store.write { db in
            try db.execute(sql: """
                DELETE FROM dictionary_articles;
                DELETE FROM dictionary_entries;
                DELETE FROM modules WHERE type = 'dictionary';
                """)
        }
    }

    private func answers(_ store: ModuleDatabase) async throws -> [Data] {
        let reads = store.dictionaries
        let encoder = JSONEncoder()
        encoder.outputFormatting = .sortedKeys
        let ids = try reads.dictionaryIDs()
        XCTAssertEqual(ids, ["roots", "terms"])
        var modules = try reads.getAllModules()
        XCTAssertEqual(modules.map(\.id), ids)
        XCTAssertEqual(modules.map(\.keyType), ["strongs-hebrew", "headword"])
        XCTAssertEqual(modules.map(\.name), ["Hebrew roots", "Themes"])
        XCTAssertEqual(modules.map(\.type), [.dictionary, .dictionary])
        XCTAssertEqual(modules.map(\.description), ["A short lexicon", nil])
        XCTAssertEqual(modules.map(\.author), ["J. Smith", nil])
        XCTAssertEqual(modules.map(\.version), ["1.0", nil])
        XCTAssertEqual(modules.map(\.filePath), ["roots.lamp", "terms.lamp"])
        XCTAssertEqual(modules.map(\.seriesFull), ["Word studies", nil])
        XCTAssertEqual(modules.map(\.seriesAbbrev), ["WS", nil])
        XCTAssertEqual(try store.registry.getAllModules(type: .dictionary).map(\.id), ids)
        XCTAssertEqual(try store.registry.getAllModules().filter { $0.type == .dictionary }.map(\.id), ids)
        for index in modules.indices {
            let id = modules[index].id
            let module = try XCTUnwrap(reads.getModule(id: id))
            XCTAssertEqual(try encoder.encode(module), try encoder.encode(modules[index]))
            XCTAssertEqual(try store.registry.getModule(id: id)?.keyType, module.keyType)
            XCTAssertEqual(module.filePath, "\(id).lamp")
            // The installed file carries no sync ledger or registry dates.
            modules[index].lastSynced = nil
            modules[index].fileHash = nil
            modules[index].createdAt = nil
            modules[index].updatedAt = nil
        }
        var values = [try encoder.encode(modules)]
        let fields = try reads.recordTables(id: "roots").flatMap(\.rows).flatMap { $0 }
        XCTAssertEqual(fields.first { $0.name == "editor" }?.value, .text("A. Reader"))
        XCTAssertEqual(fields.first { $0.name == "year" }?.value, .integer(2024))
        let entry = try XCTUnwrap(reads.getDictionaryEntry(moduleId: "roots", key: "H1254"))
        XCTAssertEqual(entry.lemma, "ברא")
        let exact = try encoder.encode(entry)
        XCTAssertEqual(try encoder.encode(reads.getDictionaryEntry(id: entry.id)), exact)
        XCTAssertEqual(try encoder.encode(reads.getDictionaryEntry(moduleId: "roots", matchingKey: "h1254")), exact)
        XCTAssertNil(try reads.getDictionaryEntry(moduleId: "roots", key: "h1254"))
        XCTAssertNil(try reads.getDictionaryEntry(id: "missing"))
        let keys = ["light", "creation", "missing"]
        let entries = try reads.getDictionaryEntries(moduleId: "terms", keys: keys)
        XCTAssertEqual(entries.map(\.key), ["creation", "light"])
        XCTAssertEqual(entries.map(\.lemma), ["Creation", "Light"])
        let strongs = try reads.strongsEntries(for: "H1254", displayKey: "H1254")
        XCTAssertEqual(strongs.map { $0.0.id }, ["roots"])
        XCTAssertEqual(try encoder.encode(strongs.first?.1), exact)
        values += [exact, try encoder.encode(entries)]

        let page = try XCTUnwrap(reads.browse(moduleID: "terms", after: nil))
        let titles = page.divisions.flatMap(\.articles).map(\.title)
        XCTAssertEqual(titles, ["Creation", "Light"])
        let place = try XCTUnwrap(DictionaryArticlePlace(.dictionaryEntry(moduleID: "terms", key: "LIGHT", anchor: nil)))
        let catalog = try reads.catalog()
        let terms = try XCTUnwrap(catalog.shelf.dictionaries.first { $0.moduleID == "terms" })
        let roots = try XCTUnwrap(catalog.shelf.lexicons.first { $0.moduleID == "roots" })
        let table = try reads.page(roots, { try $0.tableExists("dictionary_entries") })
        XCTAssertEqual(table, true)
        XCTAssertEqual(try reads.entries(roots, after: nil)?.sections.first?.entries.first?.key, "H1254")
        XCTAssertEqual(try reads.articles(terms, after: nil)?.divisions.flatMap(\.articles).map(\.title), titles)
        XCTAssertTrue(try XCTUnwrap(reads.resolve(place)).module.isHeadword)
        let link = try XCTUnwrap(reads.resolveDictionaryLink(place))
        XCTAssertEqual(link.entry.key, "light")
        let article = try XCTUnwrap(link.article)
        XCTAssertEqual(article.summary.title, "Light")
        XCTAssertEqual(article.blocks.count, 2)
        let media = try reads.media(moduleID: "terms")
        XCTAssertEqual(media.map(\.filename), ["dawn.png"])
        XCTAssertEqual(article.media.map(\.id), ["dawn"])
        let opened = try await DictionaryArticlePages.read(place, fontSize: 17, user: store)
        XCTAssertEqual(opened?.mediaByID["dawn"]?.filename, "dawn.png")
        let resolves = try await DictionaryArticlePages.contains(place, user: store)
        XCTAssertTrue(resolves)
        values += [try encoder.encode(titles), try encoder.encode(article.blocksJSON), try encoder.encode(media)]

        var filter = ModuleSearchFilter(types: [.dictionary], includeBundledDictionaries: false)
        let sources = try reads.searchDatabases(filter: filter)
        var searched: [String] = []
        for source in sources {
            try source.read { db in searched += try source.modules(db).map(\.id) }
        }
        XCTAssertEqual(searched, ids)
        XCTAssertEqual(try reads.bundledHeadwords().map(\.moduleId),
                       ["ubs_fauna", "bible_teaching", "ubs_realia", "open_bible_dictionary", "ubs_flora"])
        let query = LampSearchQuery("create")
        let words = try reads.searchEntries(query: query, filter: filter, limit: 5)
        XCTAssertEqual(words.map(\.id), [entry.id])
        let search = ModuleSearch(database: store)
        let articles = try search.search(query: "first", filter: filter)
        XCTAssertEqual(articles.map(\.strongsKey), ["light"])
        XCTAssertEqual(articles.first?.articlePlace?.moduleID, LampExactID("terms"))
        XCTAssertTrue(try XCTUnwrap(articles.first).snippet.contains("<mark>first</mark>"))
        filter.strongsKey = "H1254"
        let byKey = try reads.searchEntries(query: nil, filter: filter, limit: 5)
        XCTAssertEqual(byKey.map(\.id), [entry.id])
        XCTAssertEqual(try search.search(query: "", filter: filter).map(\.id), [entry.id])
        for hit in words + byKey + articles {
            values.append(try encoder.encode([hit.id, hit.moduleId, hit.moduleName, hit.title, hit.snippet]))
        }
        return values
    }

    func testCatalogListsAndOpensEverySource() async throws {
        let store = try UserModulesFixture.settled(in: self)
        try await convert(store)
        let catalog = try await PhoneDictionaryCatalog.load(user: store)
        XCTAssertTrue(catalog.unreadable.isEmpty)
        XCTAssertEqual(catalog.shelf.dictionaries.filter { !$0.isBundled }.map(\.moduleID), ["terms"])
        XCTAssertFalse(try XCTUnwrap(catalog.shelf.dictionaries.first { $0.moduleID == "terms" }).listsEntries)
        XCTAssertEqual(catalog.shelf.lexicons.filter { !$0.isBundled }.map(\.moduleID), ["roots"])
        let bundled = try XCTUnwrap(catalog.shelf.lexicons.first { $0.moduleID == "strongs_greek" })
        XCTAssertTrue(bundled.isBundled)
        let target = DictionaryArticlePlace(moduleID: bundled.moduleID, key: "G26")
        let available = try await DictionaryArticlePages.contains(target, user: store)
        XCTAssertTrue(available)
        let terms = PhoneDictionaryCatalog.Scope.source(LampExactID("terms"))
        guard case .dictionaries(let index) = try await catalog.listing(terms, user: store),
              case .lexicon(let list) = try await catalog.listing(.source(LampExactID("roots")), user: store)
        else { return XCTFail("Wrong source kind") }
        XCTAssertEqual(index.sections.flatMap(\.entries).map(\.title), ["Creation", "Light"])
        XCTAssertEqual(list.sections.flatMap(\.entries).map(\.key), ["H1254"])
        let hits = try await catalog.search("first", in: terms, user: store)
        XCTAssertEqual(hits.map(\.id.key.string), ["light"])
        let page = try await DictionaryArticlePages.read(.init(moduleID: "roots", key: "H1254"), fontSize: 16, user: store)
        XCTAssertEqual(page?.lexicon?.lexiconKey, "user-roots")
        XCTAssertEqual(page?.senses.first?.definitionText, "to create")
    }

    func testSourceMenuUsesFullNamesAndRealBundleIDs() async throws {
        let store = try UserModulesFixture.settled(in: self)
        try await convert(store)
        let catalog = try await PhoneDictionaryCatalog.load(user: store)
        let choices = catalog.choices
        XCTAssertEqual(choices.map(\.title), [
            "All Dictionaries", "Animals in the Bible", "Bible Teaching", "Human-made Things in the Bible",
            "Open Bible Dictionary (Lamp edition)", "Plants and Trees in the Bible", "Themes",
            "Brown-Driver-Briggs Hebrew and English Lexicon",
            "Hebrew roots", "Strong's Greek Dictionary", "Strong's Hebrew Dictionary",
            "Translators Brief Lexicon of Extended Strong's for Greek", "UBS Dictionary of the Greek New Testament"
        ])
        XCTAssertEqual(choices.map(\.id.stored), ["", "ubs_fauna", "bible_teaching", "ubs_realia",
                                                  "open_bible_dictionary", "ubs_flora", "terms", "bdb", "roots",
                                                  "strongs_greek", "strongs_hebrew", "tbesg", "ubs_greek"])
        XCTAssertTrue(choices.dropFirst().prefix(6).allSatisfy { $0.kind == .dictionary })
        XCTAssertTrue(choices.dropFirst(7).allSatisfy { $0.kind == .lexicon })
        guard case .dictionaries(let index) = try await catalog.listing(.allDictionaries, user: store)
        else { return XCTFail("Expected the dictionaries") }
        let titles = Set(index.sections.flatMap(\.entries).map(\.title))
        XCTAssertTrue(titles.isSuperset(of: ["Light", "Ebenezer", "Winnowing fork"]), "Installed and bundled together")
        let greek = try XCTUnwrap(catalog.shelf.lexicons.first { $0.moduleID == "strongs_greek" })
        XCTAssertTrue(greek.isBundled)
        guard case .lexicon(let list) = try await catalog.listing(.source(greek.id), user: store)
        else { return XCTFail("Expected a lexicon") }
        let keys = list.sections.flatMap(\.entries).map(\.key)
        XCTAssertTrue(keys.contains("G26"))
        XCTAssertTrue(keys.contains("G5624"))
        XCTAssertEqual(list.sections.first?.letter, "Α")
    }

    func testCapsuleAbbreviationsStayWithTheirSources() async throws {
        let store = try UserModulesFixture.settled(in: self)
        try await convert(store)
        let catalog = try await PhoneDictionaryCatalog.load(user: store)
        let choices = catalog.choices
        XCTAssertEqual(choices.first { $0.id.stored == "bdb" }?.abbreviation, "BDB")
        XCTAssertEqual(choices.first { $0.id.stored == "tbesg" }?.abbreviation, "TBESG")
        XCTAssertEqual(choices.first { $0.id.stored == "roots" }?.abbreviation, "WS", "Use the installed abbreviation in the capsule")
        XCTAssertNil(choices.first { $0.id.stored == "terms" }?.abbreviation)
        let scope = PhoneDictionaryCatalog.Scope.source(LampExactID("roots"))
        let hits = try await catalog.search("create", in: scope, user: store)
        XCTAssertEqual(hits.map(\.source), ["Hebrew roots"])
    }

    func testCatalogReportsDamagedFileAndKeepsOtherSources() async throws {
        let store = try UserModulesFixture.settled(in: self)
        try await convert(store)
        let database = try XCTUnwrap(store.phone.library.installedDatabaseURL(moduleID: "roots"))
        try Data("broken".utf8).write(to: database, options: .atomic)
        let catalog = try await PhoneDictionaryCatalog.load(user: store)
        XCTAssertEqual(catalog.unreadable, [LampExactID("roots")])
        XCTAssertFalse(catalog.shelf.lexicons.contains { $0.moduleID == "roots" })
        XCTAssertEqual(catalog.shelf.dictionaries.filter { !$0.isBundled }.map(\.moduleID), ["terms"])
        XCTAssertTrue(catalog.shelf.lexicons.contains { $0.moduleID == "bdb" })
    }

    func testEveryReadAfterFetchAndRebuild() async throws {
        var found: [[Data]] = []
        for fetch in [true, false] {
            let (store, server, _) = try await UserModulesFixture.agreed(in: self)
            try await convert(store, fetching: fetch ? server : nil)
            try await found.append(answers(store))
        }
        XCTAssertEqual(found[0], found[1])
    }

    func testTiesVanishedAndDamagedFilesInListsAndSearch() async throws {
        for damage in [false, true] {
            let store = try UserModulesFixture.settled(in: self)
            try store.write { db in
                try db.execute(sql: """
                    INSERT INTO modules (id, type, name, key_type, file_path)
                    VALUES ('alpha', 'dictionary', 'Themes', 'headword', 'alpha.lamp');
                    INSERT INTO dictionary_entries (id, module_id, key, lemma)
                    VALUES ('legacy-id', 'alpha', 'light', 'Light');
                    INSERT INTO dictionary_articles (id, module_id, key, title, order_index, blocks_json, search_text)
                    VALUES ('alpha:light', 'alpha', 'light', 'Light', 0, '[]', 'The first light.');
                    """)
            }
            let filter = ModuleSearchFilter(types: [.dictionary], moduleIds: ["alpha", "terms"],
                                            includeBundledDictionaries: false)
            let search = ModuleSearch(database: store)
            func check(_ expected: [String]) throws {
                XCTAssertEqual(try store.registry.getAllModules(type: .dictionary).map(\.id), ["roots"] + expected)
                let entries = try store.dictionaries.searchEntries(query: LampSearchQuery("light"), filter: filter, limit: 5)
                XCTAssertEqual(entries.map(\.moduleId), expected)
                let hits = try search.search(query: "first", filter: filter)
                XCTAssertEqual(hits.map(\.moduleId), expected)
                XCTAssertEqual(hits.map { $0.articlePlace?.moduleID.string }, expected.map(Optional.some))
                let page = try search.searchByKind(query: "first", filter: filter, limit: 1)
                XCTAssertEqual(page.results.map(\.moduleId), [expected[0]])
                XCTAssertEqual(page.moreIn, expected.count == 1 ? [] : [.dictionary])
            }
            try await convert(store)
            let files = try store.phone.installedModules().sorted { $0.module.id > $1.module.id }
            try await store.phone.load { files }
            try check(["alpha", "terms"])
            XCTAssertEqual(try store.dictionaries.getDictionaryEntry(id: "legacy-id")?.moduleId, "alpha")
            if damage {
                let database = try XCTUnwrap(store.phone.library.installedDatabaseURL(moduleID: "alpha"))
                try Data("broken".utf8).write(to: database, options: .atomic)
                XCTAssertThrowsError(try store.dictionaries.getModule(id: "alpha"))
            } else {
                let file = try XCTUnwrap(files.first { $0.module.id == "alpha" })
                try FileManager.default.removeItem(at: file.fileURL)
                XCTAssertNil(try store.registry.getModule(id: "alpha"))
                XCTAssertNil(try store.dictionaries.getDictionaryEntry(moduleId: "alpha", key: "light"))
            }
            try check(["terms"])
            XCTAssertNil(try store.dictionaries.getDictionaryEntry(id: "legacy-id"))
        }
    }

    @MainActor func testHighlightCreationBeforeFirstListingAvoidsClaimedDictionary() async throws {
        let store = try UserModulesFixture.empty(in: self)
        let json = #"""
            {"meta":{"schemaVersion":"3.1","id":"demo-highlights","type":"dictionary",
                     "name":"Themes","keyType":"headword","language":"english"},
             "entries":[{"key":"light","lemma":"Light",
                         "blocks":[{"type":"paragraph","content":{"text":"The first light."}}]}]}
            """#
        let compiled = try LampModuleCompiler().compile(
            data: Data(json.utf8), sourceFilename: "demo-highlights.json",
            destinationURL: store.documentsURL.appendingPathComponent("demo-highlights.lamp")
        )
        _ = try await store.phone.conversionLibrary.install(from: compiled.outputURL)
        try store.write { try store.recordClaim(.dictionary, in: $0) }
        try store.saveModule(Module(id: "demo-highlights-2", type: .notes, name: "Notes", filePath: "notes.lamp"))
        XCTAssertNil(store.phone.installedModuleFiles)
        XCTAssertTrue(store.isClaimed(.dictionary))
        let set = try await HighlightManager(database: store).createHighlightSet(translationId: "DEMO")
        XCTAssertEqual(set.moduleId, "demo-highlights-3")
        XCTAssertEqual(try store.getHighlightSet(id: set.id)?.moduleId, set.moduleId)
        let module = try XCTUnwrap(store.registry.getModule(id: set.moduleId))
        XCTAssertEqual(module.type, .highlights)
        var competing = set
        competing.id = UUID().uuidString
        XCTAssertFalse(try store.createHighlightSet(competing, module: module))
        XCTAssertNil(try store.getHighlightSet(id: competing.id))
    }

    @MainActor func testMenuCapturedDuringFirstHighlightSavesBothMarksInThatSet() async throws {
        guard #available(iOS 26, *) else { throw XCTSkip("Task.immediate needs iOS 26") }
        let store = try UserModulesFixture.empty(in: self)
        let manager = HighlightManager(database: store)
        await manager.loadSetsForTranslation("DEMO")
        // Start resolution up to its first suspension. The queued creation
        // can't publish on main until after the edit menu takes its target.
        let first = Task.immediate { try await manager.resolved(manager.target) }
        let menu = manager.target
        XCTAssertNil(menu.setId)
        let a = try await first.value
        let id = try XCTUnwrap(a.setId)
        try await manager.mark([.init(ref: 1001001, sc: 0, ec: 3)], style: .highlight, color: .green, to: a)
        let later = try await manager.resolved(menu)
        try await manager.mark([.init(ref: 1001002, sc: 0, ec: 4)], style: .highlight, color: .pink, to: later)
        XCTAssertEqual(manager.activeSetId, id)
        XCTAssertEqual(try store.getHighlightSets(forTranslation: "DEMO").map(\.id), [id])
        XCTAssertEqual(try store.getHighlights(setId: id, book: 1, chapter: 1).map(\.ref), [1001001, 1001002])

        // The captured translation still owns the mark after the reader moves.
        await manager.loadSetsForTranslation("OTHER")
        let away = try await manager.resolved(menu)
        XCTAssertEqual(away.setId, id)
        XCTAssertNil(manager.activeSetId)
        XCTAssertEqual(try store.getAllHighlightSets().count, 1)

        // A reload replaces the remembered ID if sync replaced the set.
        let original = try XCTUnwrap(store.getHighlightSet(id: id))
        try store.deleteHighlightSet(id: id)
        let synced = HighlightSet(moduleId: original.moduleId, name: "Synced", translationId: "DEMO")
        try store.saveHighlightSet(synced)
        await manager.loadSetsForTranslation("DEMO")
        await manager.loadSetsForTranslation("OTHER")
        let refreshed = try await manager.resolved(menu)
        XCTAssertEqual(refreshed.setId, synced.id)
    }

    @MainActor func testTwoQuickFirstHighlightsSharePendingCreation() async throws {
        guard #available(iOS 26, *) else { throw XCTSkip("Task.immediate needs iOS 26") }
        let store = try UserModulesFixture.empty(in: self)
        let manager = HighlightManager(database: store)
        await manager.loadSetsForTranslation("DEMO")
        let target = manager.target
        // Both requests reach the await before either can finish on main.
        let first = Task.immediate { try await manager.resolved(target) }
        let second = Task.immediate { try await manager.resolved(target) }
        let a = try await first.value
        let b = try await second.value
        try manager.addHighlight(ref: 1001001, startChar: 0, endChar: 3, style: .highlight, color: .green, to: a)
        try manager.addHighlight(ref: 1001002, startChar: 0, endChar: 4, style: .highlight, color: .pink, to: b)
        let id = try XCTUnwrap(a.setId)
        XCTAssertEqual(b.setId, id)
        XCTAssertEqual(try store.getAllHighlightSets().map(\.id), [id])
        XCTAssertEqual(try store.getHighlightCount(setId: id), 2)
    }

    @MainActor func testFirstHighlightActivatesDespiteSyncButSheetKeepsSelection() async throws {
        let store = try UserModulesFixture.empty(in: self)
        let manager = HighlightManager(database: store)
        await manager.loadSetsForTranslation("DEMO")
        let menu = manager.target
        // Change the selection after creation starts, just as its set is
        // published, so neither check depends on how long the ID search takes.
        let selection = manager.$availableSets.dropFirst().sink { _ in manager.activeSetId = "from-sync" }
        defer { selection.cancel() }
        let first = try await manager.resolved(menu)
        XCTAssertEqual(manager.activeSetId, try XCTUnwrap(first.setId))
        _ = try await manager.createHighlightSet(name: "Study")
        XCTAssertEqual(manager.activeSetId, "from-sync")
        let current = try await manager.resolved(menu)
        XCTAssertEqual(current.setId, "from-sync")
    }

    @MainActor func testExistingSetTogglesVerseBeforeReturning() async throws {
        let store = try UserModulesFixture.empty(in: self)
        let manager = HighlightManager(database: store)
        await manager.loadSetsForTranslation("DEMO")
        let set = try await manager.createHighlightSet()
        for count in [1, 0] {
            manager.highlightEntireVerse(1001001, textLength: 5) { XCTFail($0.localizedDescription) }
            XCTAssertEqual(try store.getHighlightCount(setId: set.id), count)
        }
    }

    func testHighlightInsertRejectsStaleClaimedRow() throws {
        let store = try UserModulesFixture.empty(in: self)
        let id = "demo-highlights"
        try store.saveModule(Module(id: id, type: .dictionary, name: "Old", filePath: "old.lamp"))
        try store.write { try store.recordClaim(.dictionary, in: $0) }
        let module = Module(id: id, type: .highlights, name: "New", filePath: "\(id).lamp")
        let set = HighlightSet(moduleId: id, name: module.name, translationId: "DEMO")
        XCTAssertThrowsError(try store.createHighlightSet(set, module: module)) { error in
            XCTAssertEqual((error as? GRDB.DatabaseError)?.resultCode, .SQLITE_CONSTRAINT)
        }
        XCTAssertEqual(try store.registry.oldModule(id: id, excluding: [])?.type, .dictionary)
        XCTAssertNil(try store.getHighlightSet(id: set.id))
    }

    private func brokenListing() throws -> ModuleDatabase {
        let store = try UserModulesFixture.empty(in: self)
        try store.write { try store.recordClaim(.dictionary, in: $0) }
        let root = store.phone.library.rootURL
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        try Data().write(to: root.appendingPathComponent("Modules"))
        return store
    }

    func testFailedDictionaryListingKeepsOtherModuleKinds() async throws {
        let store = try brokenListing()
        try store.saveModule(Module(id: "study", type: .notes, name: "Study", filePath: "study.lamp"))
        try store.saveModule(Module(id: "daily", type: .devotional, name: "Daily", filePath: "daily.lamp"))
        XCTAssertThrowsError(try store.registry.getAllModules(type: .dictionary))
        XCTAssertEqual(try store.registry.getAllModules().map(\.id).sorted(), ["daily", "study"])
    }

    func testTranslationImportRequiresDictionaryIDs() async throws {
        let store = try brokenListing()
        let sync = ModuleSyncManager(database: store)
        XCTAssertThrowsError(try sync.translationImportLibrary())
        // The same guard succeeds once the library can list its files.
        try await store.phone.load { [] }
        try store.saveModule(Module(id: "study", type: .notes, name: "Study", filePath: "study.lamp"))
        XCTAssertTrue(try sync.translationImportLibrary().otherModuleIDs.contains("study"))
    }

    @MainActor func testCreateModuleReportsFailedCheckAndChangedDetails() async throws {
        let draft = CreateModuleView.Draft(type: .notes, name: "Study", description: "Café")
        let broken = try brokenListing()
        do {
            _ = try await draft.checkedModule(database: broken) { draft }
            XCTFail("Created without checking installed IDs")
        } catch {
            XCTAssertFalse(error.localizedDescription.isEmpty)
        }
        let store = try UserModulesFixture.empty(in: self)
        for changed in [
            CreateModuleView.Draft(type: .devotional, name: draft.name, description: draft.description),
            CreateModuleView.Draft(type: .notes, name: "Other", description: draft.description),
            CreateModuleView.Draft(type: .notes, name: draft.name, description: "Cafe\u{301}")
        ] {
            do {
                _ = try await draft.checkedModule(database: store) { changed }
                XCTFail("Used an ID checked for different details")
            } catch CreateModuleView.CreationError.detailsChanged {}
        }
        let module = try await draft.checkedModule(database: store) { draft }
        XCTAssertEqual(module.id, "study")
    }

    func testPaneLexiconExcludesHeadwordSensesFromLookupAndSearch() async throws {
        let store = try UserModulesFixture.settled(in: self)
        try await convert(store)
        let modules = ModuleSearch(database: store).getSearchableModules()
        let result = ModuleSearchResult(id: "1", moduleId: "terms", moduleName: "Terms", moduleType: .dictionary,
                                        title: "Light (light)", snippet: "", verseId: nil, rank: 0, strongsKey: "light")
        XCTAssertTrue(modules.contains { $0.id == "terms" && $0.isHeadwordDictionary })
        XCTAssertFalse(result.isLexiconHit(in: modules))
        XCTAssertTrue(LexiconLookup.allEntries(for: "light", database: store).contains { $0.lexiconKey == "user-terms" })
        XCTAssertFalse(LexiconLookup.allEntries(for: "light", database: store, lexiconsOnly: true)
            .contains { $0.lexiconKey == "user-terms" })
    }

    @MainActor func testLexiconAndStrongsDefinitionLoadOffMain() async throws {
        let store = try UserModulesFixture.settled(in: self)
        try await convert(store)
        XCTAssertThrowsError(try store.dictionaries.getAllModules()) { XCTAssertTrue($0 is PhoneLibrary.ReadError) }
        let ref = await LexiconLookup.reference("LIGHT", source: "user-terms", database: store)
        XCTAssertEqual(ref?.lexiconKey, "user-terms")
        XCTAssertEqual(ref?.lemma, "Light")
        let entries = await StrongsDefinitionPage.loadEntries(for: "H1254", database: store, settings: UserSettings())
        XCTAssertEqual(entries.first { $0.lexiconKey == "user-roots" }?.lemma, "ברא")
        XCTAssertTrue(entries.contains { $0.lexiconKey == "strongs" })
        let loader = LexiconLoader()
        for key in ["H99999", "H1254"] {
            loader.load(strongs: [key], restrictToLexicon: "user-roots",
                        hebrewLexiconOrder: "", greekLexiconOrder: "", database: store)
        }
        await until("the entries have loaded") { !loader.isLoading }
        XCTAssertEqual(loader.cachedParsedData[LampExactID("user-roots")]?.first?.entry.lemma, "ברא")
    }

    #if DEBUG
    func testCancellationEscapesDictionaryListAndSearch() async throws {
        let store = try UserModulesFixture.settled(in: self)
        try await convert(store)
        let reopened = try ModuleDatabase(at: store.fileURL)
        reopened.phone.afterOpen.withLock { hook in
            hook = { throw CancellationError() }
        }
        XCTAssertThrowsError(try reopened.dictionaries.getAllModules()) { XCTAssertTrue($0 is CancellationError) }
        XCTAssertThrowsError(try reopened.registry.getAllModules()) { XCTAssertTrue($0 is CancellationError) }
        let search = ModuleSearch(database: reopened)
        XCTAssertThrowsError(try search.search(query: "light", filter: .init(types: [.dictionary]))) {
            XCTAssertTrue($0 is CancellationError)
        }
    }
    #endif

    func testArticleGatherErrorsEscapeTheFileFallback() async throws {
        let store = try UserModulesFixture.settled(in: self)
        try await convert(store)
        let sources = LampModuleSearchSources(
            shape: ModuleSearch.resultShape,
            databases: { _ in try store.dictionaries.searchDatabases(filter: .default) },
            results: { _, _, _, _ in [] },
            translations: { [] }, verses: nil, dictionaries: nil, plans: nil, highlights: nil
        )
        let request = LampModuleSearchRequest(query: "light", kinds: [.dictionary], includesDictionaryArticles: true)
        XCTAssertThrowsError(try LampModuleSearch.gather(request, perKind: 2, from: sources)) {
            XCTAssertTrue($0 is LampModuleSearch.ResultsNotOneForEachHit)
        }
    }

    /// Two IDs that differ only in case share a folder on some disks, so
    /// neither gets one. Which others count follows where the kind is read.
    func testCarriedPicturesAvoidDictionariesWhereTheKindIsRead() async throws {
        enum Twin { case none, oldStore, library }
        let refused = LampModuleMediaReport.Outcome.leftAlone(.noPlaceHere)
        for (twin, claimed, outcome) in [
            (.none, false, .placed), (.oldStore, false, refused), (.oldStore, true, .placed), (.library, true, refused)
        ] as [(Twin, Bool, LampModuleMediaReport.Outcome)] {
            let label = "\(twin) claimed=\(claimed)"
            let store = try UserModulesFixture.empty(in: self)
            let documents = store.documentsURL
            func compile(_ id: String) throws -> URL {
                let folder = documents.appendingPathComponent(UUID().uuidString)
                try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
                return try LampModuleCompiler().compile(
                    data: Data(UserModulesFixture.terms.replacingOccurrences(of: #""id":"terms""#, with: #""id":"\#(id)""#).utf8),
                    sourceFilename: "\(id).json", destinationURL: folder.appendingPathComponent("\(id).lamp")
                ).outputURL
            }
            switch twin {
            case .none: break
            case .oldStore:
                try store.saveModule(Module(id: "WORDS", type: .dictionary, name: "Other", filePath: "WORDS.lamp"))
            case .library: _ = try await store.phone.conversionLibrary.install(from: compile("WORDS"))
            }
            if claimed { try store.write { try store.recordClaim(.dictionary, in: $0) } }
            try await store.phone.load()

            let database = documents.appendingPathComponent("carrying.sqlite")
            try LampZlib.decompress(fileAt: compile("words"), to: database)
            let picture = Data("dawn".utf8)
            let queue = try DatabaseQueue(path: database.path)
            try await queue.write { db in
                try db.execute(sql: """
                    CREATE TABLE module_media (path TEXT NOT NULL PRIMARY KEY, size INTEGER NOT NULL,
                        sha256 TEXT NOT NULL, bytes BLOB NOT NULL);
                    INSERT INTO module_media VALUES ('dawn.png', ?, ?, ?)
                    """, arguments: [picture.count, LibrarySyncPass.digest(picture), picture])
            }
            try queue.close()
            let prepared = try LampModuleMedia.prepare(
                databaseAt: database, moduleID: "words", kind: .dictionary,
                stagingFolder: documents.appendingPathComponent("media")
            )
            var placed: [LampModuleMedia.Placed] = []
            let report = try ModuleSyncManager.forPass(in: store).placeCarriedMedia(
                prepared, of: "words", type: .dictionary, libraryPaths: [],
                conversionCache: ModuleMediaStorage(documentsURL: documents),
                stagingFolder: documents.appendingPathComponent("placing"), placed: &placed
            )
            XCTAssertEqual(report.files.map(\.outcome), [outcome], label)
            let cache = documents.appendingPathComponent("DictionaryMediaCache")
            let folders = (try? FileManager.default.contentsOfDirectory(atPath: cache.path)) ?? []
            XCTAssertEqual(folders, outcome == .placed ? ["words"] : [], label)
            if outcome == .placed {
                XCTAssertEqual(try Data(contentsOf: cache.appendingPathComponent("words/dawn.png")), picture, label)
            }
        }
    }

    func testNullSetsAsideModuleAndNamesColumn() async throws {
        let store = try UserModulesFixture.settled(in: self)
        // An older landing with a weaker title constraint.
        try store.write { db in
            try db.execute(sql: """
                ALTER TABLE dictionary_articles RENAME COLUMN title TO old_title;
                ALTER TABLE dictionary_articles ADD COLUMN title TEXT;
                """)
        }
        await conversion(store).run(nil)
        XCTAssertTrue(store.isClaimed(.dictionary))
        XCTAssertFalse(try store.phone.installedModules().contains { $0.module.id == "terms" })
        do {
            try await ModuleRebuild.withDatabase(kind: .dictionary, moduleID: "terms", from: store.fileURL) { _ in
                XCTFail("Rebuilt without a title")
            }
        } catch ModuleRebuild.Failure.notRebuildable(let kind, let id, let reason) {
            XCTAssertEqual(kind, .dictionary)
            XCTAssertEqual(id, "terms")
            XCTAssertEqual(reason, "dictionary_articles.title")
        }
    }

    func testChangedArticleMediaOrBibliographyPreventsFlip() async throws {
        for sql in ["UPDATE dictionary_articles SET media_json = NULL", "UPDATE modules SET editor = 'Changed' WHERE id = 'roots'"] {
            let store = try UserModulesFixture.settled(in: self)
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
            XCTAssertFalse(store.isClaimed(.dictionary))
        }
    }
}

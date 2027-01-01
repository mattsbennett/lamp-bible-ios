import Combine
import Foundation
import GRDB
import LampCore
import LampModuleKit
import os
import SwiftUI
import UIKit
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
        let articles = try await search.search(query: "first", filter: filter)
        XCTAssertEqual(articles.map(\.strongsKey), ["light"])
        XCTAssertEqual(articles.first?.articlePlace?.moduleID, LampExactID("terms"))
        XCTAssertTrue(try XCTUnwrap(articles.first).snippet.contains("<mark>first</mark>"))
        filter.strongsKey = "H1254"
        let byKey = try reads.searchEntries(query: nil, filter: filter, limit: 5)
        XCTAssertEqual(byKey.map(\.id), [entry.id])
        let foundByKey = try await search.search(query: "", filter: filter)
        XCTAssertEqual(foundByKey.map(\.id), [entry.id])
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
            func check(_ expected: [String]) async throws {
                XCTAssertEqual(try store.registry.getAllModules(type: .dictionary).map(\.id), ["roots"] + expected)
                let entries = try store.dictionaries.searchEntries(query: LampSearchQuery("light"), filter: filter, limit: 5)
                XCTAssertEqual(entries.map(\.moduleId), expected)
                let hits = try await search.search(query: "first", filter: filter)
                XCTAssertEqual(hits.map(\.moduleId), expected)
                XCTAssertEqual(hits.map { $0.articlePlace?.moduleID.string }, expected.map(Optional.some))
                let page = try await search.searchByKind(query: "first", filter: filter, limit: 1)
                XCTAssertEqual(page.results.map(\.moduleId), [expected[0]])
                XCTAssertEqual(page.moreIn, expected.count == 1 ? [] : [.dictionary])
            }
            try await convert(store)
            let files = try store.phone.installedModules().sorted { $0.module.id > $1.module.id }
            try await store.phone.load { files }
            try await check(["alpha", "terms"])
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
            try await check(["terms"])
            XCTAssertNil(try store.dictionaries.getDictionaryEntry(id: "legacy-id"))
        }
    }

    @MainActor func testMenuCapturedDuringFirstHighlightSavesBothMarksInThatSet() async throws {
        guard #available(iOS 26, *) else { throw XCTSkip("Task.immediate needs iOS 26") }
        let store = try UserModulesFixture.empty(in: self)
        try await UserModulesFixture.move([.highlights], in: store)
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
        await manager.writeTail?.value
        let library = store.phone.library
        let made = try await library.highlightSets(translationID: "DEMO"), marks = try await library.verseHighlights(setIDs: [id])
        XCTAssertEqual(made.map(\.id), [id])
        XCTAssertEqual(marks.map(\.reference).sorted(), [1001001, 1001002])

        // The captured translation still owns the mark after the reader moves.
        await manager.loadSetsForTranslation("OTHER")
        let away = try await manager.resolved(menu)
        XCTAssertEqual(away.setId, id)
        XCTAssertNil(manager.activeSetId)
        let sets = try await library.highlightSets()
        XCTAssertEqual(sets.count, 1)

        // A reload replaces the remembered ID if sync replaced the set.
        try await library.deleteHighlightSet(id: id)
        let synced = try await library.saveHighlightSet(.init(name: "Synced", translationID: "DEMO"))
        await manager.loadSetsForTranslation("DEMO")
        await manager.loadSetsForTranslation("OTHER")
        let refreshed = try await manager.resolved(menu)
        XCTAssertEqual(refreshed.setId, synced.id)
    }

    @MainActor func testTwoQuickFirstHighlightsSharePendingCreation() async throws {
        guard #available(iOS 26, *) else { throw XCTSkip("Task.immediate needs iOS 26") }
        let store = try UserModulesFixture.empty(in: self)
        try await UserModulesFixture.move([.highlights], in: store)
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
        await manager.writeTail?.value
        let sets = try await store.phone.library.highlightSets(), count = try await HighlightStore(database: store).count(setID: id)
        XCTAssertEqual(sets.map(\.id), [id])
        XCTAssertEqual(count, 2)
    }

    @MainActor func testFirstHighlightActivatesDespiteSyncButSheetKeepsSelection() async throws {
        let store = try UserModulesFixture.empty(in: self)
        try await UserModulesFixture.move([.highlights], in: store)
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
        try await UserModulesFixture.move([.highlights], in: store)
        let manager = HighlightManager(database: store)
        await manager.loadSetsForTranslation("DEMO")
        let set = try await manager.createHighlightSet()
        for count in [1, 0] {
            manager.highlightEntireVerse(1001001, textLength: 5) { XCTFail($0.localizedDescription) }
            XCTAssertEqual(manager.getHighlights(for: 1001001).count, count)
            await manager.writeTail?.value
            let saved = try await HighlightStore(database: store).count(setID: set.id)
            XCTAssertEqual(saved, count)
        }
    }

    /// The installed files can't be listed. The collection of notes `study`,
    /// which is no file, was listed before that.
    private func brokenListing() async throws -> ModuleDatabase {
        let store = try UserModulesFixture.empty(in: self)
        try await store.write { for kind in [ModuleType.dictionary, .notes] { try store.recordClaim(kind, in: $0) } }
        try await store.phone.library.createEditableModule(kind: .notes, name: "Study")
        try await store.phone.refreshEditableNotes()
        let modules = store.phone.library.rootURL.appendingPathComponent("Modules")
        try FileManager.default.removeItem(at: modules)
        try Data().write(to: modules)
        return store
    }

    func testFailedDictionaryListingKeepsOtherModuleKinds() async throws {
        let store = try await brokenListing()
        XCTAssertThrowsError(try store.registry.getAllModules(type: .dictionary))
        XCTAssertEqual(try store.registry.getAllModules().map(\.id).sorted(), ["notes", "study"])
    }

    func testTranslationImportRequiresDictionaryIDs() async throws {
        let store = try await brokenListing()
        let sync = ModuleSyncManager(database: store)
        XCTAssertThrowsError(try sync.translationImportLibrary())
        // The same guard succeeds once the library can list its files.
        try FileManager.default.removeItem(at: store.phone.library.rootURL.appendingPathComponent("Modules"))
        try await store.phone.load()
        XCTAssertTrue(try sync.translationImportLibrary().otherModuleIDs.contains("study"))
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
        do {
            _ = try await ModuleSearch(database: reopened).search(query: "light", filter: .init(types: [.dictionary]))
            XCTFail("Cancelled")
        } catch { XCTAssertTrue(error is CancellationError, "\(error)") }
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

/// A long entry opens without holding the main thread: its links are placed
/// in one reading of the text, its senses are rows built as they near the
/// screen, and a long text is built and laid out on another thread. Work is
/// counted, not timed.
final class LexiconEntryRowTests: XCTestCase {
    private func entry(_ key: String, in lexicon: String) throws -> LexiconEntry {
        try XCTUnwrap(LexiconLookup.allEntries(for: key).first { $0.lexiconKey == lexicon }, "\(key) in \(lexicon)")
    }

    func testAllOfATextsLinksArePlacedInOneReadingOfIt() {
        let words = (0..<300).map { "word\($0)" }
        let text = words.joined(separator: " ")
        var start = 0
        let annotations = words.enumerated().map { index, word in
            // The last offsets are broken: the words still find their place.
            let broken = index >= 290 ? 10_000 : 0
            defer { start += word.count + 1 }
            return CommentaryAnnotation(
                type: .strongs, start: start + broken, end: start + broken + word.count, text: word,
                data: CommentaryAnnotationData(strongs: "H\(index + 1)")
            )
        }
        let definition = LexiconDefinition(text: AnnotatedText(text: text, annotations: annotations), fontSize: 16, baseOffset: 7)
        let readings = OSAllocatedUnfairLock(initialState: 0)
        let drawn = AnnotationPlaces.$reading.withValue({ readings.withLock { $0 += 1 } }) { definition.drawn() }
        XCTAssertEqual(readings.withLock { $0 }, 2, "Once to colour the links, once to number them")
        XCTAssertEqual(drawn.items.map(\.index), Array(7..<307))
        let string = text as NSString
        XCTAssertEqual(definition.links().compactMap(\.range).map(string.substring(with:)), words)

        readings.withLock { $0 = 0 }
        let count = AnnotationPlaces.$reading.withValue({ readings.withLock { $0 += 1 } }) {
            countPopoverItemsInField(.annotated(definition.text))
        }
        XCTAssertEqual(count, 300)
        XCTAssertEqual(readings.withLock { $0 }, 1)
    }

    /// A shifted annotation takes the place nearest it where its words are,
    /// the earlier of two as near, and no place past that is looked for.
    func testAShiftedLinkIsLookedForNoFurtherThanItsNearestPlace() {
        func nearest(_ words: String, to anchor: Int, in text: NSString) -> NSRange? {
            (0..<text.length).map { NSRange(location: $0, length: (words as NSString).length) }
                .filter { NSMaxRange($0) <= text.length && text.substring(with: $0) == words }
                .min { abs($0.location - anchor) < abs($1.location - anchor) }
        }
        for (words, between) in [("v. 5", " and "), ("aa", "a"), ("כָּל", " אֲשֶׁר ")] {
            let text = Array(repeating: words, count: 60).joined(separator: between)
            let scalars = text.unicodeScalars.count
            let places = AnnotationPlaces(text), offsets = LampVerseOffsets(text)
            let searches = OSAllocatedUnfairLock(initialState: 0)
            AnnotationPlaces.$searching.withValue({ searches.withLock { $0 += 1 } }) {
                for start in 0...(scalars + 3) {
                    // Too long by one, so it never reads as its own words.
                    let end = start + words.unicodeScalars.count + 1
                    let annotation = CommentaryAnnotation(type: .strongs, start: start, end: end, text: words)
                    let given = end <= scalars ? offsets.utf16Range(fromScalar: start, to: end) : nil
                    let anchor = given?.location ?? min(start, text.utf16.count)
                    XCTAssertEqual(places.nsRange(of: annotation, byText: true), nearest(words, to: anchor, in: text as NSString), "\(words) at \(start)")
                }
            }
            XCTAssertLessThanOrEqual(searches.withLock { $0 }, 2 * (scalars + 4), words)
        }
        let absent = CommentaryAnnotation(type: .strongs, start: 1, end: 3, text: "nowhere")
        XCTAssertEqual(AnnotationPlaces("a text").nsRange(of: absent, byText: true), NSRange(location: 1, length: 2))
    }

    /// The numbers a row's links start from, and the page's list of them,
    /// are what counting through the senses gives, whichever rows are built.
    func testAnEntrysRowsNumberItsLinksAsTheyAreCounted() throws {
        for (key, lexicon) in [
            ("H3605", "bdb"), ("H6213", "bdb"), ("H1697", "bdb"), ("H1980", "bdb"), ("H3605", "strongs"),
            ("G2316", "ubs_greek"), ("G1537", "tbesg"), ("G26", "strongs"),
        ] {
            let name = "\(key) in \(lexicon)"
            let entry = try entry(key, in: lexicon)
            XCTAssertEqual(entry.outline.rows.count, entry.parsedSenses.count, name)
            XCTAssertEqual(entry.outline.rows.map(\.mark), DictionarySense.marks(for: entry.parsedSenses), name)
            var next = 0
            var drawn: [LexiconTappableItem] = []
            for (row, sense) in zip(entry.outline.rows, entry.parsedSenses) {
                XCTAssertEqual(row.shortDefinitionOffset, next, name)
                let short = countPopoverItemsInField(sense.displayedShortDefinition(in: lexicon), references: sense.references)
                XCTAssertEqual(row.definitionOffset, next + short, name)
                for (field, offset) in [
                    (row.shortDefinition, row.shortDefinitionOffset), (sense.definition, row.definitionOffset),
                    (sense.derivation, row.derivationOffset),
                ] {
                    guard let field, field.hasAnnotations else { continue }
                    drawn += LexiconDefinition(text: field.asAnnotatedText, fontSize: 16, sourceLexicon: lexicon,
                                               baseOffset: 40 + offset).drawn().items
                }
                next += countPopoverItemsInSense(sense, in: lexicon)
            }
            XCTAssertEqual(next, countPopoverItemsInEntry(entry, hasSenses: true, senses: entry.parsedSenses), name)
            XCTAssertEqual(entry.linkItems(baseOffset: 40), drawn, name)
            XCTAssertEqual(drawn.map(\.index), Array(40..<40 + next), name)
        }
    }

    func testOnlyALonePartOfSpeechIsLiftedToTheHeadword() {
        func lifted(_ parts: [String?]) -> String? {
            LexiconSenseOutline(parts.map { DictionarySense(partOfSpeech: $0, gloss: "g") }, in: "bdb").liftedPartOfSpeech
        }
        XCTAssertEqual(lifted(["noun", nil, ""]), "noun")
        XCTAssertNil(lifted(["noun", "verb"]))
        XCTAssertNil(lifted([nil, "verb"]))
        XCTAssertNil(lifted([]))
    }

    // MARK: Long texts as they change

    /// Texts whose heights are guessed far too great, and far too small,
    /// before they are laid out: thin letters, and a line to each word.
    private static let thin = Array(repeating: "ill lit", count: 900).joined(separator: " ")
    private static let tall = Array(repeating: "ill", count: 700).joined(separator: "\n")
    private static let hebrew = Array(repeating: "בְּרֵאשִׁית בָּרָא אֱלֹהִים", count: 260).joined(separator: " ")
    private static let plainText = (1...900).map { "word\($0) H\($0) as in Gen 1:\($0 % 30 + 1)" }.joined(separator: "; ")

    /// An entry of one sense for each definition, as its JSON gives it.
    private func entry(definitions: [[String: Any]]) throws -> LexiconEntry {
        let json = String(decoding: try JSONSerialization.data(withJSONObject: definitions), as: UTF8.self)
        return LexiconEntry(id: "x", strongsId: "", lemma: "x", lexiconKey: "user-x", lexiconName: "x", sensesJson: json)
    }

    private func annotated(_ text: String, strongs: String = "H1") -> [String: Any] {
        ["text": text, "annotations": [["type": "strongs", "start": 0, "end": 4, "data": ["strongs": strongs]]]]
    }

    /// Calls `body` as each long text is built, before its layout.
    private func whenBuilt(_ body: @escaping @Sendable (CGFloat) -> Void) {
        LexiconLaidOutText.built.withLock { $0 = body }
        addTeardownBlock { LexiconLaidOutText.built.withLock { $0 = nil } }
    }

    func testALayoutNoLongerWantedStopsBeforeItIsMade() async {
        whenBuilt { _ in withUnsafeCurrentTask { $0?.cancel() } }
        LexiconDefinition.longLines.withLock { $0 = (0, 0) }
        let definition = LexiconDefinition(text: AnnotatedText(text: Self.hebrew), fontSize: 16)
        let made = await Task { await LexiconLaidOutText.make(definition, width: 300, scale: 3) != nil }.value
        XCTAssertFalse(made)
        XCTAssertEqual(LexiconDefinition.longLines.withLock { $0.away }, 0)
    }

    /// A page given another width while a text is being built gives up that
    /// one's layout.
    @MainActor
    func testAnotherWidthStopsTheLayoutForTheLast() async throws {
        let release = DispatchSemaphore(value: 0)
        let widths = OSAllocatedUnfairLock(initialState: [CGFloat]())
        let gaveUp = OSAllocatedUnfairLock<Bool?>(initialState: nil)
        whenBuilt { width in
            guard widths.withLock({ $0.append(width); return $0.count }) == 1 else { return }
            _ = release.wait(timeout: .now() + 20)
            gaveUp.withLock { $0 = Task.isCancelled }
        }
        let window = host(page(try entry(definitions: [["definition": annotated(Self.hebrew)]])))
        await until("the first is built") { widths.withLock { $0.count } == 1 }
        window.frame.size.width = 320
        await until("the second is built") { widths.withLock { $0.count } == 2 }
        release.signal()
        await until("the first has gone on") { gaveUp.withLock { $0 } != nil }
        XCTAssertEqual(gaveUp.withLock { $0 }, true)
        XCTAssertEqual(Set(widths.withLock { $0 }).count, 2)
    }

    /// A finished text stays as it is, whole and at its own height, until it
    /// has been laid out at the new width, and never on the main thread.
    @MainActor
    func testALongTextIsNotLaidOutOnTheMainThreadAtASecondWidth() async throws {
        let plain = LexiconEntry(id: "p", strongsId: "", lemma: "x", def: Self.plainText, lexiconKey: "user-x", lexiconName: "x")
        for entry in [try entry("H1980", in: "bdb"), plain, try entry(definitions: [["definition": Self.plainText]])] {
            let page = page(entry)
            LexiconDefinition.builtOnMain.withLock { $0 = [] }
            LexiconDefinition.longLines.withLock { $0 = (0, 0) }
            let held = DispatchSemaphore(value: 0)
            let widths = OSAllocatedUnfairLock(initialState: [CGFloat]())
            whenBuilt { width in
                widths.withLock { $0.append(width) }
                // Only the last: a few waiting at once would leave no thread for it.
                if width > 400 { _ = held.wait(timeout: .now() + 20) }
            }
            func long() -> UITextView? { texts(in: window).first { $0.textStorage.length > 10_000 } }
            let window = host(page)
            await until("the text is drawn") { long() != nil }
            let first = try XCTUnwrap(long())
            let size = first.bounds.size

            for width in [320.0, 600] {
                window.frame.size.width = width
                window.layoutIfNeeded()
                CATransaction.flush()
            }
            await until("the new width is asked for") { widths.withLock { $0.last } ?? 0 > 400 }
            window.layoutIfNeeded()
            CATransaction.flush()
            XCTAssertTrue(long() === first, "The finished text stays until the next is ready")
            XCTAssertEqual(first.bounds.size, size)
            XCTAssertEqual(first.superview?.bounds.height ?? 0, size.height, accuracy: 1)
            for _ in 0..<4 { held.signal() }

            await until("the text has the new width") { (long()?.bounds.width ?? 0) > 400 }
            let second = try XCTUnwrap(long())
            XCTAssertLessThan(second.bounds.height, size.height)
            let lines = LexiconDefinition.longLines.withLock { $0 }
            XCTAssertEqual(lines.main, 0)
            XCTAssertGreaterThan(lines.away, 300)
            XCTAssertEqual(LexiconDefinition.builtOnMain.withLock { $0.filter { $0 > LexiconDefinition.longLength } }, [])
            window.isHidden = true
        }
    }

    /// A long plain text's links are the text view's own, which VoiceOver
    /// reaches, and open what they name.
    @MainActor
    func testALongPlainTextsLinksOpen() async throws {
        let entry = LexiconEntry(id: "p", strongsId: "", lemma: "x", def: Self.plainText, lexiconKey: "user-x", lexiconName: "x")
        var opened: LexiconSheetState?
        let window = host(ScrollView {
            LexiconEntryView(entry: entry, sharedSheetState: Binding { opened } set: { opened = $0 },
                             sharedAllItems: entry.linkItems(baseOffset: 0))
        })
        await until("the text is drawn") { texts(in: window).contains { $0.textStorage.length > 10_000 } }
        let view = try XCTUnwrap(texts(in: window).first { $0.textStorage.length > 10_000 })
        let range = (view.text as NSString).range(of: "H700")
        let url = try XCTUnwrap(view.textStorage.attribute(.link, at: range.location, effectiveRange: nil) as? URL)
        _ = view.delegate?.textView?(view, shouldInteractWith: url, in: range, interaction: .invokeDefaultAction)
        XCTAssertEqual(opened?.currentItem.type, .strongs("H700"))
        XCTAssertEqual(opened?.allItems.count, 1800)

        // A Strong's number in the original languages' colour, as in a short
        // text, not the one a text view gives every link.
        for color in [UIColor.lampOriginalLanguageInText, .lampLink] {
            XCTAssertGreaterThan(pixels(of: color, in: window), 20, "\(color)")
        }
    }

    /// An article refreshed with the same words and another link opens the
    /// new one.
    @MainActor
    func testATextWhoseLinksAloneChangeIsDrawnAgain() async throws {
        let text = AnnotatedText(text: "a", footnoteRefs: [FootnoteRef(id: "1", offset: 1)])
        XCTAssertNotEqual(LexiconDefinition(text: text, fontSize: 16), LexiconDefinition(text: AnnotatedText(text: "a"), fontSize: 16))
        for words in ["A short text", Self.hebrew] {
            let window = host(ScrollView { LexiconEntryView(entry: try! entry(definitions: [["definition": annotated(words, strongs: "H1")]])) })
            func action() -> String {
                texts(in: window).first.map { view in
                    view.textStorage.attributes(at: 0, effectiveRange: nil).values.map { "\($0)" }.joined(separator: " ")
                } ?? ""
            }
            await until("the first link is drawn") { action().contains("\"H1\"") }
            let next = try entry(definitions: [["definition": annotated(words, strongs: "H2")]])
            (window.rootViewController as? UIHostingController<ScrollView<LexiconEntryView>>)?.rootView = ScrollView { LexiconEntryView(entry: next) }
            await until("the second link is drawn") { action().contains("\"H2\"") }
            window.isHidden = true
        }
    }

    /// Opens a page whose first text is laid out only once the page has come
    /// to the words below it, and gives where they are in the end.
    @MainActor
    private func settledPlace(
        of words: String, on page: LexiconPageView, beforeLayout: (UIScrollView) -> Void = { _ in }
    ) async throws -> (place: CGRect?, offset: CGFloat) {
        let held = DispatchSemaphore(value: 0)
        whenBuilt { _ in _ = held.wait(timeout: .now() + 20) }
        let window = host(page)
        await until("the page comes to the words") {
            place(of: words, in: window).map { (0...700).contains($0.midY) } ?? false
        }
        // Past the page's own waits, so it has done all it does by itself.
        for _ in 0..<40 { try await Task.sleep(for: .milliseconds(25)) }
        let scroll = try XCTUnwrap(all(UIScrollView.self, in: window).first { !($0 is UITextView) })
        beforeLayout(scroll)
        LexiconDefinition.longLines.withLock { $0 = (0, 0) }
        for _ in 0..<4 { held.signal() }
        await until("the long text is laid out") { LexiconDefinition.longLines.withLock { $0.away } > 100 }
        for _ in 0..<40 { try await Task.sleep(for: .milliseconds(25)) }
        defer { window.isHidden = true }
        return (place(of: words, in: window), scroll.contentOffset.y)
    }

    /// A word's sense, and a search's match, under a long text: in the next
    /// sense, and in the same one's derivation.
    @MainActor
    private func pagesOpeningUnderALongText() throws -> [(String, LexiconPageView)] {
        let fillers: [[String: Any]] = (0..<30).map { ["definition": annotated("filler \($0) of this entry")] }
        let words = annotated("yielding at last")
        return try [("thin", Self.thin), ("tall", Self.tall)].flatMap { name, text in
            let next = try entry(definitions: [["definition": annotated(text)], ["definition": words]] + fillers)
            let under = try entry(definitions: [["definition": annotated(text), "derivation": words]] + fillers)
            return [
                ("\(name), sense", page(next, target: .init(entryID: "x", outlineRow: 1))),
                ("\(name), match", page(next, searchTerms: ["yielding"])),
                ("\(name), match in the same sense", page(under, searchTerms: ["yielding"])),
            ]
        }
    }

    @MainActor
    func testAPageSettlesOnItsPlaceOnceTheTextAboveHasItsHeight() async throws {
        for (name, page) in try pagesOpeningUnderALongText() {
            let end = try await settledPlace(of: "yielding", on: page)
            XCTAssertTrue(end.place.map { (0...700).contains($0.midY) } ?? false, "\(name): \(end)")
        }
    }

    /// Dragged, however little, a page is left where it is. In this one the
    /// match moves far down as the text above it is drawn, and only the page
    /// would follow it.
    @MainActor
    func testAPageThePersonHasScrolledStaysWhereTheyPutIt() async throws {
        let (name, page) = try XCTUnwrap(pagesOpeningUnderALongText().last)
        XCTAssertEqual(name, "tall, match in the same sense")
        var offset: CGFloat = 0
        let end = try await settledPlace(of: "yielding", on: page) { scroll in
            scroll.delegate?.scrollViewWillBeginDragging?(scroll)
            scroll.delegate?.scrollViewDidEndDragging?(scroll, willDecelerate: false)
            offset = scroll.contentOffset.y
        }
        XCTAssertGreaterThan(offset, 1000)
        XCTAssertEqual(end.offset, offset, accuracy: 1)
    }

    /// With VoiceOver on, which may be reading any part of it, a page that
    /// has opened isn't moved again.
    @MainActor
    func testAnOpenedPageIsNotMovedWhileVoiceOverRuns() async throws {
        let running = LexiconPageHold.isVoiceOverRunning
        LexiconPageHold.isVoiceOverRunning = { true }
        defer { LexiconPageHold.isVoiceOverRunning = running }
        let (name, page) = try XCTUnwrap(pagesOpeningUnderALongText().last)
        XCTAssertEqual(name, "tall, match in the same sense")
        var offset: CGFloat = 0
        let end = try await settledPlace(of: "yielding", on: page) { offset = $0.contentOffset.y }
        XCTAssertGreaterThan(offset, 1000)
        XCTAssertEqual(end.offset, offset, accuracy: 1)

        // Both kinds of page settle by this count, and only until they open.
        let made = await LexiconLaidOutText.make(
            LexiconDefinition(text: AnnotatedText(text: Self.thin), fontSize: 16), width: 300, scale: 3
        )
        let text = try XCTUnwrap(made)
        let hold = LexiconPageHold()
        hold.keep(text, in: "field")
        XCTAssertEqual(hold.textsDrawn, 1)
        hold.isPlaced = true
        hold.keep(text, in: "field")
        XCTAssertEqual(hold.textsDrawn, 1)
        XCTAssertTrue(hold.isLetGo)
    }

    /// A row scrolled far off is built again when it comes back, and its
    /// text is not.
    @MainActor
    func testALongTextScrolledAwayAndBackIsNotLaidOutAgain() async throws {
        let built = OSAllocatedUnfairLock(initialState: 0)
        whenBuilt { _ in built.withLock { $0 += 1 } }
        let fillers: [[String: Any]] = (0..<60).map { ["definition": annotated("filler \($0) of this entry")] }
        let window = host(page(try entry(definitions: [["definition": annotated(Self.hebrew)]] + fillers)))
        func long() -> UITextView? { texts(in: window).first { $0.textStorage.length > 5_000 } }
        await until("the text is drawn") { long() != nil }
        let size = try XCTUnwrap(long()).bounds.size
        let scroll = try XCTUnwrap(all(UIScrollView.self, in: window).first { !($0 is UITextView) })
        await until("the last sense is reached") {
            scroll.contentOffset.y = min(scroll.contentOffset.y + 300, scroll.contentSize.height - scroll.bounds.height)
            return place(of: "filler 59", in: window) != nil
        }
        await until("the top is reached") {
            scroll.contentOffset.y = max(scroll.contentOffset.y - 300, 0)
            return scroll.contentOffset.y == 0
        }
        await until("the text is there again") { long() != nil }
        XCTAssertEqual(long()?.bounds.size, size)
        XCTAssertEqual(built.withLock { $0 }, 1)
    }

    /// Two entries with the same words, and no links to tell them apart, are
    /// each drawn.
    @MainActor
    func testTwoRowsWithTheSameLongTextAreBothDrawn() async throws {
        let words = Array(repeating: "the same words", count: 150).joined(separator: " ")
        XCTAssertTrue(LexiconDefinition.isLong(words))
        let entries = ["a", "b"].map { LexiconEntry(id: $0, strongsId: "", lemma: $0, def: words, lexiconKey: "user-x", lexiconName: "x") }
        let window = host(LexiconPageView(
            parsedEntries: entries.map { ParsedLexiconEntryData(entry: $0, senses: [], offset: 0) }, linkItems: [], morphology: nil
        ))
        func drawn() -> Int { texts(in: window).filter { $0.textStorage.string == words }.count }
        await until("the first is drawn") { drawn() > 0 }
        let scroll = try XCTUnwrap(all(UIScrollView.self, in: window).first { !($0 is UITextView) })
        await until("the page's end is reached") {
            scroll.contentOffset.y = min(scroll.contentOffset.y + 50, scroll.contentSize.height - scroll.bounds.height)
            return drawn() == 2
        }
    }

    /// A sense's meaning and its definition may be the same words, and are
    /// both there when their row is built again.
    @MainActor
    func testTwoFieldsOfARowWithTheSameLongTextAreBothDrawnAgain() async throws {
        let words = Array(repeating: "the same words", count: 150).joined(separator: " ")
        let fillers: [[String: Any]] = (0..<60).map { ["definition": annotated("filler \($0) of this entry")] }
        let window = host(page(try entry(definitions: [["gloss": words, "definition": words]] + fillers)))
        func drawn() -> Int { texts(in: window).filter { $0.textStorage.string == words }.count }
        await until("both are drawn") { drawn() == 2 }
        let scroll = try XCTUnwrap(all(UIScrollView.self, in: window).first { !($0 is UITextView) })
        await until("the row is gone") {
            scroll.contentOffset.y = min(scroll.contentOffset.y + 300, scroll.contentSize.height - scroll.bounds.height)
            return place(of: "filler 59", in: window) != nil && drawn() == 0
        }
        await until("the top is reached") {
            scroll.contentOffset.y = max(scroll.contentOffset.y - 300, 0)
            return scroll.contentOffset.y == 0
        }
        await until("both are there again") { drawn() == 2 }
    }

    /// A page drawn at one size after another keeps only the last.
    @MainActor
    func testAPageKeepsOnlyTheLatestLayoutOfAField() async throws {
        let hold = LexiconPageHold()
        weak var first: LexiconLaidOutText?
        for size in [16.0, 20] {
            let definition = LexiconDefinition(text: AnnotatedText(text: Self.thin), fontSize: size)
            let made = await LexiconLaidOutText.make(definition, width: 300, scale: 3)
            let text = try XCTUnwrap(made)
            if first == nil { first = text }
            hold.keep(text, in: "field")
            XCTAssertTrue(hold.text(of: definition, in: "field") === text)
            XCTAssertNil(hold.text(of: definition, in: "another"))
        }
        XCTAssertNil(first)
    }

    /// Words selected stay selected as the page takes another width, and the
    /// page stays where it is.
    @MainActor
    func testASelectionIsKeptAtAnotherWidth() async throws {
        let window = host(page(try entry("H1980", in: "bdb")))
        func long() -> UITextView? { texts(in: window).first { $0.textStorage.length > 30_000 } }
        await until("the text is drawn") { long() != nil }
        let first = try XCTUnwrap(long())
        let scroll = try XCTUnwrap(all(UIScrollView.self, in: window).first { !($0 is UITextView) })
        let selected = NSRange(location: 40, length: 200)
        first.becomeFirstResponder()
        first.selectedRange = selected
        for _ in 0..<20 { try await Task.sleep(for: .milliseconds(25)) }
        for (width, offset) in [(320.0, 3000.0), (600, 6000)] {
            let last = try XCTUnwrap(long())
            await until("the page is scrolled") {
                scroll.contentOffset.y = min(scroll.contentOffset.y + 300, offset)
                return scroll.contentOffset.y == offset
            }
            LexiconDefinition.longLines.withLock { $0 = (0, 0) }
            window.frame.size.width = width
            await until("the text has the new width") { long().map { $0 !== last } ?? false }
            for _ in 0..<20 { try await Task.sleep(for: .milliseconds(25)) }
            let next = try XCTUnwrap(long())
            XCTAssertEqual(next.selectedRange, selected)
            XCTAssertTrue(next.isFirstResponder)
            // But for the window's own insets, which change with its width.
            XCTAssertEqual(scroll.contentOffset.y, offset, accuracy: 70)
            XCTAssertEqual(LexiconDefinition.longLines.withLock { $0.main }, 0)
        }
    }

    /// The blank a long text leaves until it is drawn is about its height,
    /// pointed Hebrew's too, which has far fewer letters than bytes.
    @MainActor
    func testALongTextsPlaceIsAboutItsHeightBeforeItIsDrawn() async throws {
        let held = DispatchSemaphore(value: 0)
        whenBuilt { _ in _ = held.wait(timeout: .now() + 20) }
        let window = host(page(try entry(definitions: [["definition": annotated(Self.hebrew)]])))
        var scroll: UIScrollView? { all(UIScrollView.self, in: window).first { !($0 is UITextView) } }
        await until("its place is kept") { (scroll?.contentSize.height ?? 0) > 1000 }
        let guess = try XCTUnwrap(scroll).contentSize.height
        for _ in 0..<4 { held.signal() }
        await until("the text is drawn") { texts(in: window).contains { $0.textStorage.length > 5_000 } }
        window.layoutIfNeeded()
        let height = try XCTUnwrap(scroll).contentSize.height
        XCTAssertTrue((0.5...2).contains(guess / height), "\(guess) for \(height)")
    }

    // MARK: Drawn in a window

    @MainActor
    private func host(_ view: some View) -> UIWindow {
        let window = UIWindow(frame: CGRect(x: 0, y: 0, width: 390, height: 700))
        window.windowScene = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first
        window.rootViewController = UIHostingController(rootView: view)
        window.makeKeyAndVisible()
        addTeardownBlock { @MainActor in window.isHidden = true }
        return window
    }

    @MainActor
    private func page(
        _ entry: LexiconEntry, target: LexiconSubMeaningPick.Target? = nil, searchTerms: [String] = []
    ) -> LexiconPageView {
        LexiconPageView(
            parsedEntries: [ParsedLexiconEntryData(entry: entry, senses: entry.parsedSenses, offset: 0)],
            linkItems: entry.linkItems(baseOffset: 0), morphology: nil, subMeaningTarget: target, searchTerms: searchTerms
        )
    }

    @MainActor
    private func all<T: UIView>(_ type: T.Type, in view: UIView) -> [T] {
        ((view as? T).map { [$0] } ?? []) + view.subviews.flatMap { all(type, in: $0) }
    }

    /// How many of the window's pixels are drawn in just this colour.
    @MainActor
    private func pixels(of color: UIColor, in window: UIWindow) -> Int {
        let width = Int(window.bounds.width), height = Int(window.bounds.height)
        func bytes(_ image: (CGContext) -> Void) -> [UInt8] {
            var bytes = [UInt8](repeating: 0, count: width * height * 4)
            bytes.withUnsafeMutableBytes { buffer in
                image(CGContext(data: buffer.baseAddress, width: width, height: height, bitsPerComponent: 8, bytesPerRow: width * 4,
                                space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!)
            }
            return bytes
        }
        let wanted = Array(bytes { context in
            context.setFillColor(color.resolvedColor(with: window.traitCollection).cgColor)
            context.fill(window.bounds)
        }.prefix(3))
        let drawn = UIGraphicsImageRenderer(bounds: window.bounds).image { _ in
            window.drawHierarchy(in: window.bounds, afterScreenUpdates: true)
        }
        let all = bytes { context in
            context.interpolationQuality = .none
            drawn.cgImage.map { context.draw($0, in: window.bounds) }
        }
        return stride(from: 0, to: all.count, by: 4).count { at in
            (0..<3).allSatisfy { abs(Int(wanted[$0]) - Int(all[at + $0])) <= 6 }
        }
    }

    /// The texts on the page, built so far.
    @MainActor
    private func texts(in window: UIWindow) -> [UITextView] {
        all(UITextView.self, in: window).filter { $0.textStorage.length > 0 && $0.bounds.height > 1 }
    }

    /// Where the words are on the screen, once they are drawn.
    @MainActor
    private func place(of words: String, in window: UIWindow) -> CGRect? {
        for view in texts(in: window) {
            let range = (view.textStorage.string as NSString).range(of: words)
            guard range.location != NSNotFound, let start = view.position(from: view.beginningOfDocument, offset: range.location),
                  let end = view.position(from: start, offset: 1), let text = view.textRange(from: start, to: end) else { continue }
            return view.convert(view.firstRect(for: text), to: window)
        }
        return nil
    }

    @MainActor
    func testALongEntryBuildsOnlyTheSensesNearTheScreen() async throws {
        let entry = try entry("H6213", in: "bdb")
        XCTAssertGreaterThan(entry.outline.rows.count, 40)
        // The lexicon page, and an entry as the sheets over it host one.
        for (name, view) in [
            ("page", AnyView(page(entry))),
            ("entry", AnyView(ScrollView { LexiconEntryView(entry: entry).padding(.horizontal, 20) })),
        ] {
            let window = host(view)
            await until("the \(name) is drawn") { texts(in: window).count > 1 }
            window.layoutIfNeeded()
            XCTAssertLessThan(texts(in: window).count, entry.outline.rows.count / 2, name)

            // The rest are built as they are scrolled to.
            let last = try XCTUnwrap(entry.parsedSenses.last?.definitionText).prefix(12)
            let scroll = try XCTUnwrap(all(UIScrollView.self, in: window).first { !($0 is UITextView) })
            await until("the \(name)'s last sense is reached") {
                scroll.contentOffset.y = min(scroll.contentOffset.y + 300, scroll.contentSize.height - scroll.bounds.height)
                return place(of: String(last), in: window) != nil
            }
        }
    }

    @MainActor
    func testALongTextIsBuiltAndLaidOutAwayFromTheMainThread() async throws {
        let entry = try entry("H1980", in: "bdb")
        let definition = try XCTUnwrap(entry.parsedSenses.first?.definition?.asAnnotatedText)
        XCTAssertGreaterThan(definition.text.utf8.count, 40_000)
        LexiconDefinition.builtOnMain.withLock { $0 = [] }
        LexiconDefinition.longLines.withLock { $0 = (0, 0) }
        let window = host(page(entry))
        await until("the text is drawn") { texts(in: window).contains { $0.textStorage.length > 30_000 } }
        XCTAssertEqual(LexiconDefinition.builtOnMain.withLock { $0.filter { $0 > LexiconDefinition.longLength } }, [])

        // As high as an ordinary text view makes it.
        let view = try XCTUnwrap(texts(in: window).first { $0.textStorage.length > 30_000 })
        await until("the text has its size") { view.bounds.width > 300 }
        let plain = UITextView(usingTextLayoutManager: false)
        plain.isScrollEnabled = false
        plain.textContainerInset = .zero
        plain.textContainer.lineFragmentPadding = 0
        plain.attributedText = view.attributedText
        let fitting = plain.sizeThatFits(CGSize(width: view.bounds.width, height: .greatestFiniteMagnitude))
        XCTAssertEqual(view.bounds.height, fitting.height, accuracy: 0.01)
        // Nor is it laid out again as the view takes it, is placed, asked
        // for its size and scrolled.
        let scroll = try XCTUnwrap(all(UIScrollView.self, in: window).first { !($0 is UITextView) })
        scroll.contentOffset.y = scroll.contentSize.height / 2
        window.layoutIfNeeded()
        CATransaction.flush()
        let lines = LexiconDefinition.longLines.withLock { $0 }
        XCTAssertGreaterThan(lines.away, 500)
        XCTAssertEqual(lines.main, 0)
        XCTAssertTrue(view.isSelectable)
        XCTAssertFalse(view.isEditable)
    }

    @MainActor
    func testAPageOpensAtASenseNotYetBuilt() async throws {
        let entry = try entry("H6213", in: "bdb")
        let index = 30
        let words = try XCTUnwrap(entry.parsedSenses[index].definitionText).prefix(14)
        let window = host(page(entry, target: .init(entryID: entry.id, outlineRow: index)))
        await until("the page opens at the sense") {
            place(of: String(words), in: window).map { (0...160).contains($0.minY) } ?? false
        }
    }

    /// The long text above the place is drawn only after the page has opened
    /// there, and its height is a guess until then.
    @MainActor
    func testAPageOpensAtAnEntryBelowALongText() async throws {
        let long = try entry("H1980", in: "bdb"), entry = try entry("H6213", in: "bdb")
        let index = 30
        let words = try XCTUnwrap(entry.parsedSenses[index].definitionText).prefix(14)
        let window = host(LexiconPageView(
            parsedEntries: [long, entry].map { ParsedLexiconEntryData(entry: $0, senses: $0.parsedSenses, offset: 0) },
            linkItems: [], morphology: nil, subMeaningTarget: .init(entryID: entry.id, outlineRow: index)
        ))
        await until("the page opens at the sense") {
            place(of: String(words), in: window).map { (0...160).contains($0.minY) } ?? false
        }
        // However long the text above took, the place is where it was.
        for _ in 0..<40 { try await Task.sleep(for: .milliseconds(25)) }
        let place = try XCTUnwrap(place(of: String(words), in: window))
        XCTAssertTrue((0...160).contains(place.minY), "\(place)")
    }

    /// A match in a sense not yet built, and one deep in a single long text.
    @MainActor
    func testASearchsMatchFarDownAnEntryIsBroughtOnScreen() async throws {
        for (key, row) in [("H6213", 25), ("H1980", 0)] {
            let entry = try entry(key, in: "bdb")
            // The first word met past the row, or past half of the one text,
            // that nothing above it matches.
            let texts = entry.parsedSenses.map { [$0.gloss, $0.definitionText].compactMap(\.self).joined(separator: " ") }
            let below = row > 0 ? texts[row...].joined(separator: " ") : String(texts[0].suffix(texts[0].count / 2))
            let above = row > 0 ? texts[..<row].joined(separator: " ") : String(texts[0].prefix(texts[0].count / 2))
            let word = try XCTUnwrap(below.split(separator: " ").map(String.init).first { word in
                word.count > 5 && word.allSatisfy { $0.isASCII && $0.isLetter } && !LexiconSearchMarks.matches([word], above)
            }, key)
            let window = host(page(entry, searchTerms: [word]))
            await until("“\(word)” in \(key) is on screen") {
                place(of: word, in: window).map { (0...700).contains($0.midY) } ?? false
            }
            window.isHidden = true
        }
    }
}

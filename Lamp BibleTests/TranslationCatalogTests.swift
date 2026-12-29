import CryptoKit
import Foundation
import GRDB
import LampCore
import LampModuleKit
import os
import SQLite3
import XCTest
@testable import Lamp_Bible

extension UserModulesFixture {
    static func addTranslation(_ id: String, in db: Database, heading: Bool = true) throws {
        try db.execute(sql: """
            INSERT INTO translations(id, name, abbreviation, language) VALUES (:id, 'Test', 'T', 'en');
            INSERT INTO translation_books(id, translation_id, book_number, book_id, name, testament, chapter_count)
            VALUES (:id || ':1', :id, 1, 'Gen', 'Genesis', 'OT', 1);
            INSERT INTO translation_verses(translation_id, ref, book, chapter, verse, text)
            VALUES (:id, 1001001, 1, 1, 1, 'Beginning');
            """, arguments: ["id": id])
        if heading {
            try db.execute(sql: """
                INSERT INTO translation_headings(translation_id, book, chapter, before_verse, text)
                VALUES (?, 1, 1, 1, 'Opening')
                """, arguments: [id])
        }
    }

    /// A bundle of just these translations, each with one verse.
    static func bundle(_ ids: [String], in test: XCTestCase) throws -> BundledModuleDatabase {
        let store = try empty(in: test)
        try store.write { db in
            for id in ids { try addTranslation(id, in: db) }
        }
        return BundledModuleDatabase(database: try DatabaseQueue(path: store.fileURL.path))
    }

    static func sharedTranslation(_ id: String, from store: ModuleDatabase, headings: Bool = true) throws -> URL {
        let url = store.documentsURL.appendingPathComponent("\(id).sqlite")
        let queue = try DatabaseQueue(path: url.path)
        try queue.writeWithoutTransaction { db in
            try db.execute(sql: "ATTACH DATABASE ? AS phone", arguments: [store.fileURL.path])
            var tables = ["translations", "translation_books", "translation_verses"]
            if headings { tables.append("translation_headings") }
            for table in tables {
                let owner = table == "translations" ? "id" : "translation_id"
                try db.execute(sql: "CREATE TABLE main.\(table) AS SELECT * FROM phone.\(table) WHERE \(owner) = ?",
                               arguments: [id])
            }
        }
        try queue.close()
        return url
    }
}

final class TranslationCatalogTests: XCTestCase {
    private func scratch() throws -> URL {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        addTeardownBlock { try FileManager.default.removeItem(at: folder) }
        return folder
    }

    /// The fixture lands the very same compilation with copyCompiled.
    private func hebrew() async throws -> (phone: PhoneLibrary, store: ModuleDatabase, database: URL) {
        let folder = try scratch()
        let archive = folder.appendingPathComponent("HEB1.lamp")
        let store = try UserModulesFixture.make(in: self) { result in
            if result.moduleID == "HEB1" {
                try FileManager.default.copyItem(at: result.outputURL, to: archive)
            }
        }
        let phone = store.phone
        _ = try await phone.conversionLibrary.install(from: archive)
        return (phone, store, try XCTUnwrap(phone.library.installedDatabaseURL(moduleID: "HEB1")))
    }

    func testConversionChecksEachCountThroughCompactViews() async throws {
        let (phone, store, url) = try await hebrew()
        try store.write { try UserModulesFixture.addTranslation("Café", in: $0, heading: false) }
        try await install("Café", name: "Coffee", in: phone)
        try await phone.load()
        try checkSiblingCounts(store)
        func verify() throws {
            try ConversionInventory.checkCounts(in: store, phone: phone, kind: .translation, id: "HEB1")
        }
        for table in ["translation_books", "translation_verses", "translation_headings"] {
            try verify()
            try store.write { db in
                try db.execute(sql: "CREATE TEMP TABLE saved AS SELECT * FROM \(table); DELETE FROM \(table)")
            }
            XCTAssertThrowsError(try verify(), table) { error in
                guard case LibraryConversion.Failure.counts = error else { return XCTFail("\(error)") }
            }
            try store.write { db in
                try db.execute(sql: "INSERT INTO \(table) SELECT * FROM saved; DROP TABLE saved")
            }
        }
        try verify()
        // The compact child views get their ID from the listing, so their
        // counts alone cannot detect a different ID in the actual header.
        let writer = try DatabaseQueue(path: url.path)
        try await writer.write { try $0.execute(sql: "UPDATE translation_meta SET id = 'other'") }
        try writer.close()
        XCTAssertThrowsError(try verify()) { error in
            guard case LibraryConversion.Failure.counts = error else { return XCTFail("\(error)") }
        }
    }

    func testConversionCountsInSharedFileWithoutHeadings() async throws {
        let store = try UserModulesFixture.settled(in: self)
        try store.write { try UserModulesFixture.addTranslation("Café", in: $0, heading: false) }
        for id in ["HEB1", "Café"] {
            let shared = try UserModulesFixture.sharedTranslation(id, from: store, headings: false)
            _ = try await store.phone.library.installReporting(compiledDatabaseAt: shared)
        }
        try await store.phone.load()
        func verify() throws {
            try ConversionInventory.checkCounts(in: store, phone: store.phone, kind: .translation, id: "HEB1")
        }
        XCTAssertThrowsError(try verify()) { error in
            guard case LibraryConversion.Failure.counts = error else { return XCTFail("\(error)") }
        }
        try store.write { try $0.execute(sql: "DELETE FROM translation_headings") }
        try checkSiblingCounts(store)
    }

    private func checkSiblingCounts(_ store: ModuleDatabase) throws {
        func verify() throws {
            for id in ["HEB1", "Café"] {
                try ConversionInventory.checkCounts(in: store, phone: store.phone, kind: .translation, id: id)
            }
        }
        try verify()
        try store.write { db in
            try UserModulesFixture.addTranslation("heb1", in: db)
            try UserModulesFixture.addTranslation("Cafe\u{301}", in: db)
        }
        try verify()
    }

    func testSharedTranslationRejectsExtraRowsInEachTable() async throws {
        let store = try UserModulesFixture.settled(in: self)
        let shared = try UserModulesFixture.sharedTranslation("HEB1", from: store)
        _ = try await store.phone.library.installReporting(compiledDatabaseAt: shared)
        try await store.phone.load()
        func verify() throws {
            try ConversionInventory.checkCounts(in: store, phone: store.phone, kind: .translation, id: "HEB1")
        }
        try verify()
        // A legacy file has no module_format. Refresh its listed identity
        // after each edit without asking the installer to accept foreign rows.
        let files = try store.phone.installedModules()
        let url = try XCTUnwrap(store.phone.library.installedDatabaseURL(moduleID: "HEB1"))
        let writer = try DatabaseQueue(path: url.path)
        for table in ["translations", "translation_books", "translation_verses", "translation_headings"] {
            let owner = table == "translations" ? "id" : "translation_id"
            try await writer.write { db in
                try db.execute(sql: "INSERT INTO \(table) (\(owner)) VALUES ('heb1')")
            }
            try await store.phone.load { files }
            XCTAssertThrowsError(try verify(), table) { error in
                guard case LibraryConversion.Failure.counts = error else { return XCTFail("\(error)") }
            }
            try await writer.write { try $0.execute(sql: "DELETE FROM \(table) WHERE \(owner) = 'heb1'") }
            try await store.phone.load { files }
            try verify()
        }
        try writer.close()
    }

    func testReadOnlyViewsLeaveInstalledFileAlone() async throws {
        let (phone, _, url) = try await hebrew()
        let identity = try LampFileIdentity(regularFileAt: url)
        let digest = try SHA256.hash(data: Data(contentsOf: url))
        try await phone.load()
        #if DEBUG
        XCTAssertTrue(phone.cachedModuleIDs.isEmpty)
        #endif
        try phone.read(moduleID: "HEB1", kind: .translation) { db in
            XCTAssertEqual(sqlite3_db_readonly(db.sqliteConnection, "main"), 1)
            XCTAssertEqual(try Int.fetchOne(db, sql: "PRAGMA temp_store"), 2)
            XCTAssertEqual(try Int.fetchOne(db, sql: "SELECT COUNT(*) FROM translation_verses"),
                           try Int.fetchOne(db, sql: "SELECT COUNT(*) FROM main.verses"))
            XCTAssertEqual(try Int.fetchOne(db, sql: "SELECT COUNT(*) FROM sqlite_master WHERE type='view'"), 0)
            XCTAssertEqual(try String.fetchAll(db, sql: "SELECT name FROM sqlite_temp_master WHERE type='view' ORDER BY name"),
                           ["translation_books", "translation_headings", "translation_verses", "translations"])
            let verse = try XCTUnwrap(TranslationVerse.fetchOne(db, sql: "SELECT * FROM translation_verses"))
            XCTAssertNotNil(verse.crossReferencesJson)
            XCTAssertNotNil(verse.footnoteRefsJson)
            XCTAssertEqual(try TranslationHeading.fetchOne(db, sql: "SELECT * FROM translation_headings")?.rawKind, "division")
            XCTAssertEqual(try Int.fetchOne(db, sql: "SELECT count(*) FROM translation_verses WHERE translation_id='other'"), 0)
        }
        XCTAssertEqual(try LampFileIdentity(regularFileAt: url), identity)
        XCTAssertEqual(try SHA256.hash(data: Data(contentsOf: url)), digest)
        for suffix in ["-journal", "-wal", "-shm"] {
            XCTAssertFalse(FileManager.default.fileExists(atPath: url.path + suffix))
        }
    }

    /// The same SQL can be a reasonable scan on HEB1's single verse.
    /// Use the English numbering's actual distribution of chapters instead.
    private func compileBible(in folder: URL) throws -> ModuleCompilationResult {
        let counts = LampVersification.standard(.english).verseCounts
        var books: [[String: Any]] = []
        for number in 1...66 {
            let lengths = try XCTUnwrap(counts[number])
            var chapters: [[String: Any]] = []
            for (chapter, length) in lengths.sorted(by: { $0.key < $1.key }) where chapter > 0 && length > 0 {
                let verses: [[String: Any]] = (1...length).map { ["v": $0, "content": "A short verse."] }
                chapters.append(["chapter": chapter, "verses": verses,
                                 "headings": [["beforeVerse": 1, "level": 1, "text": "Opening"]]])
            }
            books.append(["number": number, "id": "B\(number)", "name": LampBibleReferenceFormatter.bookName(number),
                          "testament": number < 40 ? "OT" : "NT", "chapters": chapters])
        }
        let meta = ["schemaVersion": "1.0", "type": "translation", "id": "TEST", "name": "Test Bible",
                    "abbreviation": "TEST", "language": "en"]
        let result = try LampModuleCompiler().compile(
            data: JSONSerialization.data(withJSONObject: ["meta": meta, "books": books] as [String: Any]),
            sourceFilename: "TEST.json", destinationURL: folder.appendingPathComponent("TEST.lamp")
        )
        XCTAssertEqual(result.tableCounts["books"], 66)
        XCTAssertTrue((30_000...32_000).contains(result.tableCounts["verses"] ?? 0))
        return result
    }

    private enum Shape: CaseIterable {
        case module, modules, allModules, language, book, books, searchNames, search
        case verse, several, exists, chapter, numbers, verseCount, chapterCount, last, headings, range, stats
        case strongsBooksCount, strongsBooksResults, strongsRefs, indexRows
        case strongsCount, strongsResults, titles, total, coverage, indexBooks, fingerprint, refs

        static let tierA: Set<Shape> = [
            .verse, .several, .exists, .chapter, .numbers, .verseCount, .chapterCount, .last, .headings, .range,
            .stats, .strongsBooksCount, .strongsBooksResults, .strongsRefs, .indexRows, .book, .search
        ]
        static let tierB: Set<Shape> = [
            .strongsCount, .strongsResults, .titles, .total, .coverage, .indexBooks, .fingerprint, .refs,
            .module, .modules, .allModules, .language, .books, .searchNames
        ]

        // Capture the actual request, including GRDB's quoting and
        // predicates. Explain it with the same bindings as the exercise.
        func statement(in db: Database) throws -> (String, StatementArguments) {
            var selects: [String] = []
            db.trace { event in
                if case .statement(let statement) = event, statement.sql.hasPrefix("SELECT") {
                    selects.append(statement.sql)
                }
            }
            defer { db.trace(nil) }
            let id = "TEST", key = "H1254", ref = 1_001_001, end = 1_002_003
            var arguments: StatementArguments = [id]
            var matching = "translation_verses"
            switch self {
            case .module:
                _ = try TranslationRows.getTranslation(db, id: id)
                matching = "translations"
            case .modules:
                _ = try TranslationRows.getAllTranslations(db, bundledOnly: false)
                arguments = [0]
                matching = "translations"
            case .allModules:
                _ = try TranslationRows.getAllTranslations(db)
                arguments = []
                matching = "translations"
            case .language:
                _ = try TranslationRows.getTranslationsByLanguage(db, language: "en")
                arguments = ["en"]
                matching = "translations"
            case .book:
                _ = try TranslationRows.getTranslationBook(db, translationId: id, bookNumber: 1)
                arguments += [1]
                matching = "translation_books"
            case .books:
                _ = try TranslationRows.getTranslationBooks(db, translationId: id)
                matching = "translation_books"
            case .searchNames, .search:
                _ = try TranslationVerseSearch.results(in: db, query: LampSearchQuery("short"),
                                                        translationIds: [id], bookRange: 1...2, limit: 5)
                if self == .searchNames {
                    matching = "FROM translations"
                    arguments = []
                } else {
                    matching = "bm25(verses_fts)"
                    arguments = [id, "short", 1, 2, 5]
                }
            case .verse:
                _ = try TranslationRows.getVerse(db, translationId: id, ref: ref)
                arguments += [ref]
            case .several:
                _ = try TranslationRows.getVerses(db, translationIds: [id, "B"], ref: ref)
                arguments += ["B", ref]
            case .exists:
                _ = try TranslationRows.verseExists(db, translationId: id, ref: ref)
                arguments += [ref]
            case .chapter:
                _ = try TranslationRows.getChapter(db, translationId: id, book: 1, chapter: 1)
                arguments += [1, 1]
            case .numbers:
                _ = try TranslationRows.getVerseNumbers(db, translationId: id, book: 1, chapter: 1)
                arguments += [1, 1]
            case .verseCount:
                _ = try TranslationRows.getVerseCount(db, translationId: id, book: 1, chapter: 1)
                arguments += [1, 1]
            case .chapterCount:
                _ = try TranslationRows.getChapterCount(db, translationId: id, book: 1)
                arguments += [1]
            case .last:
                _ = try TranslationRows.getLastVerseRef(db, translationId: id, book: 1, chapter: 1)
                arguments += [1, 1]
            case .headings:
                _ = try TranslationRows.getHeadingsForChapter(db, translationId: id, book: 1, chapter: 1)
                matching = "translation_headings"
                arguments += [1, 1]
            case .range:
                _ = try TranslationRows.getVerseRange(db, translationId: id, startRef: ref, endRef: end)
                arguments += [ref, end]
            case .indexRows:
                _ = try StrongsIndex.rows(in: db, translationId: id, book: 1)
                arguments += [1]
            case .titles: _ = try TranslationRows.titleVerses(db, translationId: id)
            case .total: _ = try TranslationRows.getTotalVerseCount(db, translationId: id)
            case .coverage: _ = try TranslationRows.coverage(db, id: id)
            case .indexBooks: _ = try StrongsIndex.books(in: db, translationId: id)
            case .refs: _ = try TranslationRows.refs(db, id: id)
            case .stats:
                _ = try VerseRangeStats.fetch(db, translationId: id, startRef: ref, endRef: end)
                arguments += [ref, end]
            case .fingerprint:
                _ = try LampStrongsIndex.fingerprint(table: "translation_verses", translationID: id, in: db)
            case .strongsCount, .strongsBooksCount, .strongsResults, .strongsBooksResults:
                let range = self == .strongsCount || self == .strongsResults ? nil : 1...2
                if self == .strongsCount || self == .strongsBooksCount {
                    _ = try StrongsVerseQuery.count(in: db, translationId: id, key: key, bookRange: range)
                } else {
                    _ = try StrongsVerseQuery.verses(in: db, translationId: id, key: key, bookRange: range, limit: 50)
                }
                arguments += StatementArguments(LampStrongsSearch.sqlPrefilter(for: key, column: "annotations_json").arguments)
                if let range { arguments += [range.lowerBound, range.upperBound] }
            case .strongsRefs:
                _ = try StrongsVerseQuery.verses(in: db, translationId: id, key: key, refs: [ref, ref + 1])
                arguments += [ref, ref + 1]
            }
            let sql = try XCTUnwrap(selects.first { $0.contains(matching) }, "\(self) \(selects)")
            if self == .chapter || self == .headings {
                let column = self == .chapter ? "verse" : "before_verse"
                XCTAssertTrue(sql.contains("ORDER BY \"\(column)\", \"id\""), sql)
            }
            return (sql, arguments)
        }
    }

    func testQueryPlansThroughViews() throws {
        XCTAssertEqual(Shape.tierA.union(Shape.tierB), Set(Shape.allCases))
        XCTAssertTrue(Shape.tierA.isDisjoint(with: Shape.tierB))
        let folder = try scratch()
        let result = try compileBible(in: folder)
        let url = folder.appendingPathComponent("TEST.sqlite")
        try LampZlib.decompress(fileAt: result.outputURL, to: url)
        try checkPlans(url, variant: "compiler")
        try LampModuleCompiler().finishDatabase(at: url)
        try checkPlans(url, variant: "finished")
        let copy = folder.appendingPathComponent("no-stats.sqlite")
        try FileManager.default.copyItem(at: url, to: copy)
        let writer = try DatabaseQueue(path: copy.path)
        try writer.write { db in
            for table in ["sqlite_stat1", "sqlite_stat4"] where try db.tableExists(table) {
                try db.execute(sql: "DELETE FROM \(table)")
            }
        }
        try writer.close()
        try checkPlans(copy, variant: "no statistics")
    }

    private func checkPlans(_ url: URL, variant: String) throws {
        var configuration = Configuration()
        configuration.readonly = true
        let queue = try DatabaseQueue(path: url.path, configuration: configuration)
        try queue.inDatabase { db in
            try TranslationViews.install(in: db, moduleID: "TEST")
            for shape in Shape.allCases {
                let (sql, arguments) = try shape.statement(in: db)
                let plan = try Row.fetchAll(db, sql: "EXPLAIN QUERY PLAN " + sql, arguments: arguments).map { $0["detail"] as String }
                let context = "\(variant) \(shape) \(plan)"
                let scans = plan.filter { $0.hasPrefix("SCAN ") && !$0.hasPrefix("SCAN main.translation_meta") }
                if Shape.tierA.contains(shape) {
                    // FTS drives the join. The virtual table and its window
                    // subqueries may scan, but each verse must be a keyed lookup.
                    if shape == .search {
                        XCTAssertTrue(plan.contains { $0.hasPrefix("SEARCH v USING INTEGER PRIMARY KEY") }, context)
                        XCTAssertFalse(scans.contains { $0 == "SCAN v" || $0.hasPrefix("SCAN v ") }, context)
                        continue
                    }
                    let table = shape == .book ? "main.books" : (shape == .headings ? "main.headings" : "main.verses")
                    XCTAssertTrue(plan.contains { $0.hasPrefix("SEARCH \(table) ") }, context)
                    XCTAssertEqual(scans, [], context)
                } else {
                    let table = shape == .books ? "main.books" : "main.verses"
                    XCTAssertTrue(scans.allSatisfy { $0.hasPrefix("SCAN " + table) }, context)
                    if shape == .strongsResults {
                        XCTAssertFalse(plan.contains { $0.contains("USE TEMP B-TREE FOR ORDER BY") }, context)
                    }
                }
            }
        }
        try queue.close()
    }

    func testCoreReadersStillUseCompiledTables() async throws {
        let (phone, _, _) = try await hebrew()
        try phone.read(moduleID: "HEB1", kind: .translation) { db in
            var ranked = false
            db.trace { event in
                if case .statement(let statement) = event, statement.sql.contains("bm25(verses_fts)") {
                    ranked = true
                }
            }
            defer { db.trace(nil) }
            let hits = try LampModuleSearch.verses(in: db, translations: nil, query: LampSearchQuery("ברא"), limit: 5)
            XCTAssertTrue(ranked)
            XCTAssertEqual(hits.map(\.reference), [1_001_001])
            XCTAssertEqual(hits.first?.translationID, "HEB1")
            XCTAssertEqual(hits.first?.bookName, "בראשית")
            let books = try Row.fetchAll(db, sql: "SELECT id, chapter_count FROM main.books")
            let counts = Dictionary(uniqueKeysWithValues: books.map { ($0["id"] as Int, $0["chapter_count"] as Int) })
            XCTAssertEqual(try LampTranslationCoverage.chapterCounts(in: db, translationID: "HEB1"), counts)
            XCTAssertEqual(try LampStrongsIndex.fingerprint(table: "translation_verses", translationID: "HEB1", in: db),
                           try LampStrongsIndex.fingerprint(table: "verses", translationID: nil, in: db))
        }
    }

    private func compact(_ db: Database, id: String) throws {
        try db.execute(sql: """
            CREATE TABLE translation_meta AS SELECT ? AS id, 'Test' AS name, 'T' AS abbreviation, NULL AS description,
                'en' AS language, NULL AS language_name, 'ltr' AS text_direction, NULL AS translation_philosophy,
                NULL AS year, NULL AS publisher, NULL AS copyright, NULL AS copyright_year, NULL AS license,
                '{"annotations":[{"part":"forms","source":"Test"}]}' AS source_texts_json, NULL AS features_json,
                'standard' AS versification;
            CREATE TABLE verses(id INTEGER PRIMARY KEY, ref, book, chapter, verse, text,
                annotations_json, footnotes_json, paragraph, poetry_json);
            INSERT INTO verses VALUES (1, 1003001, 1, 3, 1, 'One', NULL, NULL, 0, NULL),
                                      (2, 1001000, 1, 1, 0, 'Title', NULL, NULL, 0, NULL);
            """, arguments: [id])
    }

    func testLiteralPreservesBytesAndQuotesAndRefusesNUL() throws {
        for id in ["Cafe\u{301}", "O'Brien"] {
            try DatabaseQueue().inDatabase { db in
                try compact(db, id: id)
                try TranslationViews.install(in: db, moduleID: id)
                XCTAssertEqual(try Data.fetchOne(db, sql: "SELECT CAST(translation_id AS BLOB) FROM translation_verses"),
                               Data(id.utf8))
                XCTAssertEqual(try Int.fetchOne(db, sql: "SELECT COUNT(*) FROM translation_verses WHERE translation_id=?",
                                                arguments: [id]), 2)
                XCTAssertEqual(try Int.fetchOne(db, sql: "SELECT COUNT(*) FROM translation_verses WHERE translation_id='Café'"), 0)
            }
        }
        try DatabaseQueue().inDatabase { db in
            try compact(db, id: "bad")
            XCTAssertThrowsError(try TranslationViews.install(in: db, moduleID: "bad\0id"))
            XCTAssertEqual(try Int.fetchOne(db, sql: "SELECT COUNT(*) FROM sqlite_temp_master"), 0)
        }
    }

    func testSharedAndOlderCompactLayouts() async throws {
        let (_, store, _) = try await hebrew()
        try store.writeWithoutTransaction { db in
            try db.execute(sql: "UPDATE translations SET is_bundled=1, file_path='other' WHERE id='HEB1'")
            try TranslationViews.install(in: db, moduleID: "HEB1")
            XCTAssertEqual(try Int.fetchOne(db, sql: "SELECT COUNT(*) FROM sqlite_temp_master WHERE type='view'"), 0)
            let summary = try TranslationSummary.read(in: db, moduleID: "HEB1")
            XCTAssertEqual(summary.refs, [1_001_001])
            XCTAssertEqual(summary.books.first?.id, "HEB1:1")
            XCTAssertFalse(summary.module.isBundled)
            XCTAssertEqual(summary.module.filePath, "HEB1.lamp")
            XCTAssertNil(summary.module.fileHash)
            XCTAssertNil(summary.module.lastSynced)
            XCTAssertNil(summary.module.createdAt)
            XCTAssertNil(summary.module.updatedAt)
        }
        try DatabaseQueue().inDatabase { db in
            try compact(db, id: "T")
            try TranslationViews.install(in: db, moduleID: "T")
            let summary = try TranslationSummary.read(in: db, moduleID: "T")
            XCTAssertEqual(summary.refs, [1_001_000, 1_003_001])
            XCTAssertTrue(summary.books.isEmpty)
            XCTAssertTrue(summary.bookNames.isEmpty)
            XCTAssertEqual(summary.chapterCounts, [1: 3])
            XCTAssertEqual(summary.tagSources, [LampTranslationSource(part: .forms, source: "Test")])
            XCTAssertEqual(try Int.fetchOne(db, sql: "SELECT COUNT(*) FROM translation_headings WHERE kind IS NULL"), 0)
            XCTAssertEqual(try Int.fetchOne(db, sql: "SELECT versification_mappings IS NULL FROM translations"), 1)
            XCTAssertEqual(try Int.fetchOne(db, sql: """
                SELECT COUNT(*) FROM translation_verses WHERE footnote_refs_json IS NULL AND cross_references_json IS NULL
                """), 2)
        }
        try DatabaseQueue().inDatabase { db in
            try compact(db, id: "T")
            try db.execute(sql: """
                CREATE TABLE headings(id, book, chapter, before_verse, level, text);
                INSERT INTO headings VALUES(1, 1, 1, 1, 1, 'Opening')
                """)
            try TranslationViews.install(in: db, moduleID: "T")
            XCTAssertEqual(try Int.fetchOne(db, sql: "SELECT kind IS NULL FROM translation_headings"), 1)
        }
        try DatabaseQueue().inDatabase { db in
            try compact(db, id: "T")
            try db.execute(sql: "CREATE TABLE translation_verses(ref)")
            try TranslationViews.install(in: db, moduleID: "T")
            // Only shared metadata selects the shared layout on landing.
            XCTAssertEqual(try Int.fetchOne(db, sql: "SELECT COUNT(*) FROM translation_verses"), 2)
            XCTAssertEqual(try Int.fetchOne(db, sql: "SELECT COUNT(*) FROM main.translation_verses"), 0)
        }
    }

    func testSharedMetadataTakesPrecedenceOverCompactTables() throws {
        try DatabaseQueue().inDatabase { db in
            try compact(db, id: "T")
            try db.execute(sql: """
                CREATE TABLE translations AS SELECT *, NULL AS file_path, NULL AS file_hash FROM translation_meta;
                UPDATE translations SET name = 'Shared';
                """)
            try TranslationViews.install(in: db, moduleID: "T")
            XCTAssertEqual(try String.fetchOne(db, sql: "SELECT name FROM translations"), "Shared")
            XCTAssertEqual(try Int.fetchOne(db, sql: "SELECT COUNT(*) FROM translation_verses"), 0)
            XCTAssertEqual(try Int.fetchOne(db, sql: "SELECT COUNT(*) FROM main.verses"), 2)
        }
    }

    func testWithoutRowIDKeepsNullLocalIDs() throws {
        for shared in [false, true] {
            try DatabaseQueue().inDatabase { db in
                try compact(db, id: "T")
                try db.execute(sql: """
                    DROP TABLE verses;
                    CREATE TABLE verses(ref INTEGER PRIMARY KEY, book, chapter, verse, text,
                        annotations_json, footnotes_json, paragraph, footnote_refs_json, poetry_json) WITHOUT ROWID;
                    INSERT INTO verses VALUES (1001001, 1, 1, 1, 'One', NULL, NULL, 0, NULL, NULL);
                    CREATE TABLE headings(book, chapter, before_verse, level, text TEXT PRIMARY KEY) WITHOUT ROWID;
                    INSERT INTO headings VALUES (1, 1, 1, 1, 'Title');
                    """)
                if shared {
                    try db.execute(sql: """
                        CREATE TABLE translations AS SELECT *, NULL AS file_path, NULL AS file_hash FROM translation_meta;
                        ALTER TABLE verses RENAME TO translation_verses;
                        ALTER TABLE translation_verses ADD COLUMN translation_id TEXT DEFAULT 'T';
                        ALTER TABLE headings RENAME TO translation_headings;
                        ALTER TABLE translation_headings ADD COLUMN translation_id TEXT DEFAULT 'T';
                        """)
                }
                try TranslationViews.install(in: db, moduleID: "T")
                let page = try TranslationRows.getChapter(db, translationId: "T", book: 1, chapter: 1)
                XCTAssertEqual(page.verses.map(\.id), [nil])
                XCTAssertEqual(page.headings.map(\.id), [nil])
            }
        }
    }

    func testSharedMetadataWithoutVerses() throws {
        try DatabaseQueue().inDatabase { db in
            try compact(db, id: "T")
            try db.execute(sql: """
                ALTER TABLE translation_meta RENAME TO translations;
                ALTER TABLE translations ADD COLUMN file_path TEXT;
                ALTER TABLE translations ADD COLUMN file_hash TEXT;
                DROP TABLE verses;
                """)
            let summary = try TranslationSummary.read(in: db, moduleID: "T")
            XCTAssertEqual(summary.module.name, "Test")
            XCTAssertTrue(summary.refs.isEmpty)
            XCTAssertTrue(summary.chapterCounts.isEmpty)
        }
    }

    func testStrongsResultsJoinTranslationViews() async throws {
        let (phone, _, _) = try await hebrew()
        try await phone.load()
        try phone.read(moduleID: "HEB1", kind: .translation) { db in
            let hits = try StrongsVerseQuery.verses(in: db, translationId: "HEB1", key: "H1254", refs: [1_001_001])
            XCTAssertEqual(hits.map(\.ref), [1_001_001])
            XCTAssertEqual(hits.first?.translationId, "HEB1")
            XCTAssertEqual(hits.first?.translationName, "בראשית")
            XCTAssertEqual(hits.first?.translationAbbrev, "HEB1")
        }
    }

    func testSummaryMatchesLanding() async throws {
        let (phone, store, _) = try await hebrew()
        let bible = try compileBible(in: scratch())
        try UserModulesFixture.copy(bible, into: store)
        _ = try await phone.conversionLibrary.install(from: bible.outputURL)
        try await phone.load()
        for id in ["HEB1", "TEST"] {
            let summary = try XCTUnwrap(phone.summary(moduleID: id, kind: .translation))
            var expected = try XCTUnwrap(store.getTranslation(id: id))
            expected.fileHash = nil
            expected.lastSynced = nil
            expected.createdAt = nil
            expected.updatedAt = nil
            let encoder = JSONEncoder()
            encoder.outputFormatting = .sortedKeys
            XCTAssertEqual(try encoder.encode(summary.module), try encoder.encode(expected))
            XCTAssertEqual(try encoder.encode(summary.books), try encoder.encode(store.read {
                try TranslationRows.getTranslationBooks($0, translationId: id)
            }))
            let numbering = try store.read { try LampVersification.declared(in: $0, translationID: id) }
            XCTAssertEqual(summary.versification.scheme, numbering.scheme)
            XCTAssertEqual(summary.versification.verseCounts, numbering.verseCounts)
            try store.read { db in
                XCTAssertEqual(summary.chapterCounts, try LampTranslationCoverage.chapterCounts(in: db, translationID: id))
                XCTAssertEqual(summary.bookNames, try LampTranslationCoverage.bookNames(in: db, translationID: id))
                XCTAssertEqual(summary.tagSources, try LampTranslationSource.declared(in: db, translationID: id))
                let refs = try Int32.fetchAll(db, sql: """
                    SELECT ref FROM translation_verses WHERE translation_id = ? ORDER BY ref
                    """, arguments: [id])
                XCTAssertEqual(summary.refs, refs)
                XCTAssertEqual(refs.map { summary.versification.original(of: Int($0)) },
                               refs.map { numbering.original(of: Int($0)) })
            }
        }
    }

    private func install(_ id: String, name: String, in phone: PhoneLibrary) async throws {
        let json = """
            {"meta":{"schemaVersion":"1.0","type":"translation","id":"\(id)","name":"\(name)",
             "abbreviation":"\(id)","language":"en"},
             "books":[{"number":1,"id":"Gen","name":"Genesis","testament":"OT",
             "chapters":[{"chapter":1,"verses":[{"v":1,"content":"Beginning"}]}]}]}
            """
        let result = try LampModuleCompiler().compile(
            data: Data(json.utf8), sourceFilename: "\(id).json",
            destinationURL: scratch().appendingPathComponent("\(id).lamp")
        )
        _ = try await phone.conversionLibrary.install(from: result.outputURL)
    }

    func testDecomposedIDSurvivesInstallationAndSummary() async throws {
        let phone = PhoneLibrary(rootURL: try scratch())
        let id = "Cafe\u{301}"
        try await install(id, name: "Coffee", in: phone)
        try await phone.load()
        let summary = try XCTUnwrap(phone.summary(moduleID: id, kind: .translation))
        XCTAssertEqual(Data(summary.module.id.utf8), Data(id.utf8))
        XCTAssertEqual(Data(try XCTUnwrap(summary.books.first).id.utf8), Data("\(id):1".utf8))
        XCTAssertEqual(summary.refs, [1_001_001])
        XCTAssertNil(phone.summary(moduleID: "Café", kind: .translation))
    }

    func testNullSummaryFieldsIsolateFailureAndRetry() async throws {
        let phone = PhoneLibrary(rootURL: try scratch())
        try await install("GOOD", name: "Good", in: phone)
        try await install("OLD", name: "Old", in: phone)
        // Keep the listing fixed while substituting older, nullable databases.
        let files = try await phone.library.installedModuleFiles()
        let url = try XCTUnwrap(phone.library.installedDatabaseURL(moduleID: "OLD"))
        let legacy = try scratch().appendingPathComponent("old.sqlite")
        let writer = try DatabaseQueue(path: legacy.path)
        try writer.inDatabase { db in
            try compact(db, id: "OLD")
            try db.execute(sql: """
                CREATE TABLE books(id, book_id, name, testament, chapter_count);
                INSERT INTO books VALUES (1, 'Gen', 'Genesis', 'OT', 3);
                """)
        }
        try writer.close()
        let intact = try Data(contentsOf: legacy)
        for mutation in ["UPDATE books SET name=NULL", "UPDATE books SET chapter_count=NULL",
                         "UPDATE translation_meta SET name=NULL", "UPDATE verses SET ref=NULL WHERE id=1"] {
            try intact.write(to: url, options: .atomic)
            let editor = try DatabaseQueue(path: url.path)
            try editor.inDatabase { try $0.execute(sql: mutation) }
            try editor.close()
            try await phone.load { files }
            XCTAssertNil(phone.summary(moduleID: "OLD", kind: .translation), mutation)
            XCTAssertEqual(phone.summary(moduleID: "GOOD", kind: .translation)?.module.name, "Good", mutation)
            XCTAssertEqual(phone.installedModuleFiles?.count, 2, mutation)
            try intact.write(to: url, options: .atomic)
            try await phone.load { files }
            XCTAssertEqual(phone.summary(moduleID: "OLD", kind: .translation)?.module.name, "Test", mutation)
        }
    }

    func testWaitingCatalogRetriesOnceAtDeadlineWithoutAnotherRead() async throws {
        try await checkCatalogRetry(failEnumeration: true)
        try await checkCatalogRetry(failEnumeration: false)
    }

    private func checkCatalogRetry(failEnumeration: Bool) async throws {
        let start = ContinuousClock.now
        let clock = OSAllocatedUnfairLock(initialState: start)
        let (timer, fire) = AsyncStream<Void>.makeStream()
        defer { fire.finish() }
        let scheduled = expectation(description: "One retry scheduled")
        let recovered = expectation(description: "Recovered translation announced")
        let phone = PhoneLibrary(
            rootURL: try scratch(),
            preparations: [.translation: { db, id in
                if clock.withLock({ $0 }) == start { throw CocoaError(.fileReadNoPermission) }
                try TranslationViews.install(in: db, moduleID: id)
            }],
            now: { clock.withLock { $0 } },
            sleepUntil: { deadline in
                XCTAssertEqual(deadline, start + .seconds(60))
                scheduled.fulfill()
                for await _ in timer {}
            }
        )
        try await install("LATE", name: "Late", in: phone)
        let token = NotificationCenter.default.addObserver(forName: .translationsDidChange, object: phone, queue: nil) { _ in
            guard phone.summary(moduleID: "LATE", kind: .translation) != nil else { return }
            XCTAssertTrue(Thread.isMainThread)
            recovered.fulfill()
        }
        defer { NotificationCenter.default.removeObserver(token) }
        do {
            try await phone.load {
                // A reader joins a load before enumeration or a summary fails.
                XCTAssertNil(phone.translationCatalog().unavailable)
                if failEnumeration { throw CocoaError(.fileReadNoPermission) }
                return try await phone.library.installedModuleFiles()
            }
            XCTAssertFalse(failEnumeration)
        } catch let error as CocoaError {
            XCTAssertTrue(failEnumeration)
            XCTAssertEqual(error.code, .fileReadNoPermission)
        }
        await fulfillment(of: [scheduled], timeout: 5)
        for _ in 0..<50 { XCTAssertTrue(phone.translationCatalog().rows.isEmpty) }
        // The first listing's announcement is queued on main; deliver it while
        // LATE is still unreadable, so only the retry's announcement counts.
        await MainActor.run {}
        clock.withLock { $0 += .seconds(60) }
        fire.finish()
        await fulfillment(of: [recovered], timeout: 5)
        XCTAssertEqual(phone.summary(moduleID: "LATE", kind: .translation)?.module.name, "Late")
        #if DEBUG
        XCTAssertEqual(phone.loadCount, 2)
        #endif
    }

    func testFirstListingAndChangedTranslationKeysNotifyEvenWithoutWaitingReaders() async throws {
        let phone = PhoneLibrary(rootURL: try scratch())
        await MainActor.run {} // Drain previous publications before observing this fixture.
        let notices = OSAllocatedUnfairLock(initialState: 0)
        let token = NotificationCenter.default.addObserver(forName: .translationsDidChange, object: phone, queue: nil) { _ in
            notices.withLock { $0 += 1 }
        }
        defer { NotificationCenter.default.removeObserver(token) }
        try await phone.load()
        await MainActor.run { XCTAssertEqual(notices.withLock { $0 }, 1) }
        try await install("NEW", name: "New", in: phone)
        try await phone.load()
        await MainActor.run { XCTAssertEqual(notices.withLock { $0 }, 2) }
        try await phone.load()
        await MainActor.run { XCTAssertEqual(notices.withLock { $0 }, 2) }
    }

    func testUnavailableChangesNotifyOnceAndRetriesStayQuiet() async throws {
        let clock = OSAllocatedUnfairLock(initialState: ContinuousClock.now)
        let phone = PhoneLibrary(rootURL: try scratch(), preparations: [.translation: { _, _ in
            throw CocoaError(.fileReadNoPermission)
        }], now: { clock.withLock { $0 } })
        try await install("OLD", name: "Old", in: phone)
        let files = try await phone.library.installedModuleFiles()
        await MainActor.run {}
        let notices = OSAllocatedUnfairLock(initialState: 0)
        let token = NotificationCenter.default.addObserver(forName: .translationsDidChange, object: phone, queue: nil) { _ in
            XCTAssertTrue(Thread.isMainThread)
            notices.withLock { $0 += 1 }
        }
        defer { NotificationCenter.default.removeObserver(token) }
        try await phone.load { files }
        await MainActor.run { XCTAssertEqual(notices.withLock { $0 }, 1) }
        for _ in 0..<50 {
            clock.withLock { $0 += .seconds(61) }
            try await phone.load { files }
        }
        await MainActor.run { XCTAssertEqual(notices.withLock { $0 }, 1) }
        try await phone.load { [] }
        await MainActor.run { XCTAssertEqual(notices.withLock { $0 }, 2) }
        try await phone.load { files }
        await MainActor.run { XCTAssertEqual(notices.withLock { $0 }, 3) }
        try await phone.remove(moduleID: "OLD", kind: .translation)
        await MainActor.run { XCTAssertEqual(notices.withLock { $0 }, 4) }
    }

    func testPublicationReuseAndRetry() async throws {
        let main = OSAllocatedUnfairLock(initialState: true)
        let opens = OSAllocatedUnfairLock(initialState: 0)
        let clock = OSAllocatedUnfairLock(initialState: ContinuousClock.now)
        let phone = PhoneLibrary(
            rootURL: try scratch().appendingPathComponent("Library"),
            preparations: [.translation: { db, id in
                XCTAssertFalse(Thread.isMainThread)
                XCTAssertEqual(sqlite3_db_readonly(db.sqliteConnection, "main"), 1)
                let attempt = opens.withLock { $0 += 1; return $0 }
                if attempt == 1 { throw CocoaError(.fileReadNoPermission) }
                try TranslationViews.install(in: db, moduleID: id)
            }],
            now: { clock.withLock { $0 } },
            isMainThread: { main.withLock { $0 } }
        )
        func name(_ id: String) -> String? { phone.summary(moduleID: id, kind: .translation)?.module.name }
        try await install("ONE", name: "First", in: phone)
        XCTAssertNil(name("ONE"))
        XCTAssertNil(phone.installedModuleFiles)
        try await phone.load()
        XCTAssertEqual(phone.installedModuleFiles?.count, 1)
        XCTAssertNil(name("ONE"))
        // An unrelated refresh must neither retry this file nor extend its wait.
        clock.withLock { $0 += .seconds(59) }
        try await phone.load()
        XCTAssertEqual(opens.withLock { $0 }, 1)
        XCTAssertNil(name("ONE"))
        clock.withLock { $0 += .seconds(1) }
        try await phone.load()
        XCTAssertEqual(name("ONE"), "First")
        XCTAssertNil(phone.summary(moduleID: "ONE", kind: .book))
        XCTAssertThrowsError(try phone.read(moduleID: "ONE", kind: .translation) { _ in XCTFail() }) {
            XCTAssertEqual($0 as? PhoneLibrary.ReadError, .mainThread)
        }
        try await phone.load()
        XCTAssertEqual(opens.withLock { $0 }, 2)
        main.withLock { $0 = false }
        try await install("ONE", name: "Revised", in: phone)
        try await install("TWO", name: "Second", in: phone)
        let files = try await phone.library.installedModuleFiles()
        let url = try XCTUnwrap(phone.library.installedDatabaseURL(moduleID: "TWO"))
        let intact = try Data(contentsOf: url)
        try Data("damaged database".utf8).write(to: url, options: .atomic)
        try await phone.load { files }
        XCTAssertEqual(name("ONE"), "Revised")
        XCTAssertNil(name("TWO"))
        XCTAssertEqual(phone.installedModuleFiles?.count, 2)
        try intact.write(to: url, options: .atomic)
        try await phone.load()
        XCTAssertEqual(name("TWO"), "Second")
        try await phone.remove(moduleID: "ONE", kind: .translation)
        XCTAssertNil(name("ONE"))
        XCTAssertEqual(name("TWO"), "Second")
    }
}

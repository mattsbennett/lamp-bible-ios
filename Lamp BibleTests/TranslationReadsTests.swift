import CryptoKit
import Foundation
import GRDB
import LampCore
import LampModuleKit
import SQLite3
import SwiftUI
import os
import XCTest
@testable import Lamp_Bible

final class TranslationReadsTests: XCTestCase {
    private let id = "FIRST"
    private let ref = 1_001_001

    private func compile(_ id: String, in store: ModuleDatabase, key: String = "H1254", word: String = "earth") throws -> ModuleCompilationResult {
        let json = """
            {"meta":{"schemaVersion":"1.0","type":"translation","id":"\(id)","name":"Parallel",
             "abbreviation":"\(id)","language":"en","versification":"org","features":{"strongs":true},
             "sourceTexts":{"annotations":[{"part":"strongs","source":"Test"}]}},
             "books":[{"number":1,"id":"Gen","name":"Beginnings","testament":"OT","chapters":[
             {"chapter":1,"headings":[{"beforeVerse":1,"level":2,"text":"Opening","kind":"division"},
             {"beforeVerse":1,"level":1,"text":"Names"}],
             "verses":[{"v":0,"content":"Title"},{"v":1,"content":{"text":"Made \(word)",
             "annotations":[{"type":"strongs","start":0,"end":4,"data":{"strongs":"\(key)"}}]},
             "paragraph":true,"crossReferences":[{"offset":4,"refs":[{"sv":43001001}]}]},
             {"v":3,"content":"Made \(word) again"}]},
             {"chapter":3,"verses":[{"v":2,"content":"Water"}]}]}]}
            """
        let folder = store.documentsURL.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
        return try LampModuleCompiler().compile(
            data: Data(json.utf8), sourceFilename: "\(id).json",
            destinationURL: folder.appendingPathComponent("\(id).lamp")
        )
    }

    private func install(_ store: ModuleDatabase, rebuild: Bool = false) async throws {
        for module in ["SECOND", id] {
            let result = try compile(module, in: store)
            if rebuild {
                try UserModulesFixture.copy(result, into: store)
                try await ModuleRebuild.withDatabase(kind: .translation, moduleID: module, from: store.fileURL) { url in
                    _ = try await store.phone.conversionLibrary.installReporting(compiledDatabaseAt: url)
                }
            } else {
                _ = try await store.phone.conversionLibrary.install(from: result.outputURL)
            }
        }
    }

    private func claim(_ store: ModuleDatabase) throws {
        try store.write { try store.recordClaim(.translation, in: $0) }
    }

    /// What `compile` writes, as the app reads it: the content of each row,
    /// without local dates, hash and row numbers.
    private static let expected: [String] = {
        let book = #"{"book_id":"Gen","book_number":1,"chapter_count":3,"id":"FIRST:1","name":"Beginnings","testament":"OT","translation_id":"FIRST"}"#
        let verse = #"{"annotations_json":"[{\"data\":{\"strongs\":\"H1254\"},\"end\":4,\"start\":0,\"type\":\"strongs\"}]","book":1,"chapter":1,"cross_references_json":"[{\"offset\":4,\"refs\":[{\"sv\":43001001}]}]","paragraph":true,"ref":1001001,"text":"Made earth","translation_id":"FIRST","verse":1}"#
        let headings = #"[{"before_verse":1,"book":1,"chapter":1,"kind":"division","level":2,"text":"Opening","translation_id":"FIRST"},{"before_verse":1,"book":1,"chapter":1,"level":1,"text":"Names","translation_id":"FIRST"}]"#
        let later = #"{"book":1,"chapter":1,"paragraph":false,"ref":1001003,"text":"Made earth again","translation_id":"FIRST","verse":3},{"book":1,"chapter":3,"paragraph":false,"ref":1003002,"text":"Water","translation_id":"FIRST","verse":2}"#
        return [
            #"{"abbreviation":"FIRST","features_json":"{\"strongs\":true}","file_path":"FIRST.lamp","id":"FIRST","is_bundled":false,"language":"en","name":"Parallel","source_texts_json":"{\"annotations\":[{\"part\":\"strongs\",\"source\":\"Test\"}]}","text_direction":"ltr","versification":"org"}"#,
            "[\(book)]", book, verse, headings, headings, headings, "[\(verse),\(later)]",
            #"["<mark>Made<\/mark> earth"]"#, "[1001001,1001003]"
        ]
    }()

    private func answers(_ store: ModuleDatabase) throws -> (rows: [String], fingerprint: String) {
        let reads = store.translations
        let api = TranslationDatabase(userDb: store, index: StrongsIndex(dbQueue: nil))
        let encoder = JSONEncoder()
        encoder.outputFormatting = .sortedKeys
        var result: [String] = []
        func save<T: Encodable>(_ value: T) throws { result.append(String(decoding: try encoder.encode(value), as: UTF8.self)) }
        let ids = [id, "SECOND"]
        XCTAssertEqual(try reads.getAllTranslations().map(\.id).sorted(), ids)
        let language = "en", missing = "de"
        XCTAssertEqual(try reads.getTranslationsByLanguage(language).map(\.id).sorted(), ids)
        XCTAssertTrue(try reads.getTranslationsByLanguage(missing).isEmpty)
        var module = try XCTUnwrap(reads.getTranslation(id: id))
        module.fileHash = nil
        module.lastSynced = nil
        module.createdAt = nil
        module.updatedAt = nil
        try save(module)
        try save(reads.getTranslationBooks(translationId: id))
        try save(reads.getTranslationBook(translationId: id, bookNumber: 1))
        let both = try reads.getVerses(translationIds: ids, ref: ref)
        XCTAssertEqual(Set(both.keys), Set(ids))
        XCTAssertEqual(try api.getVerses(translationIds: ids, ref: ref)[id]?.text, "Made earth")
        var verse = try XCTUnwrap(reads.getVerse(translationId: id, ref: ref))
        XCTAssertEqual(verse.text, "Made earth")
        XCTAssertNotNil(verse.crossReferencesJson)
        verse.id = nil
        try save(verse)
        let chapters = [(1, 3), (1, 1)]
        let pages = try reads.getChapters(translationId: id, chapters: chapters)
        XCTAssertEqual(pages.map { $0.verses.map(\.verse) }, [[2], [0, 1, 3]])
        let page = try reads.getChapter(translationId: id, book: 1, chapter: 1)
        let headings = try reads.getHeadingsForChapter(translationId: id, book: 1, chapter: 1)
        for list in [page.headings, pages.last?.headings ?? [], headings] {
            XCTAssertEqual(list.map(\.text), ["Opening", "Names"])
            try save(list.map { row in var copy = row; copy.id = nil; return copy })
        }
        let end = 1_003_002
        let verses = try reads.getVerseRange(translationId: id, startRef: ref, endRef: end)
        XCTAssertEqual(verses.map(\.ref), [ref, ref + 2, end])
        try save(verses.map { row in var copy = row; copy.id = nil; return copy })
        let stats = try reads.getVerseRangeStats(translationId: id, startRef: ref, endRef: end)
        XCTAssertEqual(stats.chapterVerseCounts, [2, 1])
        XCTAssertEqual(stats.wordCount, 6)
        XCTAssertTrue(try api.getVerseRangeStats(translationId: id, startRef: 0, endRef: 1).isResolved)
        XCTAssertFalse(try api.getVerseRangeStats(translationId: "absent", startRef: 0, endRef: 1).isResolved)
        XCTAssertEqual(try reads.getChapterCount(translationId: id, book: 1), 3)
        XCTAssertEqual(try reads.getVerseCount(translationId: id, book: 1, chapter: 1), 3)
        XCTAssertEqual(try reads.getVerseNumbers(translationId: id, book: 1, chapter: 1), [0, 1, 3])
        XCTAssertEqual(try reads.getTotalVerseCount(translationId: id), 4)
        XCTAssertEqual(try reads.getLastVerseRef(translationId: id, book: 1, chapter: 1), ref + 2)
        XCTAssertEqual(try reads.titleVerses(translationId: id), [ref - 1])
        XCTAssertTrue(try reads.verseExists(translationId: id, ref: ref))
        XCTAssertFalse(try reads.verseExists(translationId: id, ref: ref + 1))

        let key = "H1254"
        let source = try reads.verseSource(for: id)
        let index = try StrongsIndex.inMemory()
        let fingerprint = try index.fingerprint(of: id, source: source)
        XCTAssertEqual(try index.buildAndWait(id, from: source), 1)
        XCTAssertEqual(index.refs(translationId: id, key: key, source: source), [ref])
        XCTAssertEqual(try reads.countStrongsOccurrences(translationId: id, strongsNum: key, bookRange: nil), 1)
        let hits = try reads.searchVersesByStrongs(translationId: id, strongsNum: key, bookRange: nil, limit: 1)
        XCTAssertEqual(hits.map(\.ref), [ref])
        try save(hits.map(\.snippet))
        for db in [api, TranslationDatabase(userDb: store, index: index)] {
            XCTAssertEqual(try db.countStrongsOccurrences(translationId: id, strongsNum: key), 1)
            XCTAssertEqual(try db.countStrongsOccurrences(translationId: id, strongsNum: key, bookRange: 2...3), 0)
            XCTAssertEqual(try db.strongsReferences(translationId: id, key: key), [ref])
            XCTAssertEqual(try db.searchVersesByStrongs(translationId: id, strongsNum: key).map(\.snippet), hits.map(\.snippet))
            XCTAssertEqual(try db.analyzeStrongs(key: key, translationId: id)?.references, [ref])
        }

        let selected = Set(ids)
        XCTAssertEqual(try reads.forSearch().getAllTranslations().map(\.id).sorted(), ids)
        let one = try reads.searchVerses(query: "earth", translationIds: selected, bookRange: 1...1, limit: 2)
        XCTAssertTrue(one.unsearched.isEmpty)
        XCTAssertEqual(one.results.count, 4)
        try save(one.results.filter { $0.translationId == id }.map(\.ref))
        let multi = try api.searchAllTranslations(query: "made earth", translationIds: selected)
        XCTAssertEqual(Set(multi.results.map(\.id)), Set(one.results.map(\.id)))
        let split = try api.searchAllTranslations(query: "earth", translationIds: selected, limit: 2)
        XCTAssertEqual(split.results.map(\.translationId), ids)
        XCTAssertTrue(try api.searchAllTranslations(query: "earth", translationIds: selected, bookRange: 2...3).results.isEmpty)
        return (result, fingerprint)
    }

    func testEveryReadOnOriginalArchiveAndRebuild() async throws {
        var fingerprints: [String] = []
        for rebuild in [false, true] {
            let store = try UserModulesFixture.empty(in: self)
            try await install(store, rebuild: rebuild)
            try await store.phone.load()
            try claim(store)
            let found = try answers(store)
            XCTAssertEqual(found.rows, Self.expected, "Rebuilt: \(rebuild)")
            fingerprints.append(found.fingerprint)
        }
        // Core's digest of the one tagged verse, worked out here.
        let tags = #"[{"data":{"strongs":"H1254"},"end":4,"start":0,"type":"strongs"}]"#
        let digest = SHA256.hash(data: Data("1001001\u{1F}\(tags)\u{1E}".utf8)).map { String(format: "%02x", $0) }.joined()
        XCTAssertEqual(fingerprints.map { $0.split(separator: ":").last.map(String.init) }, [digest, digest])
    }

    private enum MinimalLayout {
        case metadataOnly, shared, compact

        func write(to url: URL) throws {
            let queue = try DatabaseQueue(path: url.path)
            try queue.write { db in
                let shared = self != .compact
                let metadata = shared ? "translations" : "translation_meta"
                let sync = shared ? ", 'FIRST.lamp' AS file_path, NULL AS file_hash" : ""
                try db.execute(sql: """
                    CREATE TABLE \(metadata) AS SELECT 'FIRST' AS id, 'First' AS name, 'F' AS abbreviation,
                        NULL AS description, 'en' AS language, NULL AS language_name, 'ltr' AS text_direction,
                        NULL AS translation_philosophy, NULL AS year, NULL AS publisher, NULL AS copyright,
                        NULL AS copyright_year, NULL AS license, NULL AS source_texts_json,
                        '{"strongs":true}' AS features_json, 'org' AS versification\(sync);
                    """)
                guard self != .metadataOnly else { return }
                let prefix = shared ? "translation_" : ""
                let owner = shared ? "translation_id TEXT DEFAULT 'FIRST'," : ""
                let extra = shared ? ", footnote_refs_json, poetry_json" : ""
                // Deliberately sparse rowids, with heading titles in reverse alphabetical order.
                try db.execute(sql: """
                    CREATE TABLE \(prefix)verses(\(owner) ref, book, chapter, verse, text, annotations_json,
                        footnotes_json, paragraph\(extra));
                    INSERT INTO \(prefix)verses(rowid, ref, book, chapter, verse, text, annotations_json, paragraph)
                    VALUES (41, 1001001, 1, 1, 1, 'Made earth',
                        '[{"type":"strongs","start":0,"end":4,"data":{"strongs":"H1254"}}]', 1),
                        (77, 1001003, 1, 1, 3, 'Water', NULL, 0);
                    CREATE TABLE \(prefix)headings(\(owner) book, chapter, before_verse, level, text);
                    INSERT INTO \(prefix)headings(rowid, book, chapter, before_verse, level, text)
                    VALUES (8, 1, 1, 1, 2, 'Opening'), (32, 1, 1, 1, 1, 'Names');
                    """)
            }
            try queue.close()
        }
    }

    private func checkMinimalAnswers(_ store: ModuleDatabase, layout: MinimalLayout) throws {
        let reads = store.translations, isEmpty = layout == .metadataOnly
        let tagged = #"[{"type":"strongs","start":0,"end":4,"data":{"strongs":"H1254"}}]"#
        let refs = isEmpty ? [] : [ref, ref + 2], texts = isEmpty ? [] : ["Made earth", "Water"]
        func checkHeadings(_ rows: [TranslationHeading]) {
            XCTAssertEqual(rows.map(\.text), isEmpty ? [] : ["Opening", "Names"])
        }
        func checkHits(_ hits: [TranslationSearchResult], snippet: String, rank: Double, rawText: String?) throws {
            guard !isEmpty else { return XCTAssertEqual(hits.map(\.ref), []) }
            XCTAssertEqual(hits.count, 1)
            let hit = try XCTUnwrap(hits.first)
            XCTAssertEqual([hit.id, hit.translationId, hit.translationName, hit.translationAbbrev, hit.snippet],
                           ["FIRST:1001001", id, "First", "F", snippet])
            XCTAssertEqual([hit.ref, hit.book, hit.chapter, hit.verse], [ref, 1, 1, 1])
            XCTAssertEqual(hit.rank, rank)
            XCTAssertEqual(hit.rawText, rawText)
        }
        XCTAssertEqual(try reads.getAllTranslations().map(\.name), ["First"])
        XCTAssertEqual(try reads.getTranslationsByLanguage("en").map(\.id), [id])
        XCTAssertEqual(try reads.getTranslation(id: id)?.versification, "org")
        XCTAssertEqual(try reads.getVerse(translationId: id, ref: ref)?.text, texts.first)
        XCTAssertEqual(try reads.getVerses(translationIds: [id], ref: ref).mapValues(\.text), isEmpty ? [:] : [id: "Made earth"])
        XCTAssertEqual(try reads.getVerseRange(translationId: id, startRef: ref, endRef: ref + 2).map(\.text), texts)
        let page = try reads.getChapter(translationId: id, book: 1, chapter: 1)
        let pages = try reads.getChapters(translationId: id, chapters: [(1, 1)])
        XCTAssertEqual(pages.count, 1)
        for chapter in [page] + pages {
            XCTAssertEqual(chapter.verses.map(\.ref), refs)
            XCTAssertEqual(chapter.verses.map(\.text), texts)
            checkHeadings(chapter.headings)
        }
        checkHeadings(try reads.getHeadingsForChapter(translationId: id, book: 1, chapter: 1))
        let stats = try reads.getVerseRangeStats(translationId: id, startRef: ref, endRef: ref + 2)
        XCTAssertTrue(stats.isResolved)
        XCTAssertEqual(stats.wordCount, isEmpty ? 0 : 3)
        XCTAssertEqual(stats.chapterVerseCounts, isEmpty ? [] : [2])
        XCTAssertEqual(stats.firstBook, isEmpty ? nil : 1)
        // These layouts have no table of books.
        XCTAssertEqual(try reads.getTranslationBooks(translationId: id).map(\.bookNumber), [])
        XCTAssertNil(try reads.getTranslationBook(translationId: id, bookNumber: 1))
        XCTAssertEqual(try reads.getChapterCount(translationId: id, book: 1), isEmpty ? 0 : 1)
        XCTAssertEqual(try reads.getVerseCount(translationId: id, book: 1, chapter: 1), refs.count)
        XCTAssertEqual(try reads.getLastVerseRef(translationId: id, book: 1, chapter: 1), refs.last ?? 0)
        XCTAssertEqual(try reads.titleVerses(translationId: id), [])
        XCTAssertEqual(try reads.getVerseNumbers(translationId: id, book: 1, chapter: 1), isEmpty ? [] : [1, 3])
        XCTAssertEqual(try reads.getTotalVerseCount(translationId: id), refs.count)
        XCTAssertEqual(try reads.verseExists(translationId: id, ref: ref), !isEmpty)
        XCTAssertEqual(try reads.countStrongsOccurrences(translationId: id, strongsNum: "H1254", bookRange: nil), isEmpty ? 0 : 1)
        try checkHits(reads.searchVersesByStrongs(translationId: id, strongsNum: "H1254", bookRange: nil, limit: 5),
                      snippet: "<mark>Made</mark> earth", rank: 1, rawText: tagged)
        try checkHits(reads.searchVerses(query: "earth", translationIds: [id], bookRange: nil, limit: 5).results,
                      snippet: "Made <mark>earth</mark>", rank: -1, rawText: nil)
    }

    private func checkMinimal(_ layout: MinimalLayout) async throws {
        let store = try UserModulesFixture.empty(in: self)
        let file = store.documentsURL.appendingPathComponent("FIRST.sqlite")
        let archive = store.documentsURL.appendingPathComponent("FIRST.lamp")
        try layout.write(to: file)
        XCTAssertEqual(try LampPortableModuleInspector.inspect(databaseAt: file, requireImportSchema: true),
                       LampPortableModuleDescriptor(id: id, kind: .translation))
        try LampZlib.compress(fileAt: file, to: archive)
        func columns(_ db: Database) throws -> [Set<String>] {
            try ["translations", "translation_books", "translation_verses", "translation_headings"].map { table in
                Set(try Row.fetchAll(db, sql: "PRAGMA table_info(\(table))").map { $0["name"] as String })
            }
        }
        let expectedColumns = try store.read(columns)
        _ = try await store.phone.conversionLibrary.install(from: archive)
        try await store.phone.load()
        try claim(store)
        XCTAssertEqual(try store.translations.getTranslation(id: id)?.id, id)
        let summary = try XCTUnwrap(store.phone.summary(moduleID: id, kind: .translation))
        XCTAssertEqual(summary.refs, layout == .metadataOnly ? [] : [1_001_001, 1_001_003])
        XCTAssertEqual(summary.chapterCounts, layout == .metadataOnly ? [:] : [1: 1])
        XCTAssertEqual(summary.versification.scheme, .original)
        try checkMinimalAnswers(store, layout: layout)
        try store.phone.read(moduleID: id, kind: .translation) { db in
            XCTAssertEqual(try columns(db), expectedColumns)
            XCTAssertEqual(try LampTranslationCoverage.chapterCounts(in: db, translationID: id), [:])
            XCTAssertEqual(try LampVersification.declared(in: db, translationID: id).scheme, .original)
            guard layout != .metadataOnly else { return }
            let prefix = layout == .compact ? "" : "translation_"
            for child in ["verses", "headings"] {
                let actual = try Row.fetchAll(db, sql: "SELECT id, text FROM temp.translation_\(child) ORDER BY id")
                let raw = try Row.fetchAll(db, sql: "SELECT rowid AS id, text FROM main.\(prefix)\(child) ORDER BY rowid")
                XCTAssertEqual(actual.count, 2)
                XCTAssertEqual(actual, raw)
            }
            XCTAssertEqual(try LampStrongsIndex.fingerprint(table: "translation_verses", translationID: id, in: db),
                           try LampStrongsIndex.fingerprint(table: "main.\(prefix)verses",
                                                            translationID: layout == .compact ? nil : id, in: db))
        }
    }

    func testSharedMetadataOnlyIsRead() async throws { try await checkMinimal(.metadataOnly) }
    func testSharedWithoutIDsIsRead() async throws { try await checkMinimal(.shared) }
    func testCompactWithoutIDsIsRead() async throws { try await checkMinimal(.compact) }

    func testNullableTranslationRowsKeepDefaultsAndTextOnlyFields() throws {
        let store = try UserModulesFixture.empty(in: self)
        let file = store.documentsURL.appendingPathComponent("legacy.sqlite")
        try MinimalLayout.shared.write(to: file)
        try DatabaseQueue(path: file.path).inDatabase { db in
            try db.execute(sql: """
                UPDATE translations SET versification = NULL, text_direction = NULL;
                ALTER TABLE translation_verses ADD COLUMN cross_references_json;
                UPDATE translation_verses SET paragraph = NULL WHERE verse = 1;
                UPDATE translation_verses SET cross_references_json = CAST('[]' AS BLOB) WHERE verse = 3;
                ALTER TABLE translation_headings ADD COLUMN kind;
                UPDATE translation_headings SET kind = 42;
                """)
            try TranslationViews.install(in: db, moduleID: id)
            func check(_ module: TranslationModule?) {
                XCTAssertEqual(module?.versification, "standard")
                XCTAssertEqual(module?.textDirection, "ltr")
            }
            XCTAssertNoThrow(check(try TranslationRows.getAllTranslations(db, bundledOnly: false).first))
            XCTAssertNoThrow(check(try TranslationRows.getTranslation(db, id: id)))
            XCTAssertNoThrow(check(try TranslationSummary.read(in: db, moduleID: id).module))
            XCTAssertEqual(try TranslationRows.getVerse(db, translationId: id, ref: ref)?.paragraph, false)
            XCTAssertNil(try XCTUnwrap(TranslationRows.getVerse(db, translationId: id, ref: ref + 2)).crossReferencesJson)
            XCTAssertNil(try XCTUnwrap(TranslationRows.getHeadingsForChapter(db, translationId: id, book: 1, chapter: 1).first).rawKind)
            XCTAssertEqual(try TranslationRows.getChapter(db, translationId: id, book: 1, chapter: 1).verses.map(\.paragraph),
                           [false, false])

            try db.execute(sql: "UPDATE main.translations SET name = NULL")
            XCTAssertThrowsError(try TranslationRows.getAllTranslations(db))
            XCTAssertThrowsError(try TranslationSummary.read(in: db, moduleID: id))
        }
    }

    func testCoreReadersChooseLayoutBehindShadowingViews() throws {
        for layout in [MinimalLayout.compact, .shared] {
            let store = try UserModulesFixture.empty(in: self)
            let file = store.documentsURL.appendingPathComponent("FIRST.sqlite")
            try layout.write(to: file)
            let queue = try DatabaseQueue(path: file.path)
            try queue.inDatabase { db in
                let compact = layout == .compact
                if compact {
                    try db.execute(sql: """
                        CREATE TABLE books(id, book_id, name, testament, chapter_count);
                        INSERT INTO books VALUES (1, 'Gen', 'Genesis', 'OT', 7);
                        """)
                } else {
                    try db.execute(sql: """
                        CREATE TABLE translation_books(id, translation_id, book_number, book_id, name, testament, chapter_count);
                        INSERT INTO translation_books VALUES ('FIRST:1', 'FIRST', 1, 'Gen', 'Genesis', 'OT', 7);
                        """)
                }
                try TranslationViews.install(in: db, moduleID: id)
                XCTAssertTrue(try db.viewExists("translation_verses", in: "temp"))
                // Compact files answer for their sole translation. Shared readers scope by ID.
                XCTAssertEqual(try LampTranslationCoverage.chapterCounts(in: db, translationID: id), [1: 7])
                XCTAssertEqual(try LampTranslationCoverage.chapterCounts(in: db, translationID: "other"),
                               compact ? [1: 7] : [:])
                XCTAssertEqual(try LampVersification.declared(in: db, translationID: "other").scheme,
                               compact ? .original : .english)
                let source = try XCTUnwrap(LampStrongsAnalysisReader.VerseSource.find(in: db, translationID: id))
                XCTAssertEqual(source.table, compact ? "verses" : "translation_verses")
                XCTAssertEqual(source.translationID, compact ? nil : id)
                XCTAssertEqual(try LampStrongsIndex.fingerprint(table: source.table, translationID: source.translationID, in: db),
                               try LampStrongsIndex.fingerprint(table: "main.\(source.table)", translationID: nil, in: db))
            }
            try queue.close()
        }
    }

    func testReadAfterServerFetch() async throws {
        let (store, server, _) = try await UserModulesFixture.agreed(in: self)
        let bundle = await server.file(LampSyncSettingsStore.path)
        let manifest = try LampSyncSettingsBundle.decode(XCTUnwrap(bundle).data).manifest
        let conversion = LibraryConversion(database: store, phone: store.phone,
            support: store.documentsURL.appendingPathComponent("Support"),
            kinds: [.translation], exceptionDefaults: conversionDefaults(), availableBytes: { _ in .max })
        await conversion.run(.init(source: UserModulesFixture.source, storage: LibraryServerStorage(server: server),
                                   manifest: manifest))
        let fetches = await server.fetches
        XCTAssertEqual(fetches, ["Translations/HEB1.lamp"])
        XCTAssertTrue(store.isClaimed(.translation))
        try store.write { try $0.execute(sql: "DELETE FROM translation_verses") }
        let api = TranslationDatabase(userDb: store, index: StrongsIndex(dbQueue: nil))
        XCTAssertEqual(try api.getVerse(translationId: "HEB1", ref: ref)?.text, "בראשית ברא אלהים")
        XCTAssertEqual(try api.searchAllTranslations(query: "ברא", translationIds: ["HEB1"]).results.map(\.ref), [ref])
    }

    func testBibleShelfGroupsVisibleTranslations() async throws {
        let store = try UserModulesFixture.empty(in: self)
        try await install(store)
        try await store.phone.load()
        try claim(store)
        let database = TranslationDatabase(userDb: store, index: StrongsIndex(dbQueue: nil))
        let bibles = try await PhoneBibles.load(database: database, hidden: "SECOND")
        let sections = bibles.shelf.sections
        let english = try XCTUnwrap(sections.first { $0.rows.contains { $0.moduleID == "BSB" } })
        let installed = try XCTUnwrap(english.rows.first { $0.moduleID == id })
        XCTAssertEqual(installed.name, "Parallel")
        XCTAssertEqual(installed.abbreviation, id)
        XCTAssertTrue(installed.tagsStrongs)
        XCTAssertEqual(installed.coverageLine, "1 book")
        let info = await bibles.info(for: installed.id, database: database)
        XCTAssertEqual(info?.isBundled, false)
        XCTAssertFalse(sections.flatMap(\.rows).contains { $0.moduleID == "SECOND" })
        XCTAssertEqual(sections.last?.title, "Biblical Languages")
        XCTAssertEqual(sections.last?.rows.map(\.moduleID), ["TAHOT", "TAGNT", "LXX"])
        XCTAssertEqual(sections.last?.rows.last?.coverageLine, "Old Testament only")
    }

    func testBibleOpensAtCurrentPassage() async throws {
        try await checkBibleOpening(at: 43_003_016, expected: 43_003_016)
    }

    func testBibleOpensAtFirstBookWhenUncovered() async throws {
        try await checkBibleOpening(at: 19_023_004, expected: 40_001_001)
    }

    func testBibleClampsToLastChapter() async throws {
        try await checkBibleOpening(at: 43_022_016, expected: 43_021_001)
    }

    func testBibleKeepsPlanReading() async throws {
        let store = try UserModulesFixture.empty(in: self)
        let database = TranslationDatabase(userDb: store, index: StrongsIndex(dbQueue: nil))
        let bibles = try await PhoneBibles.load(database: database, hidden: "")
        try await MainActor.run {
            let navigator = AppNavigator()
            let passage = AppNavigator.Passage(verseID: 43_003_016, planMode: true, planID: LampExactID("plan"))
            navigator.open(.passage(passage))
            navigator.open(.bibles)
            bibles.open(LampExactID("TAGNT"), at: 43_003_018, in: navigator) { _ in XCTFail("The open reader takes it") }
            XCTAssertEqual(navigator.path, [.passage(passage)])
            let choice = try XCTUnwrap(navigator.pendingBible)
            let reading = ReaderView.VerseFetch.planReading(translationId: "BSB", startRef: 43_003_016, endRef: 43_004_002)
            let fetch = ReaderView.VerseFetch.translationChange(
                to: choice.translation.id, chapterCounts: choice.counts,
                current: reading, planMode: passage.planMode, verse: 43_003_018
            )
            guard case let .planReading(id, start, end) = fetch else {
                return XCTFail("Lost plan reading")
            }
            XCTAssertEqual(id, "TAGNT")
            XCTAssertEqual(start, 43_003_016)
            XCTAssertEqual(end, 43_004_002)
        }
    }

    private func checkBibleOpening(at verse: Int, expected: Int) async throws {
        let store = try UserModulesFixture.empty(in: self)
        let database = TranslationDatabase(userDb: store, index: StrongsIndex(dbQueue: nil))
        let bibles = try await PhoneBibles.load(database: database, hidden: "")
        await MainActor.run {
            let navigator = AppNavigator()
            navigator.open(.bibles)
            var chosen: ReaderView.SceneTranslation?
            bibles.open(LampExactID("TAGNT"), at: verse, in: navigator) { chosen = $0 }
            XCTAssertEqual(chosen, .init(shown: "TAGNT"))
            guard case .passage(let passage) = navigator.path.last else { return XCTFail("Reader did not open") }
            XCTAssertEqual(passage.translationID, LampExactID("TAGNT"))
            XCTAssertEqual(passage.verseID, expected)
        }
    }

    func testPickerRecognizesNehemiahWithinEzra() async throws {
        let store = try UserModulesFixture.empty(in: self)
        try UserModulesFixture.copy(compile(id, in: store), into: store)
        try await store.write { [id] db in
            for book in 2...66 where book != 16 {
                try db.execute(sql: """
                    INSERT INTO translation_books(id, translation_id, book_number, book_id, name, testament, chapter_count)
                    VALUES (?, ?, ?, ?, ?, ?, ?)
                    """, arguments: ["FIRST:\(book)", id, book, String(book), "Book \(book)",
                                     book < 40 ? "OT" : "NT", book == 15 ? 23 : 1])
            }
        }
        try await UserModulesFixture.move([.translation], in: store)
        let database = TranslationDatabase(userDb: store, index: StrongsIndex(dbQueue: nil))
        XCTAssertTrue(database.holdsWholeBible(translationId: id))
    }

    func testMainThreadMatrixAndRemoval() async throws {
        let store = try UserModulesFixture.empty(in: self)
        try await install(store)
        let api = TranslationDatabase(userDb: store, index: StrongsIndex(dbQueue: nil))
        try await store.phone.load()
        try claim(store)
        try await MainActor.run {
            let translation = try XCTUnwrap(api.getTranslation(id: id))
            XCTAssertEqual(try api.getAllTranslations().map(\.id).filter { [id, "SECOND"].contains($0) }, [id, "SECOND"])
            XCTAssertTrue(api.installedTranslationIDs().contains(id))
            XCTAssertEqual(api.held([id, "absent"]), [id])
            XCTAssertEqual(api.hiddenTranslationIDs(in: id), [id])
            XCTAssertEqual(api.coveredBooks(translationId: id), [1])
            XCTAssertEqual(api.covers(1, translationId: id), true)
            XCTAssertFalse(api.holdsWholeBible(translationId: id))
            XCTAssertEqual(api.chapterCounts(translationId: id), [1: 3])
            XCTAssertEqual(api.ownBookNames(translationId: id), [1: "Beginnings"])
            XCTAssertEqual(api.bookName(1, translationId: id), "Beginnings")
            XCTAssertEqual(api.bookName(2, translationId: id), "Exodus")
            XCTAssertEqual(api.versification(of: translation).scheme, store.phone.summary(moduleID: id, kind: .translation)?.versification.scheme)
            XCTAssertEqual(api.tagSources(of: id).first?.source, "Test")
            XCTAssertEqual(try api.getTranslationBooks(translationId: id).map(\.id), ["FIRST:1"])
            XCTAssertEqual(try api.getTranslationBook(translationId: id, bookNumber: 1)?.name, "Beginnings")
            XCTAssertEqual(try api.getChapterCount(translationId: id, book: 1), 3)
            XCTAssertEqual(try api.getVerseCount(translationId: id, book: 1, chapter: 1), 3)
            XCTAssertEqual(try api.getVerseNumbers(translationId: id, book: 1, chapter: 1), [0, 1, 3])
            XCTAssertEqual(try api.getLastVerseRef(translationId: id, book: 1, chapter: 1), ref + 2)
            XCTAssertTrue(try api.verseExists(translationId: id, ref: ref))
            XCTAssertEqual(try api.titleVerses(translationId: id), [ref - 1])
            XCTAssertEqual(try api.getTotalVerseCount(translationId: id), 4)
            XCTAssertThrowsError(try store.translations.getVerse(translationId: id, ref: ref)) {
                XCTAssertEqual($0 as? PhoneLibrary.ReadError, .mainThread)
            }
        }
        try await store.phone.remove(moduleID: id, kind: .translation)
        await MainActor.run {
            XCTAssertFalse(api.installedTranslationIDs().contains(id))
            XCTAssertTrue(api.chapterCounts(translationId: id).isEmpty)
            XCTAssertTrue(api.ownBookNames(translationId: id).isEmpty)
        }
    }

    func testIndexSourceTracksInstalledFileAndRejectsReplacement() async throws {
        let store = try UserModulesFixture.empty(in: self)
        try await install(store)
        try await store.phone.load()
        try claim(store)
        let api = TranslationDatabase(userDb: store, index: StrongsIndex(dbQueue: nil))
        let old = try api.verseSource(for: id)
        let stamp = try StrongsIndex.stamp(of: id, in: old)
        XCTAssertEqual(stamp, old.verseStamp)
        let queue = try old.openIndexReader()
        try await queue.read { db in
            XCTAssertEqual(sqlite3_db_readonly(db.sqliteConnection, "main"), 1)
            XCTAssertEqual(try Int.fetchOne(db, sql: "SELECT COUNT(*) FROM translation_verses"), 4)
        }
        try queue.close()
        let replacement = try compile(id, in: store, key: "H123")
        _ = try await store.phone.conversionLibrary.install(from: replacement.outputURL)
        try await store.phone.load()
        XCTAssertThrowsError(try old.openIndexReader())
        let new = try api.verseSource(for: id)
        XCTAssertNotEqual(try StrongsIndex.stamp(of: id, in: new), stamp)
        XCTAssertEqual(try api.strongsReferences(translationId: id, key: "H123"), [ref])
    }

    func testResolverTruthTableWithUnrelatedUnavailableFile() async throws {
        let store = try UserModulesFixture.empty(in: self)
        try claim(store)
        let phone = store.phone
        _ = try await phone.conversionLibrary.install(from: compile(id, in: store).outputURL)
        let files = try await phone.library.installedModuleFiles()
        let url = try XCTUnwrap(phone.library.installedDatabaseURL(moduleID: id))
        try Data("broken".utf8).write(to: url, options: .atomic)
        try await phone.load { files }
        XCTAssertEqual(phone.translationCatalog().unavailable, [LampExactID(id)])
        let api = TranslationDatabase(userDb: store, index: StrongsIndex(dbQueue: nil))
        XCTAssertEqual(api.held("BSBs"), "BSB", "An unrelated unavailable file cannot block the rename")
    }

    func testResolverTruthTable() async throws {
        let store = try UserModulesFixture.empty(in: self)
        try claim(store)
        let phone = store.phone
        let api = TranslationDatabase(userDb: store, index: StrongsIndex(dbQueue: nil))
        for name in ["ASVs", "ESV", "unlisted", "FIRST"] {
            _ = try await phone.conversionLibrary.install(from: compile(name, in: store).outputURL)
        }
        let inventory = try await phone.library.installedModuleFiles()
        let orphan = try XCTUnwrap(inventory.first { $0.module.id == "unlisted" })
        try FileManager.default.removeItem(at: orphan.fileURL)
        let files = try await phone.library.installedModuleFiles()
        XCTAssertFalse(files.contains { $0.module.id == "unlisted" })
        for name in ["ASVs", "ESV"] {
            let url = try XCTUnwrap(phone.library.installedDatabaseURL(moduleID: name))
            try Data("broken".utf8).write(to: url, options: .atomic)
        }
        try await phone.load {
            XCTAssertNil(phone.installedModuleFiles)
            XCTAssertEqual(api.held("BSBs"), "BSB")
            XCTAssertEqual(try api.getTranslation(id: "BSBs")?.id, "BSB")
            XCTAssertEqual(api.held("ASVs"), "ASVs")
            XCTAssertThrowsError(try api.getTranslation(id: "ASVs"))
            return files
        }
        XCTAssertEqual(api.held("ASVs"), "ASVs")
        XCTAssertEqual(try api.resolvedID("ASVs"), "ASVs")
        XCTAssertEqual(api.held("ESVs"), "ESV")
        XCTAssertEqual(try api.resolvedID("ESVs"), "ESV")
        XCTAssertThrowsError(try api.resolvedID("unlisted"))
        XCTAssertEqual(try api.getTranslation(id: "FIRST")?.id, "FIRST")
        for name in ["ASVs", "ESVs", "unlisted"] {
            XCTAssertThrowsError(try api.getTranslation(id: name)) {
                XCTAssertEqual($0 as? PhoneLibrary.ReadError, .unresolved)
            }
        }

        let dictionary = try UserModulesFixture.empty(in: self)
        try claim(dictionary)
        let json = """
            {"meta":{"schemaVersion":"3.1","id":"ESVs","type":"dictionary","name":"Themes","keyType":"headword","language":"english"},
             "entries":[{"key":"creation","lemma":"Creation","blocks":[{"type":"paragraph","content":{"text":"Making the world."}}]}]}
            """
        let result = try LampModuleCompiler().compile(
            data: Data(json.utf8), sourceFilename: "ESVs.json",
            destinationURL: dictionary.documentsURL.appendingPathComponent("ESVs.lamp")
        )
        _ = try await dictionary.phone.conversionLibrary.install(from: result.outputURL)
        try await dictionary.phone.load()
        XCTAssertEqual(dictionary.phone.installedModuleFiles?.first?.module.kind, .dictionary)
        XCTAssertNil(try TranslationDatabase(userDb: dictionary).getTranslation(id: "ESVs"))
    }

    func testOutsideModulesTranslationIsUnavailable() async throws {
        let store = try UserModulesFixture.empty(in: self)
        try claim(store)
        let phone = store.phone
        let source = try compile("ASVs", in: store).outputURL
        _ = try await phone.conversionLibrary.install(from: source)
        let files = try await phone.library.installedModuleFiles()
        let outside = LampInstalledModuleFile(module: try XCTUnwrap(files.first).module, fileURL: source)
        try await phone.load { [outside] }
        XCTAssertEqual(phone.installedModuleFiles, [])
        XCTAssertEqual(phone.translationCatalog().unavailable, [LampExactID("ASVs")])
        let api = TranslationDatabase(userDb: store)
        XCTAssertEqual(try api.resolvedID("ASVs"), "ASVs")
        XCTAssertThrowsError(try api.getTranslation(id: "ASVs"))
    }

    func testDeniedDatabaseDirectoryKeepsStoredSpelling() async throws {
        let store = try UserModulesFixture.empty(in: self)
        try claim(store)
        let phone = store.phone
        let api = TranslationDatabase(userDb: store)
        _ = try await phone.conversionLibrary.install(from: compile("ASVs", in: store).outputURL)
        let url = try XCTUnwrap(phone.library.installedDatabaseURL(moduleID: "ASVs"))
        let bytes = try Data(contentsOf: url)
        let dir = url.deletingLastPathComponent().path
        let manager = FileManager.default
        let mode = try XCTUnwrap(manager.attributesOfItem(atPath: dir)[.posixPermissions] as? NSNumber)
        for permissions in [0o000, 0o400, 0o600] {
            try manager.setAttributes([.posixPermissions: permissions], ofItemAtPath: dir)
            defer { try? manager.setAttributes([.posixPermissions: mode], ofItemAtPath: dir) }
            var info = stat()
            let result = stat(url.path, &info)
            let code = errno
            XCTAssertEqual(result, -1)
            XCTAssertEqual(code, EACCES)
            if permissions != 0 {
                let handle = try XCTUnwrap(opendir(dir))
                defer { closedir(handle) }
                var names: [String] = []
                while let entry = readdir(handle) {
                    let count = Int(entry.pointee.d_namlen)
                    names.append(withUnsafeBytes(of: entry.pointee.d_name) {
                        String(decoding: $0.prefix(count), as: UTF8.self)
                    })
                }
                XCTAssertTrue(names.contains(url.lastPathComponent))
            }
            do { try await phone.load() } catch {
                print("Mode \(String(permissions, radix: 8)) enumeration: \(PhoneLibrary.errorCase(error))")
            }
            XCTAssertThrowsError(try phone.library.installedDatabaseExists(moduleID: "ASVs")) {
                XCTAssertEqual(($0 as? LampLibrary.InstalledDatabaseLookupError)?.code, EACCES)
            }
            XCTAssertThrowsError(try api.resolvedID("ASVs"))
            XCTAssertEqual(api.held("ASVs"), "ASVs")
            XCTAssertEqual(try api.getTranslation(id: "ASV")?.id, "ASV")
            // Enumeration may fail outright on this filesystem. Also
            // exercise a successful inventory that skipped the denied file.
            try await phone.load { [] }
            XCTAssertThrowsError(try api.resolvedID("ASVs"))
            XCTAssertEqual(api.held("ASVs"), "ASVs")
            await MainActor.run {
                XCTAssertNil(ReaderView.sceneTranslationUpdate(restored: "ASVs", preferred: "BSB", database: api))
            }
        }
        XCTAssertEqual(try Data(contentsOf: url), bytes)
        try await phone.load()
        XCTAssertEqual(try api.getTranslation(id: "ASVs")?.id, "ASVs")
    }

    func testThrowingProbeStopsRenameAndCostsNothingOnRedraw() async throws {
        let calls = OSAllocatedUnfairLock(initialState: [LampExactID: Int]())
        let store = try UserModulesFixture.empty(in: self, probe: { id in
            let attempt = calls.withLock { counts in
                counts[LampExactID(id), default: 0] += 1
                return counts[LampExactID(id)]!
            }
            if id == "ASVs" && attempt == 1 { throw CocoaError(.fileReadNoPermission) }
            return id == "ASVs"
        })
        try claim(store)
        let api = TranslationDatabase(userDb: store)
        let phone = store.phone
        _ = try await phone.conversionLibrary.install(from: compile("ASVs", in: store).outputURL)
        try await phone.load {
            try await MainActor.run {
                for _ in 0..<50 {
                    XCTAssertEqual(api.held("ASVs"), "ASVs")
                    XCTAssertThrowsError(try api.resolvedID("ASVs"))
                    XCTAssertNil(ReaderView.sceneTranslationUpdate(restored: "ASVs", preferred: "BSB", database: api))
                    XCTAssertNil(api.covers(1, translationId: "ASVs"))
                    XCTAssertTrue(api.ownBookNames(translationId: "ASVs").isEmpty)
                    XCTAssertEqual(api.held("BSBs"), "BSB")
                }
                XCTAssertEqual(calls.withLock { $0 }, [LampExactID("ASVs"): 1, LampExactID("BSBs"): 1])
            }
            return []
        }
        XCTAssertThrowsError(try api.resolvedID("ASVs"))
        XCTAssertEqual(api.held("ASVs"), "ASVs")
        XCTAssertEqual(calls.withLock { $0[LampExactID("ASVs")] }, 2)
        try await phone.load {
            XCTAssertThrowsError(try api.resolvedID("ASVs"))
            XCTAssertEqual(calls.withLock { $0[LampExactID("ASVs")] }, 3)
            return try await phone.library.installedModuleFiles()
        }
        XCTAssertEqual(try api.resolvedID("ASVs"), "ASVs")
        for id in ["Café", "Cafe\u{301}"] { XCTAssertNil(try api.resolvedID(id)) }
        XCTAssertEqual(calls.withLock { $0.count }, 4)
        try await phone.remove(moduleID: "ASVs", kind: .translation)
        XCTAssertNil(try api.resolvedID("Café"))
        XCTAssertEqual(calls.withLock { $0[LampExactID("Café")] }, 2)
    }

    /// The source guard compares these rows with the façade's declarations,
    /// including both held overloads. Exercise aliases in both directions.
    func testTranslationAccessorMatrix() async throws {
        let store = try UserModulesFixture.empty(in: self)
        try claim(store)
        let phone = store.phone
        for name in ["FIRST", "ESV"] {
            _ = try await phone.conversionLibrary.install(from: compile(name, in: store).outputURL)
        }
        let files = try await phone.library.installedModuleFiles()
        // Installed after the snapshot, so the probe alone sees it.
        _ = try await phone.conversionLibrary.install(from: compile("ASVs", in: store).outputURL)
        let missing = try XCTUnwrap(phone.library.installedDatabaseURL(moduleID: "ESV"))
        try FileManager.default.removeItem(at: missing)
        try await phone.load { files }
        let api = TranslationDatabase(userDb: store, index: StrongsIndex(dbQueue: nil))
        enum Family { case identity, metadata, text, drawing, search, source }
        for id in ["BSBs", "FIRST", "ESVs", "gone", "ASVs"] {
            let bundled = id == "BSBs", readable = id == "FIRST"
            let unavailable = id == "ESVs", absent = id == "gone", unknown = id == "ASVs"
            let known = bundled || readable
            let held = bundled ? "BSB" : unavailable ? "ESV" : id
            let module = TranslationModule(id: id, name: id, abbreviation: id, language: "en")
            func check(_ name: String, _ family: Family, _ answer: () throws -> Bool) {
                let label = "\(name) for \(id)"
                let unresolved = (unknown && family != .drawing && family != .search) ||
                    (unavailable && [.metadata, .text, .source].contains(family))
                do {
                    let correct = try answer()
                    XCTAssertFalse(unresolved || (absent && family == .source), "Expected throw from \(label)")
                    XCTAssertTrue(correct, label)
                } catch LampLibraryError.moduleNotFound {
                    XCTAssertTrue(absent && family == .source, label)
                } catch {
                    XCTAssertTrue(unresolved, label)
                    XCTAssertEqual(error as? PhoneLibrary.ReadError, .unresolved, label)
                }
            }
            check("resolvedID", .identity) { try api.resolvedID(id) == (absent ? nil : held) }
            check("held", .drawing) { api.held(id) == held }
            check("held", .drawing) { api.held([id, id]) == (absent ? [] : [held]) }
            check("reading", .drawing) { api.reading(id) == held }
            check("holds", .drawing) { try api.holds(.kjv) == (api.resolvedID("KJV") != nil) }
            check("mayHold", .drawing) { try api.mayHold(.kjv) == (api.resolvedID("KJV") != nil) }
            check("hiddenTranslationIDs", .drawing) { api.hiddenTranslationIDs(in: id) == (absent ? [] : [held]) }
            check("getTranslation", .metadata) { try api.getTranslation(id: id)?.id == (known ? held : nil) }
            check("isTranslationBundled", .metadata) { try api.isTranslationBundled(id: id) == bundled }
            check("getTranslationBooks", .metadata) { try api.getTranslationBooks(translationId: id).isEmpty == !known }
            check("getTranslationBook", .metadata) {
                try api.getTranslationBook(translationId: id, bookNumber: 1)?.translationId == (known ? held : nil)
            }
            check("getChapterCount", .metadata) { try api.getChapterCount(translationId: id, book: 1) == (bundled ? 50 : readable ? 3 : 0) }
            check("getVerseCount", .metadata) { try api.getVerseCount(translationId: id, book: 1, chapter: 1) == (bundled ? 31 : readable ? 3 : 0) }
            check("getVerseNumbers", .metadata) {
                try api.getVerseNumbers(translationId: id, book: 1, chapter: 1) == (bundled ? Array(1...31) : readable ? [0, 1, 3] : [])
            }
            check("getTotalVerseCount", .metadata) { try (api.getTotalVerseCount(translationId: id) > 0) == known }
            check("getLastVerseRef", .metadata) {
                try api.getLastVerseRef(translationId: id, book: 1, chapter: 1) == (bundled ? ref + 30 : readable ? ref + 2 : 0)
            }
            check("titleVerses", .metadata) { try api.titleVerses(translationId: id).contains(ref - 1) == readable }
            check("verseExists", .metadata) { try api.verseExists(translationId: id, ref: ref) == known }
            check("covers", .drawing) { api.covers(1, translationId: id) == (unknown || unavailable ? nil : known) }
            check("coveredBooks", .drawing) { api.coveredBooks(translationId: id).contains(1) == known }
            check("chapterCounts", .drawing) { api.chapterCounts(translationId: id)[1] == (bundled ? 50 : readable ? 3 : nil) }
            check("holdsWholeBible", .drawing) { api.holdsWholeBible(translationId: id) == bundled }
            let name = bundled ? "Genesis" : readable ? "Beginnings" : nil
            check("ownBookName", .drawing) { api.ownBookName(1, translationId: id) == name }
            check("ownBookNames", .drawing) { api.ownBookNames(translationId: id)[1] == name }
            check("bookName", .drawing) { api.bookName(1, translationId: id) == (name ?? "Genesis") }
            check("tagSources", .drawing) { api.tagSources(of: id).isEmpty == !known }
            check("versification", .drawing) { api.versification(of: module).scheme == (readable ? .original : .english) }

            check("getVerse", .text) { try api.getVerse(translationId: id, ref: ref)?.translationId == (known ? held : nil) }
            check("getVerses", .text) { try api.getVerses(translationIds: [id], ref: ref).keys.sorted() == (known ? [held] : []) }
            check("getChapter", .text) { try api.getChapter(translationId: id, book: 1, chapter: 1).verses.isEmpty == !known }
            check("getChapters", .text) { try api.getChapters(translationId: id, chapters: [(1, 1)]).first?.verses.isEmpty == !known }
            check("getHeadingsForChapter", .text) { try api.getHeadingsForChapter(translationId: id, book: 1, chapter: 1).isEmpty == !known }
            check("getVerseRange", .text) { try api.getVerseRange(translationId: id, startRef: ref, endRef: ref).count == (known ? 1 : 0) }
            check("getVerseRangeStats", .text) { try api.getVerseRangeStats(translationId: id, startRef: ref, endRef: ref).isResolved == known }
            check("getVerseTexts", .text) {
                try api.getVerseTexts(translationId: id, refs: [ref]).keys.sorted() == (known ? [ref] : [])
            }
            check("searchAllTranslations", .search) {
                let page = try api.searchAllTranslations(query: "earth", translationIds: [id], limit: 1)
                return page.results.map(\.translationId) == (known ? [held] : [])
                    && page.unsearched == (unknown || unavailable ? [held] : [])
            }
            check("verseSource", .source) { try api.verseSource(for: id).verseStamp.hasPrefix(bundled ? "bundled:" : "installed:") }
            let key = "H1254"
            check("countStrongsOccurrences", .text) {
                try (api.countStrongsOccurrences(translationId: id, strongsNum: key, bookRange: 1...1) > 0) == known
            }
            check("strongsReferences", .text) {
                try api.strongsReferences(translationId: id, key: key, bookRange: 1...1, limit: 1) == (known ? [ref] : [])
            }
            check("searchVersesByStrongs", .text) {
                try api.searchVersesByStrongs(translationId: id, strongsNum: key, bookRange: 1...1, limit: 1).map(\.ref) == (known ? [ref] : [])
            }
            check("analyzeStrongs", .text) {
                try api.analyzeStrongs(key: key, translationId: id, bookRange: 1...1)?.references.first == (known ? ref : nil)
            }
            check("analyzeStrongsByReadingEveryVerse", .text) {
                try api.analyzeStrongsByReadingEveryVerse(key: key, translationId: id, bookRange: 1...1)?.references.first == (known ? ref : nil)
            }
        }
    }

    func testUnknownAndUnreadableAtEveryDecision() async throws {
        let store = try UserModulesFixture.empty(in: self)
        try claim(store)
        let phone = store.phone
        _ = try await phone.conversionLibrary.install(from: compile("ESV", in: store).outputURL)
        let files = try await phone.library.installedModuleFiles()
        // Installed after the snapshot, so the probe alone sees it.
        _ = try await phone.conversionLibrary.install(from: compile("ASVs", in: store).outputURL)
        let url = try XCTUnwrap(phone.library.installedDatabaseURL(moduleID: "ESV"))
        try Data("broken".utf8).write(to: url, options: .atomic)
        try await phone.load { files }
        let api = TranslationDatabase(userDb: store)
        await MainActor.run {
            for id in ["ASVs", "ESVs"] {
                for position in 0..<3 {
                    var ids = ["gone", "retired", "BSB"]
                    ids[position] = id
                    var calls: [String] = []
                    let fetch = ReaderView.VerseFetch.chapter(translationId: ids[0], book: 1, chapter: 1)
                    let result = fetch.translationAfterChange(preferred: ids[1], defaultID: ids[2]) {
                        calls.append($0)
                        return try api.getTranslation(id: $0)
                    }
                    guard case .reload(nil) = result else { return XCTFail("Switched at \(position) for \(id)") }
                    XCTAssertEqual(calls, Array(ids[...position]))
                }
                let update = ReaderView.sceneTranslationUpdate(restored: id, preferred: "BSB", database: api)
                XCTAssertEqual(update, id == "ASVs" ? nil : "ESV")
                let legacy = LegacyRealmData(
                    planIds: "legacy", planInAppBible: true, planExternalBible: nil, planWpm: 200,
                    planNotification: false, planNotificationHour: 9, planNotificationMinute: 0,
                    readerTranslationId: id, readerCrossReferenceSort: "r", readerFontSize: 19, completedReadingIds: []
                )
                var settings = UserSettings()
                settings.readerTranslationId = "stored"
                RealmMigrator.settingsUpdate(from: legacy, translations: api)(&settings)
                XCTAssertEqual(settings.readerTranslationId, id == "ASVs" ? "ASVs" : "ESV")
                XCTAssertEqual(settings.selectedPlanIds, "legacy")
            }
            func deleting(_ id: String) -> ModuleDeletion { ModuleDeletion(type: .translation, moduleID: id, name: id) }
            XCTAssertFalse(deleting("ASV").wasDefault("ASVs", in: api))
            XCTAssertTrue(deleting("ASVs").wasDefault("ASVs", in: api))
            XCTAssertTrue(deleting("ESV").wasDefault("ESVs", in: api))
            XCTAssertFalse(deleting("Café").wasDefault("Cafe\u{301}", in: api))
            XCTAssertTrue(deleting("ESV").resetsDefault("ESVs", in: api))
        }
    }

    func testReaderWaitsForPublicationAfterImmediateTimeout() async throws {
        let joined = expectation(description: "Text lookup reached the pending listing")
        let store = try UserModulesFixture.empty(in: self, probe: { id in
            if id == "ASVs" { joined.fulfill() }
            return true
        })
        try claim(store)
        let api = TranslationDatabase(userDb: store)
        let phone = store.phone
        _ = try await phone.conversionLibrary.install(from: compile("ASVs", in: store).outputURL)
        let (gate, release) = AsyncStream<Void>.makeStream()
        let entered = expectation(description: "Listing pending")
        let listing = Task {
            do {
                try await phone.load {
                    entered.fulfill()
                    for await _ in gate {}
                    return try await phone.library.installedModuleFiles()
                }
            } catch { XCTFail("Listing failed: \(error)") }
        }
        await fulfillment(of: [entered], timeout: 5)
        let finished = await PhoneLibrary.waitForLaunch(listing) { _ in }
        XCTAssertFalse(finished)
        let fetch = ReaderView.VerseFetch.chapter(translationId: "ASVs", book: 1, chapter: 1)
        let result = Task { await fetch.read(refreshTranslation: false, database: api) }
        await fulfillment(of: [joined], timeout: 5)
        release.finish()
        await listing.value
        guard case let .passage(loaded, missing, _) = await result.value else { return XCTFail("Lost the passage") }
        XCTAssertNil(missing)
        XCTAssertEqual(loaded.verses.map(\.text), ["Title", "Made earth", "Made earth again"])

        // A previously readable ID can disappear between publish and open.
        let url = try XCTUnwrap(phone.library.installedDatabaseURL(moduleID: "ASVs"))
        try FileManager.default.removeItem(at: url)
        XCTAssertThrowsError(try api.getChapter(translationId: "ASVs", book: 1, chapter: 1)) {
            XCTAssertEqual($0 as? PhoneLibrary.ReadError, .unresolved)
        }
        let failed = await fetch.read(refreshTranslation: false, database: api)
        guard case .unavailable = failed else { return XCTFail("A failed read is not an empty chapter") }
        await MainActor.run {
            var state = ReaderView.LoadState()
            guard case .read(_, let first) = state.begin(fetch, navigation: .refresh) else { return XCTFail() }
            XCTAssertTrue(state.finish(.passage(loaded, missingBook: nil, translation: nil), generation: first, translationId: "ASVs"))
            guard case .read(_, let next) = state.begin(fetch, navigation: .refresh) else { return XCTFail() }
            XCTAssertTrue(state.finish(failed, generation: next, translationId: "ASVs"))
            XCTAssertEqual(state.passage(for: "ASVs").verses.map(\.text), loaded.verses.map(\.text))
        }
    }

    func testUnreadableSummaryStillAttemptsText() async throws {
        let store = try UserModulesFixture.empty(in: self)
        try claim(store)
        let phone = store.phone
        _ = try await phone.conversionLibrary.install(from: compile(id, in: store).outputURL)
        let files = try await phone.library.installedModuleFiles()
        let url = try XCTUnwrap(phone.library.installedDatabaseURL(moduleID: id))
        let intact = try Data(contentsOf: url)
        try Data("broken".utf8).write(to: url, options: .atomic)
        try await phone.load { files }
        try intact.write(to: url, options: .atomic)
        let api = TranslationDatabase(userDb: store)
        XCTAssertNil(api.covers(2, translationId: id))
        XCTAssertEqual(try api.getVerse(translationId: id, ref: ref)?.text, "Made earth")
        let fetch = ReaderView.VerseFetch.chapter(translationId: id, book: 2, chapter: 1)
        guard case let .passage(loaded, missing, _) = await fetch.read(refreshTranslation: false, database: api)
        else { return XCTFail("The file is readable") }
        XCTAssertTrue(loaded.verses.isEmpty)
        XCTAssertNil(missing)
        XCTAssertFalse(loaded.translationIsAbsent, "Its file is here")
    }

    func testAnOfferedTranslationNobodyHoldsReadsAsTheDefault() throws {
        let store = try UserModulesFixture.empty(in: self)
        let without = TranslationDatabase(userDb: store, bundledDb: try UserModulesFixture.bundle(["ASV", "BSB"], in: self))
        for id in ["KJV", "KJVs"] {
            XCTAssertEqual(without.reading(id), "BSB")
            XCTAssertEqual(without.held(id), id, "Its marks are still named as its own")
        }
        XCTAssertEqual(without.reading("ASVs"), "ASV")
        XCTAssertEqual(without.reading("ESV"), "ESV", "Only an offered module reads as another")
        let bundled = TranslationDatabase(userDb: store, bundledDb: try UserModulesFixture.bundle(["BSB", "KJV"], in: self))
        XCTAssertEqual(bundled.reading("KJV"), "KJV")
        XCTAssertEqual(bundled.reading("KJVs"), "KJV")
    }

    /// A window on the KJV reads the BSB while none is held, through any
    /// number of launches, and goes back once the KJV is installed.
    func testAWindowOnTheKJVWaitsForItAndReturns() async throws {
        let store = try UserModulesFixture.empty(in: self)
        try claim(store)
        try await store.phone.load()
        let api = TranslationDatabase(
            userDb: store, bundledDb: try UserModulesFixture.bundle(["ASV", "BSB"], in: self), index: StrongsIndex(dbQueue: nil)
        )
        typealias Scene = ReaderView.SceneTranslation
        func scene(_ restored: Scene, preferred: String = "BSB", opening: String? = nil) -> Scene {
            ReaderView.sceneTranslation(restored: restored, preferred: preferred, opening: opening, database: api)
        }
        let waiting = Scene(shown: "BSB", waiting: "KJV")
        XCTAssertEqual(scene(.init(shown: "KJV")), waiting)
        XCTAssertEqual(scene(waiting), waiting, "The next launch")
        XCTAssertEqual(scene(.init(shown: ""), preferred: "KJV"), waiting, "A new window, by the default")
        XCTAssertEqual(scene(waiting, opening: "BSB"), waiting, "A screen opened the reader in the window's translation")
        XCTAssertEqual(scene(waiting, opening: "ASV"), .init(shown: "ASV"), "The reader chose another")
        XCTAssertEqual(scene(.init(shown: "ASV"), opening: "KJV"), .init(shown: "BSB"))
        XCTAssertEqual(scene(.init(shown: "ESV")), .init(shown: "ESV"), "Another absent translation is left as it was")

        let set = HighlightSet(id: "marks", moduleId: "marks", name: "Marks", translationId: "KJV")
        try store.saveModule(Module(id: "marks", type: .highlights, name: "Marks", filePath: "marks.lamp", isEditable: true))
        try store.saveHighlightSet(set)
        try await UserModulesFixture.move([.highlights], in: store)
        let marked = try await store.phone.library.highlightSets(translationID: "KJV").map(\.id)
        XCTAssertEqual(marked, ["marks"])

        try await ModuleSyncManager(database: store)
            .importModuleFromFile(url: compile("KJV", in: store).outputURL, moduleType: .translation)
        api.forgetCoverage()
        XCTAssertEqual(scene(waiting), .init(shown: "KJV"))
        XCTAssertEqual(scene(.init(shown: ""), preferred: "KJV"), .init(shown: "KJV"))
        XCTAssertEqual(api.reading("KJV"), "KJV")
        XCTAssertEqual(try api.getVerse(translationId: "KJV", ref: ref)?.text, "Made earth")
        let still = try await store.phone.library.highlightSets(translationID: "KJV").map(\.id)
        XCTAssertEqual(still, ["marks"])
    }

    /// The reader's own words for it: chosen in Bibles, the BSB is no longer
    /// read in the KJV's place.
    func testChoosingInBiblesEndsTheWait() async throws {
        let store = try UserModulesFixture.empty(in: self)
        let api = TranslationDatabase(
            userDb: store, bundledDb: try UserModulesFixture.bundle(["ASV", "BSB"], in: self), index: StrongsIndex(dbQueue: nil)
        )
        let bibles = try await PhoneBibles.load(database: api, hidden: "")
        await MainActor.run {
            var window = ReaderView.SceneTranslation(shown: "BSB", waiting: "KJV")
            let navigator = AppNavigator()
            navigator.open(.bibles)
            bibles.open(LampExactID("BSB"), at: ref, in: navigator) { window = $0 }
            guard case .passage(let passage) = navigator.path.last else { return XCTFail("Reader did not open") }
            XCTAssertEqual(
                ReaderView.sceneTranslation(restored: window, preferred: "KJV", opening: passage.translationID?.string, database: api),
                .init(shown: "BSB")
            )
        }
    }

    /// A reader open in the BSB when the KJV comes: the same verse, with the
    /// marks made in the KJV, in a chapter and in a plan's reading.
    @MainActor
    func testAnOpenReaderReturnsToItsVerseAndItsMarks() async throws {
        for reading in [false, true] {
            let store = try UserModulesFixture.empty(in: self)
            try claim(store)
            try await store.phone.load()
            let api = TranslationDatabase(
                userDb: store, bundledDb: try UserModulesFixture.bundle(["ASV", "BSB"], in: self), index: StrongsIndex(dbQueue: nil)
            )
            let verse = 1_001_003
            let set = HighlightSet(id: "marks", moduleId: "marks", name: "Marks", translationId: "KJV")
            try store.saveModule(Module(id: "marks", type: .highlights, name: "Marks", filePath: "marks.lamp", isEditable: true))
            try store.saveHighlightSet(set)
            try await UserModulesFixture.move([.highlights], in: store)
            let manager = HighlightManager(database: store)
            try manager.addHighlight(
                ref: verse, startChar: 0, endChar: 4, style: .highlight, color: .yellow,
                to: .init(setId: "marks", translationId: "KJV", since: manager.since)
            )

            var state = ReaderView.LoadState()
            var window = ReaderView.SceneTranslation(shown: "BSB", waiting: "KJV")
            func load(_ fetch: ReaderView.VerseFetch, _ navigation: ReaderView.Navigation) async throws {
                guard case let .read(fetch, generation) = state.begin(fetch, navigation: navigation) else {
                    return XCTFail("Expected a passage read")
                }
                let published = await ReaderView.publish(
                    await fetch.read(refreshTranslation: false, database: api), generation: generation, navigation: navigation,
                    state: Binding(get: { state }, set: { state = $0 }), translationId: window.shown,
                    currentVerseId: verse, highlightManager: manager
                )
                XCTAssertTrue(published)
            }
            func replacement() -> ReaderView.SceneReplacement? {
                ReaderView.sceneReplacement(of: window, preferred: "BSB", state: state, verse: verse, database: api)
            }
            if reading {
                try await load(.planReading(translationId: "BSB", startRef: 1_001_001, endRef: 1_003_002), .plan(scrollToEnd: false))
            } else {
                try await load(.chapter(translationId: "BSB", book: 1, chapter: 1), .chapterOrRange("current", nil))
            }
            XCTAssertEqual(state.passage(for: "BSB").verses.map(\.text), ["Beginning"])
            XCTAssertTrue(manager.getHighlights(for: verse).isEmpty, "Another translation's")
            XCTAssertNil(replacement())

            try await ModuleSyncManager(database: store)
                .importModuleFromFile(url: compile("KJV", in: store).outputURL, moduleType: .translation)
            api.forgetCoverage()
            let returned = try XCTUnwrap(replacement())
            window = returned.scene
            XCTAssertEqual(window, .init(shown: "KJV"))
            let passage = try XCTUnwrap(returned.passage)
            XCTAssertEqual(passage.landing, reading ? .plan(scrollToEnd: false, verse: verse) : .chapterOrRange("history", verse))
            try await load(passage.fetch, passage.landing)
            XCTAssertEqual(state.passage(for: "KJV").verses.first { $0.ref == verse }?.text, "Made earth again")
            XCTAssertEqual(manager.getHighlights(for: verse).map(\.sc), [0])
            XCTAssertEqual(manager.activeSetId, "marks")

            // On its way to another verse, it goes there.
            window = .init(shown: "BSB", waiting: "KJV")
            func landing() -> Int? {
                switch replacement()?.passage?.landing {
                case .plan(_, let verse): verse
                case .chapterOrRange(_, let verse): verse
                default: nil
                }
            }
            state.scrollTargetY = 10
            XCTAssertEqual(landing(), verse, "A scroll that keeps the spoken verse in view")
            state.scroll(to: 1_001_001, at: 10)
            XCTAssertEqual(landing(), 1_001_001)
            state.pendingScrollVerseId = 1_001_002
            XCTAssertEqual(landing(), 1_001_002)
        }
    }

    /// A reader opened from a book, over another in the window, when the KJV
    /// comes and one of them, or the window, takes it up first. Each has marks
    /// of its own, in its own passage.
    @MainActor
    func testEveryReaderInTheWindowReadsTheTranslationThatCame() async throws {
        let store = try UserModulesFixture.empty(in: self)
        try claim(store)
        try await store.phone.load()
        let api = TranslationDatabase(
            userDb: store, bundledDb: try UserModulesFixture.bundle(["ASV", "BSB"], in: self), index: StrongsIndex(dbQueue: nil)
        )
        let verse = 1_001_003, beneath = 1_003_002
        try store.saveModule(Module(id: "marks", type: .highlights, name: "Marks", filePath: "marks.lamp", isEditable: true))
        try store.saveHighlightSet(HighlightSet(id: "marks", moduleId: "marks", name: "Marks", translationId: "KJV"))
        try await UserModulesFixture.move([.highlights], in: store)
        let writes = HighlightWrites(database: store)
        let managers = [HighlightManager(writes: writes), HighlightManager(writes: writes)]
        try managers[0].addHighlight(
            ref: verse, startChar: 0, endChar: 4, style: .highlight, color: .yellow,
            to: .init(setId: "marks", translationId: "KJV", since: writes.since)
        )
        try managers[0].addHighlight(
            ref: beneath, startChar: 0, endChar: 3, style: .highlight, color: .yellow,
            to: .init(setId: "marks", translationId: "KJV", since: writes.since)
        )
        var states = [ReaderView.LoadState(), ReaderView.LoadState()]
        var shown = "BSB"
        func load(_ reader: Int, _ fetch: ReaderView.VerseFetch, _ navigation: ReaderView.Navigation) async throws {
            guard case let .read(fetch, generation) = states[reader].begin(fetch, navigation: navigation) else {
                return XCTFail("Expected a passage read")
            }
            let published = await ReaderView.publish(
                await fetch.read(refreshTranslation: false, database: api), generation: generation, navigation: navigation,
                state: Binding(get: { states[reader] }, set: { states[reader] = $0 }), translationId: shown,
                currentVerseId: verse, highlightManager: managers[reader]
            )
            XCTAssertTrue(published)
        }
        func mismatch(_ reader: Int, onScreen: Int?) -> ReaderView.SceneReplacement? {
            ReaderView.sceneMismatch(shown: shown, state: states[reader], verse: verse, onScreen: onScreen, database: api)
        }
        XCTAssertNil(mismatch(0, onScreen: nil), "Still opening")
        try await load(0, .chapter(translationId: "BSB", book: 1, chapter: 1), .chapterOrRange("current", nil))
        try await load(1, .chapter(translationId: "BSB", book: 1, chapter: 3), .chapterOrRange("current", nil))
        XCTAssertNil(mismatch(0, onScreen: verse))

        try await ModuleSyncManager(database: store)
            .importModuleFromFile(url: compile("KJV", in: store).outputURL, moduleType: .translation)
        api.forgetCoverage()
        shown = "KJV"
        XCTAssertTrue(states[0].passage(for: shown).verses.isEmpty)

        // It isn't in this one's passage, which keeps to its own verse.
        let under = try XCTUnwrap(mismatch(1, onScreen: beneath)?.passage)
        XCTAssertEqual(under.landing, .inPlace(verse: beneath))
        try await load(1, under.fetch, under.landing)
        XCTAssertEqual(states[1].passage(for: shown).verses.map(\.text), ["Water"])
        XCTAssertEqual(managers[1].getHighlights(for: beneath).map(\.sc), [0])
        XCTAssertEqual(managers.map(\.currentTranslationId), ["BSB", "KJV"], "The other still shows what it has")
        XCTAssertNil(mismatch(1, onScreen: beneath))

        // It is in this one's.
        let above = try XCTUnwrap(mismatch(0, onScreen: 1_001_001)?.passage)
        XCTAssertEqual(above.landing, .inPlace(verse: verse))
        try await load(0, above.fetch, above.landing)
        XCTAssertEqual(states[0].passage(for: shown).verses.last?.text, "Made earth again")
        XCTAssertEqual(managers[0].getHighlights(for: verse).map(\.sc), [0])
        XCTAssertNil(mismatch(0, onScreen: verse))

        // Whichever is read last, each has the marks of its own passage.
        try await load(1, under.fetch, under.landing)
        XCTAssertEqual(managers.map { $0.highlightsByVerse.keys.sorted() }, [[verse], [beneath]])

        // Changed again while that is read, it still lands there.
        _ = states[1].begin(under.fetch, navigation: under.landing)
        shown = "ASV"
        XCTAssertEqual(mismatch(1, onScreen: nil)?.passage?.landing, .inPlace(verse: beneath))
        // One whose translation goes doesn't take the other's place either.
        XCTAssertEqual(
            under.fetch.navigationAfterRemoval(to: under.fetch.renamed(to: "BSB"), pending: .refresh, currentVerseId: verse, onScreen: beneath),
            .inPlace(verse: beneath)
        )
        let reading = ReaderView.VerseFetch.planReading(translationId: "BSB", startRef: 1_001_002, endRef: 1_003_002)
        XCTAssertEqual([1_001_001, 1_001_002, 1_002_009, 1_003_002, 1_003_003].map(reading.takesIn), [false, true, true, true, false])
    }

    /// The reader over it has closed, and left the window's place in another
    /// chapter. That one's marks were its own.
    @MainActor
    func testAReaderInFrontAgainTakesItsMarksInTheTranslationThatCame() async throws {
        let store = try UserModulesFixture.empty(in: self)
        try claim(store)
        try await store.phone.load()
        let api = TranslationDatabase(
            userDb: store, bundledDb: try UserModulesFixture.bundle(["ASV", "BSB"], in: self), index: StrongsIndex(dbQueue: nil)
        )
        let left = 1_001_003, shownVerse = 1_003_002
        try store.saveModule(Module(id: "marks", type: .highlights, name: "Marks", filePath: "marks.lamp", isEditable: true))
        try store.saveHighlightSet(HighlightSet(id: "marks", moduleId: "marks", name: "Marks", translationId: "KJV"))
        try await UserModulesFixture.move([.highlights], in: store)
        let manager = HighlightManager(database: store)
        try manager.addHighlight(
            ref: shownVerse, startChar: 0, endChar: 3, style: .highlight, color: .yellow,
            to: .init(setId: "marks", translationId: "KJV", since: manager.since)
        )
        var state = ReaderView.LoadState()
        var window = ReaderView.SceneTranslation(shown: "BSB", waiting: "KJV")
        func load(_ fetch: ReaderView.VerseFetch, _ navigation: ReaderView.Navigation) async throws {
            guard case let .read(fetch, generation) = state.begin(fetch, navigation: navigation) else {
                return XCTFail("Expected a passage read")
            }
            let published = await ReaderView.publish(
                await fetch.read(refreshTranslation: false, database: api), generation: generation, navigation: navigation,
                state: Binding(get: { state }, set: { state = $0 }), translationId: window.shown,
                currentVerseId: left, highlightManager: manager
            )
            XCTAssertTrue(published)
        }
        try await load(.chapter(translationId: "BSB", book: 1, chapter: 3), .chapterOrRange("current", nil))
        let closed = HighlightManager(writes: manager.writes)
        await closed.loadHighlights(forChapters: [.init(book: 1, chapter: 1)], translation: "BSB")

        try await ModuleSyncManager(database: store)
            .importModuleFromFile(url: compile("KJV", in: store).outputURL, moduleType: .translation)
        api.forgetCoverage()
        let returned = try XCTUnwrap(ReaderView.sceneReplacement(
            of: window, preferred: "BSB", state: state, verse: left, onScreen: shownVerse, database: api
        ))
        window = returned.scene
        let passage = try XCTUnwrap(returned.passage)
        XCTAssertEqual(passage.landing, .inPlace(verse: shownVerse))
        try await load(passage.fetch, passage.landing)
        XCTAssertEqual(state.passage(for: "KJV").verses.map(\.text), ["Water"])
        XCTAssertEqual(manager.currentTranslationId, "KJV", "A new mark goes with the text it was made on")
        XCTAssertEqual(manager.activeSetId, "marks")
        XCTAssertEqual(manager.getHighlights(for: shownVerse).map(\.sc), [0])
    }

    /// The window itself, while no reader is open to do it.
    func testAWindowWithNoReaderOpenTakesUpTheKJVThatComes() async throws {
        let store = try UserModulesFixture.empty(in: self)
        try claim(store)
        try await store.phone.load()
        let api = TranslationDatabase(
            userDb: store, bundledDb: try UserModulesFixture.bundle(["ASV", "BSB"], in: self), index: StrongsIndex(dbQueue: nil)
        )
        let waiting = ReaderView.SceneTranslation(shown: "BSB", waiting: "KJV")
        XCTAssertNil(SceneTranslationUpdates.update(.init(shown: ""), database: api), "No reader yet")
        XCTAssertNil(SceneTranslationUpdates.update(.init(shown: "ASV"), database: api), "Not one Lamp offers")
        XCTAssertEqual(SceneTranslationUpdates.update(.init(shown: "KJV"), database: api), waiting)
        XCTAssertEqual(SceneTranslationUpdates.update(waiting, database: api), waiting)

        try await ModuleSyncManager(database: store)
            .importModuleFromFile(url: compile("KJV", in: store).outputURL, moduleType: .translation)
        api.forgetCoverage()
        let come = try XCTUnwrap(SceneTranslationUpdates.update(waiting, database: api))
        XCTAssertEqual(come, .init(shown: "KJV"))
        XCTAssertEqual(SceneTranslationUpdates.update(come, database: api), come)
    }

    /// The KJV comes while no reader is open, downloaded from Today or from
    /// Bibles, and Read then opens it.
    func testAKJVThatComesWithTheReaderClosedOpensInIt() async throws {
        let store = try UserModulesFixture.empty(in: self)
        try claim(store)
        try await store.phone.load()
        let api = TranslationDatabase(
            userDb: store, bundledDb: try UserModulesFixture.bundle(["ASV", "BSB"], in: self), index: StrongsIndex(dbQueue: nil)
        )
        func scene(_ restored: ReaderView.SceneTranslation) -> ReaderView.SceneTranslation {
            ReaderView.sceneTranslation(restored: restored, preferred: "", database: api)
        }
        let closed = scene(.init(shown: "KJVs"))
        XCTAssertEqual(closed.shown, "BSB")
        XCTAssertEqual(scene(closed), closed, "Still waiting")

        try await ModuleSyncManager(database: store)
            .importModuleFromFile(url: compile("KJV", in: store).outputURL, moduleType: .translation)
        api.forgetCoverage()
        let come = scene(closed)
        XCTAssertEqual(come, .init(shown: "KJV"))
        XCTAssertEqual(scene(come), come)
    }

    /// Opens a plan's reading as the reader does, in what it shows, and again
    /// in each translation it is sent to. `marked`: what was marked read, and
    /// in which translation.
    @MainActor
    private func openReading(
        in shown: String, _ api: TranslationDatabase, book: Int = 1, saved: String = "BSB",
        refreshing: Bool = false, state: inout ReaderView.LoadState,
        lookup: (@Sendable (String) throws -> TranslationModule?)? = nil
    ) async throws -> (shown: String, waiting: String, texts: [String], missing: Int?, marked: [String]) {
        var live = state, shown = shown, waiting = "", marked: [String] = [], missing: Int?
        let manager = HighlightManager(database: try UserModulesFixture.empty(in: self))
        let start = book * 1_000_000 + 1_001
        var fetch = ReaderView.VerseFetch.planReading(translationId: shown, startRef: start, endRef: start + 2)
        var opening: String? = live.currentFetch == nil ? "reading" : nil
        for _ in 0..<2 {
            let navigation = ReaderView.Navigation.plan(scrollToEnd: false)
            guard case let .read(_, generation) = live.begin(fetch, navigation: navigation, opening: opening) else {
                XCTFail("Expected a passage read")
                break
            }
            opening = nil
            let result = await fetch.read(refreshTranslation: refreshing, database: api, lookup: lookup, saved: { saved })
            _ = await ReaderView.publish(
                result, generation: generation, navigation: navigation, state: Binding(get: { live }, set: { live = $0 }),
                translationId: shown, currentVerseId: start, highlightManager: manager, markRead: { marked.append("\($0) \(shown)") }
            )
            if case .passage(_, let book, _) = result { missing = book }
            guard case let .removed(fallback, waits, next) = result else { break }
            (shown, waiting, fetch) = (fallback.id, waits, next)
        }
        state = live
        return (shown, waiting, live.passage(for: shown).verses.map(\.text), missing, marked)
    }

    /// A window on a translation of the reader's own, deleted while no
    /// reader is open. A plan's reading is what they open next.
    @MainActor
    func testAReadingOpensInTheDefaultOnceTheWindowsTranslationIsDeleted() async throws {
        for (saved, expected) in [("ASV", "ASV"), ("ESV", "BSB")] {
            let store = try UserModulesFixture.empty(in: self)
            try claim(store)
            try await store.phone.load()
            let api = TranslationDatabase(
                userDb: store, bundledDb: try UserModulesFixture.bundle(["ASV", "BSB"], in: self), index: StrongsIndex(dbQueue: nil)
            )
            let user = UserDatabase(directory: store.documentsURL.appendingPathComponent("UserData"))
            try user.updateSettings { $0.readerTranslationId = saved }
            func opens(_ window: ReaderView.SceneTranslation, asked: String? = nil) -> ReaderView.SceneTranslation {
                ReaderView.openingTranslation(
                    restored: window, preferred: user.getSettings().readerTranslationId, opening: asked, database: api
                )
            }
            try await ModuleSyncManager(database: store)
                .importModuleFromFile(url: compile("ESV", in: store).outputURL, moduleType: .translation)
            api.forgetCoverage()
            let window = ReaderView.SceneTranslation(shown: "ESV")
            XCTAssertEqual(opens(window), window, "It is here")
            var open = ReaderView.LoadState()
            let before = try await openReading(in: "ESV", api, state: &open)
            XCTAssertEqual(before.marked, ["reading ESV"])

            let suite = TemporaryDefaults()
            try await ModuleDeletion(type: .translation, moduleID: "ESV", name: "ESV")
                .perform(in: store, settings: user, defaults: suite.defaults, reads: api, removed: { _ in })
            api.forgetCoverage()
            XCTAssertEqual(opens(window), .init(shown: expected))
            XCTAssertEqual(opens(.init(shown: "BSB"), asked: "ESV"), .init(shown: expected), "Asked for by name")
            XCTAssertEqual(opens(.init(shown: "ASV")), .init(shown: "ASV"), "Another choice is left alone")

            var state = ReaderView.LoadState()
            let read = try await openReading(in: opens(window).shown, api, state: &state)
            XCTAssertEqual(read.texts, ["Beginning"])
            XCTAssertEqual(read.marked, ["reading \(expected)"])
            // Under a reader that is open on it.
            for (choice, shown, waiting) in [(saved, expected, ""), ("KJV", "BSB", "KJV")] {
                var under = open
                let live = try await openReading(in: "ESV", api, saved: choice, refreshing: true, state: &under)
                XCTAssertEqual(live.shown, shown)
                XCTAssertEqual(live.waiting, waiting)
                XCTAssertEqual(live.texts, ["Beginning"])
            }

            try user.updateSettings { $0.readerTranslationId = "KJV" }
            XCTAssertEqual(opens(window), .init(shown: "BSB", waiting: "KJV"), "As a new window opens")
        }
    }

    /// The library is listed only after the reader has opened, and then
    /// shows that the window's translation is gone.
    @MainActor
    func testAReadingWaitsForTheLibraryAndThenOpensInTheDefault() async throws {
        let listed = OSAllocatedUnfairLock(initialState: false)
        let store = try UserModulesFixture.empty(in: self, probe: { _ in !listed.withLock { $0 } })
        try claim(store)
        let api = TranslationDatabase(
            userDb: store, bundledDb: try UserModulesFixture.bundle(["ASV", "BSB"], in: self), index: StrongsIndex(dbQueue: nil)
        )
        for id in ["ESV", "KJV"] {
            XCTAssertEqual(
                ReaderView.openingTranslation(restored: .init(shown: id), preferred: "ASV", database: api), .init(shown: id)
            )
            XCTAssertEqual(
                ReaderView.openingTranslation(restored: .init(shown: ""), preferred: id, database: api), .init(shown: id)
            )
            XCTAssertEqual(UserSettings.readerTranslation(savedAs: id, in: api), id)
        }
        var own = ReaderView.LoadState(), offered = ReaderView.LoadState()
        for (id, early) in [("ESV", try await openReading(in: "ESV", api, state: &own)),
                            ("KJV", try await openReading(in: "KJV", api, state: &offered))] {
            XCTAssertEqual(early.shown, id)
            XCTAssertEqual(early.marked, [], "Nothing could be read")
        }

        listed.withLock { $0 = true }
        try await store.phone.load { [] }
        XCTAssertNil(try api.resolvedID("ESV"))
        for (saved, shown, waiting) in [("ASV", "ASV", ""), ("ESV", "BSB", ""), ("KJV", "BSB", "KJV")] {
            var opening = own
            let late = try await openReading(in: "ESV", api, saved: saved, state: &opening)
            XCTAssertEqual(late.shown, shown)
            XCTAssertEqual(late.waiting, waiting)
            XCTAssertEqual(late.texts, ["Beginning"])
            XCTAssertEqual(late.marked, ["reading \(shown)"])
        }
        // The reader itself moves from one Lamp offers, to go back to it later.
        let waiting = try await openReading(in: "KJV", api, state: &offered)
        XCTAssertEqual(waiting.shown, "KJV")
        XCTAssertEqual(waiting.marked, [])
        let replacement = try XCTUnwrap(ReaderView.sceneReplacement(
            of: .init(shown: "KJV"), preferred: "ASV", state: offered, verse: ref, database: api
        ))
        XCTAssertEqual(replacement.scene, .init(shown: "BSB", waiting: "KJV"))
        let back = try await openReading(in: replacement.scene.shown, api, state: &offered)
        XCTAssertEqual(back.marked, ["reading BSB"])
    }

    /// A sync installs a translation the library was found to lack, and lists
    /// it only once the pass is over. A window's choice of it is kept, and so
    /// is the window's while the default is on its way.
    func testATranslationASyncHasInstalledKeepsItsWindowBeforeItIsListed() async throws {
        for (window, preferred, installed) in [("ESV", "ASV", "ESV"), ("ESV", "BBE", "BBE"), ("ASVs", "BSB", "ASVs")] {
            let store = try UserModulesFixture.empty(in: self)
            try claim(store)
            try await store.phone.load()
            let api = TranslationDatabase(
                userDb: store, bundledDb: try UserModulesFixture.bundle(["ASV", "BSB"], in: self), index: StrongsIndex(dbQueue: nil)
            )
            XCTAssertNil(try api.resolvedID("ESV"))
            XCTAssertNil(try api.resolvedID("BBE"))
            func opens(_ shown: String, asked: String? = nil) -> ReaderView.SceneTranslation {
                ReaderView.openingTranslation(restored: .init(shown: shown), preferred: preferred, opening: asked, database: api)
            }
            // Under another name, it is read while only that one is here.
            XCTAssertEqual(opens("ASVs"), .init(shown: "ASV"))
            XCTAssertEqual(opens("BSB", asked: "ASVs"), .init(shown: "ASV"))
            _ = try await store.phone.conversionLibrary.install(from: compile(installed, in: store).outputURL)
            XCTAssertEqual(opens(window), .init(shown: window), installed)
            try await store.phone.load()
            XCTAssertEqual(opens(window), .init(shown: installed), installed)
        }
    }

    /// The same for one a reader is opened in.
    func testATranslationAskedForIsLookedForAgainBeforeItsOtherNameIsRead() async throws {
        let store = try UserModulesFixture.empty(in: self)
        try claim(store)
        try await store.phone.load()
        let api = TranslationDatabase(
            userDb: store, bundledDb: try UserModulesFixture.bundle(["ASV", "BSB"], in: self), index: StrongsIndex(dbQueue: nil)
        )
        XCTAssertEqual(try api.resolvedID("ASVs"), "ASV")
        _ = try await store.phone.conversionLibrary.install(from: compile("ASVs", in: store).outputURL)
        XCTAssertEqual(
            ReaderView.openingTranslation(restored: .init(shown: "BSB"), preferred: "BSB", opening: "ASVs", database: api),
            .init(shown: "ASVs")
        )
    }

    /// The reading stays the one being opened, and is marked by the first read
    /// after the library lists the translation. That the open reader reads
    /// again then is `testTranslationPublicationRechecksSceneAndCoverage`'s.
    @MainActor
    func testAReadingIsNotMarkedReadWhileItsTranslationIsOnItsWayIn() async throws {
        for refreshing in [false, true] {
            let store = try UserModulesFixture.empty(in: self)
            try claim(store)
            try await store.phone.load()
            let api = TranslationDatabase(
                userDb: store, bundledDb: try UserModulesFixture.bundle(["ASV", "BSB"], in: self), index: StrongsIndex(dbQueue: nil)
            )
            XCTAssertNil(try api.resolvedID("ESV"))
            _ = try await store.phone.conversionLibrary.install(from: compile("ESV", in: store).outputURL)
            var state = ReaderView.LoadState()
            let early = try await openReading(in: "ESV", api, refreshing: refreshing, state: &state)
            XCTAssertEqual(early.shown, "ESV")
            XCTAssertEqual(early.texts, [])
            XCTAssertEqual(early.marked, [])
            XCTAssertEqual(state.reloadNavigation, .plan(scrollToEnd: false), "Still to be read")

            // Told of the listing, the open reader reads again.
            let listed = expectation(forNotification: .translationsDidChange, object: store.phone)
            try await store.phone.load()
            await fulfillment(of: [listed], timeout: 5)
            let later = try await openReading(in: "ESV", api, refreshing: true, state: &state)
            XCTAssertEqual(later.shown, "ESV")
            XCTAssertEqual(later.texts, ["Made earth", "Made earth again"])
            XCTAssertEqual(later.marked, ["reading ESV"])
        }
    }

    /// The translation is found missing, and is installed and listed before it
    /// is looked for again.
    @MainActor
    func testAReadingIsReadAgainWhereItsTranslationHasJustCome() async throws {
        final class Arriving: TranslationDatabase, @unchecked Sendable {
            let reads = OSAllocatedUnfairLock(initialState: 0)
            override func getVerseRange(
                translationId: String, startRef: Int, endRef: Int, tellsAbsence: Bool
            ) throws -> [TranslationVerse] {
                let isHere = reads.withLock { $0 += 1; return $0 > 1 }
                return try super.getVerseRange(
                    translationId: isHere ? translationId : "ESV", startRef: startRef, endRef: endRef, tellsAbsence: tellsAbsence
                )
            }
        }
        let api = Arriving(
            userDb: try UserModulesFixture.empty(in: self),
            bundledDb: try UserModulesFixture.bundle(["ASV", "BSB"], in: self), index: StrongsIndex(dbQueue: nil)
        )
        var state = ReaderView.LoadState()
        let read = try await openReading(in: "ASV", api, state: &state)
        XCTAssertEqual(read.texts, ["Beginning"])
        XCTAssertNil(read.missing)
        XCTAssertEqual(read.marked, ["reading ASV"])
    }

    /// Whether a translation is here is answered by the read that found no
    /// verses, not by a look before or after it: removed in between, it would
    /// be taken for one that lacks the passage, and the reading marked.
    @MainActor
    func testAReadingIsNotMarkedReadWhereItsTranslationGoesAsItIsRead() async throws {
        final class Leaving: TranslationDatabase, @unchecked Sendable {
            override func resolvedID(_ id: String) throws -> String? { id }
        }
        let api = Leaving(
            userDb: try UserModulesFixture.empty(in: self),
            bundledDb: try UserModulesFixture.bundle(["ASV", "BSB"], in: self), index: StrongsIndex(dbQueue: nil)
        )
        let held = try XCTUnwrap(api.getTranslation(id: "ASV"))
        var state = ReaderView.LoadState()
        let gone = try await openReading(in: "ESV", api, state: &state) { _ in held }
        XCTAssertEqual(gone.shown, "ESV")
        XCTAssertEqual(gone.texts, [])
        XCTAssertEqual(gone.marked, [])
        let later = try await openReading(in: "ASV", api, state: &state)
        XCTAssertEqual(later.marked, ["reading ASV"])

        // A chapter's read tells too, and one that is here lacks what it lacks.
        for (id, isGone) in [("ESV", true), ("ASV", false)] {
            for fetch in [ReaderView.VerseFetch.chapter(translationId: id, book: 66, chapter: 30),
                          .planReading(translationId: id, startRef: 66_030_001, endRef: 66_030_002)] {
                let read = try await fetch.run(database: api)
                XCTAssertTrue(read.verses.isEmpty)
                XCTAssertEqual(read.translationIsAbsent, isGone, id)
            }
        }
    }

    /// The default is installed as a day's card is built. Its figures aren't
    /// kept as those of the translation that stood in for it.
    @concurrent func testADaysCardIsBuiltInTheTranslationItIsKeptUnder() async throws {
        final class Arriving: TranslationDatabase, @unchecked Sendable {
            struct State { var isHere = false, asked = 0, counted: [String] = [] }
            let state = OSAllocatedUnfairLock(initialState: State())
            var arrives: () -> Void = {}
            override func resolvedID(_ id: String) throws -> String? {
                guard id == "BBE" else { return try super.resolvedID(id) }
                let (isHere, isFirst) = state.withLock { state in
                    defer { state.isHere = true; state.asked += 1 }
                    return (state.isHere, state.asked == 0)
                }
                if isFirst { arrives() }
                return isHere ? id : nil
            }
            override func getVerseRangeStats(translationId: String, startRef: Int, endRef: Int) throws -> VerseRangeStats {
                state.withLock { $0.counted.append(translationId) }
                return try super.getVerseRangeStats(translationId: "BSB", startRef: startRef, endRef: endRef)
            }
        }
        let api = Arriving(
            userDb: try UserModulesFixture.empty(in: self),
            bundledDb: try UserModulesFixture.bundle(["ASV", "BSB"], in: self), index: StrongsIndex(dbQueue: nil)
        )
        let cache = PlanMetaDataCache()
        api.arrives = { cache.invalidate(translationID: "BBE") }
        let plan = try XCTUnwrap(PlanReads.bundled.getAllPlans().first)
        let date = try XCTUnwrap(Calendar.iso8601.date(from: DateComponents(year: 2026, month: 1, day: 1)))
        var settings = UserSettings()
        settings.readerTranslationId = "BBE"
        let card = cache.metaData(for: plan, date: date, userSettings: settings, translations: api)
        XCTAssertTrue(card.isFullyResolved)
        XCTAssertFalse(card.readingMetaData.isEmpty)
        XCTAssertEqual(Set(api.state.withLock { $0.counted }), ["BSB"])

        settings.readerTranslationId = "BSB"
        XCTAssertFalse(card === cache.metaData(for: plan, date: date, userSettings: settings, translations: api),
                       "Built across a change, so not kept")
        api.state.withLock { $0.counted = [] }
        settings.readerTranslationId = "BBE"
        _ = cache.metaData(for: plan, date: date, userSettings: settings, translations: api)
        XCTAssertEqual(Set(api.state.withLock { $0.counted }), ["BBE"])
    }

    /// Its first lookup by an opening reader can't tell, and the next, after
    /// the library is listed, finds it missing.
    func testAnOfferedTranslationKeepsItsWindowWhereTheFirstLookupCantTell() throws {
        final class Listing: TranslationDatabase {
            override func resolvedID(_ id: String) throws -> String? { throw PhoneLibrary.ReadError.unresolved }
        }
        let api = Listing(
            userDb: try UserModulesFixture.empty(in: self), bundledDb: try UserModulesFixture.bundle(["ASV", "BSB"], in: self)
        )
        XCTAssertNil(try api.getTranslation(id: "KJV"))
        XCTAssertEqual(
            ReaderView.openingTranslation(restored: .init(shown: "KJV"), preferred: "ASV", database: api), .init(shown: "KJV")
        )
    }

    /// The window's translation is gone, and the saved default is here but
    /// can't be read yet.
    @MainActor
    func testAReadingIsNotMarkedReadWhereNoTranslationCouldBeShown() async throws {
        let api = TranslationDatabase(
            userDb: try UserModulesFixture.empty(in: self),
            bundledDb: try UserModulesFixture.bundle(["ASV", "BSB"], in: self), index: StrongsIndex(dbQueue: nil)
        )
        var state = ReaderView.LoadState()
        let gone = try await openReading(in: "ESV", api, state: &state) {
            if $0 != "ESV" { throw PhoneLibrary.ReadError.unresolved }
            return nil
        }
        XCTAssertEqual(gone.shown, "ESV")
        XCTAssertEqual(gone.texts, [])
        XCTAssertEqual(gone.marked, [])
        let later = try await openReading(in: "ASV", api, state: &state)
        XCTAssertEqual(later.marked, ["reading ASV"])

        // One that is here but lacks the book says so, and counts as read.
        var other = ReaderView.LoadState()
        let lacking = try await openReading(in: "ASV", api, book: 40, state: &other)
        XCTAssertEqual(lacking.shown, "ASV")
        XCTAssertEqual(lacking.missing, 40)
        XCTAssertEqual(lacking.marked, ["reading ASV"])
    }

    /// A default Lamp no longer ships, kept from the old app by an upgrade
    /// that couldn't look it up, is read as the app's own and stays saved.
    @concurrent func testADefaultThatIsNotHereIsReadAsTheAppsOwn() async throws {
        let store = try UserModulesFixture.empty(in: self)
        try claim(store)
        try await store.phone.load()
        let api = TranslationDatabase(
            userDb: store, bundledDb: try UserModulesFixture.bundle(["ASV", "BSB"], in: self), index: StrongsIndex(dbQueue: nil)
        )
        func opens() -> ReaderView.SceneTranslation {
            ReaderView.openingTranslation(restored: .init(shown: ""), preferred: "BBE", database: api)
        }
        XCTAssertEqual(opens(), .init(shown: "BSB"))
        for (saved, read) in [("BBE", "BSB"), ("KJV", "BSB"), ("ASVs", "ASV"), ("ASV", "ASV")] {
            XCTAssertEqual(UserSettings.readerTranslation(savedAs: saved, in: api), read)
        }
        var settings = UserSettings()
        settings.readerTranslationId = "BBE"
        let plan = try XCTUnwrap(PlanReads.bundled.getAllPlans().first)
        let date = try XCTUnwrap(Calendar.iso8601.date(from: DateComponents(year: 2026, month: 1, day: 1)))
        let cache = PlanMetaDataCache()
        let card = cache.metaData(for: plan, date: date, userSettings: settings, translations: api)
        XCTAssertFalse(card.readingMetaData.isEmpty)
        XCTAssertTrue(card.isFullyResolved)
        XCTAssertTrue(card === cache.metaData(for: plan, date: date, userSettings: settings, translations: api))
        XCTAssertEqual(ReadingsView.PreviewVerse.read([ref], preferred: "BBE", database: api)[ref]?.excerpt, "Beginning")

        // Installed after all, as by a sync, it is what's read.
        try await ModuleSyncManager(database: store)
            .importModuleFromFile(url: compile("BBE", in: store).outputURL, moduleType: .translation)
        api.forgetCoverage()
        XCTAssertEqual(opens(), .init(shown: "BBE"))
        XCTAssertEqual(UserSettings.readerTranslation(savedAs: "BBE", in: api), "BBE")
        XCTAssertFalse(card === cache.metaData(for: plan, date: date, userSettings: settings, translations: api))
    }

    /// A choice kept while it isn't here is the default still, and a
    /// deletion of it here doesn't change that for the reader's other devices.
    func testTheKJVStaysTheDefaultWhileItIsNotHere() async throws {
        let store = try UserModulesFixture.empty(in: self)
        try claim(store)
        try await store.phone.load()
        let api = TranslationDatabase(
            userDb: store, bundledDb: try UserModulesFixture.bundle(["ASV", "BSB"], in: self), index: StrongsIndex(dbQueue: nil)
        )
        for id in ["KJV", "KJVs"] {
            XCTAssertFalse(TranslationList.isDefault("BSB", stored: id, in: api))
        }
        XCTAssertTrue(TranslationList.isDefault("ASV", stored: "ASVs", in: api))
        XCTAssertEqual(ReadingsView.PreviewVerse.read([ref], preferred: "KJV", database: api)[ref]?.excerpt, "Beginning")

        try await ModuleSyncManager(database: store)
            .importModuleFromFile(url: compile("KJV", in: store).outputURL, moduleType: .translation)
        api.forgetCoverage()
        XCTAssertTrue(TranslationList.isDefault("KJV", stored: "KJVs", in: api))
        let deletion = ModuleDeletion(type: .translation, moduleID: "KJV", name: "KJV")
        let user = UserDatabase(directory: store.documentsURL.appendingPathComponent("UserData"))
        try user.updateSettings { $0.readerTranslationId = "KJV" }
        XCTAssertTrue(deletion.wasDefault("KJV", in: api))
        let suite = TemporaryDefaults()
        try await deletion.perform(in: store, settings: user, defaults: suite.defaults, reads: api, removed: { _ in })
        api.forgetCoverage()
        XCTAssertNil(try api.resolvedID("KJV"))
        XCTAssertEqual(user.getSettings().readerTranslationId, "KJV")
        XCTAssertEqual(api.reading("KJV"), "BSB")
    }

    /// Before the library is listed nothing is known to be missing.
    func testAWindowKeepsWhatItShowsUntilTheLibraryIsListed() async throws {
        let store = try UserModulesFixture.empty(in: self, probe: { _ in true })
        try claim(store)
        let api = TranslationDatabase(userDb: store, bundledDb: try UserModulesFixture.bundle(["ASV", "BSB"], in: self))
        try await store.phone.load {
            let files = try await store.phone.library.installedModuleFiles()
            XCTAssertThrowsError(try api.resolvedID("KJV"))
            XCTAssertTrue(api.mayHold(.kjv))
            XCTAssertEqual(try api.getAllTranslations().map(\.id), ["ASV", "BSB"], "The bundle is listed all the same")
            XCTAssertEqual(api.installedTranslationIDs(), ["ASV", "BSB"])
            for restored in [ReaderView.SceneTranslation(shown: "BSB", waiting: "KJV"), .init(shown: "KJV")] {
                XCTAssertEqual(ReaderView.sceneTranslation(restored: restored, preferred: "BSB", database: api), restored)
            }
            XCTAssertNil(store.phone.installedModuleFiles, "The listing is still held back")
            return files
        }
    }

    #if DEBUG
    func testBundledSummariesReadOncePerProcess() throws {
        let bundle = BundledModuleDatabase.shared
        let modules = try bundle.getAllTranslations()
        XCTAssertFalse(modules.isEmpty)
        let store = try UserModulesFixture.empty(in: self)
        for _ in 0..<2 {
            let api = TranslationDatabase(userDb: store)
            XCTAssertGreaterThan(try api.getTotalVerseCount(translationId: "BSB"), 0)
            XCTAssertTrue(BundledModuleDatabase.shared === bundle)
        }
        for module in modules {
            XCTAssertEqual(bundle.summaryReadCounts[LampExactID(module.id)], 1)
        }
    }
    #endif

    func testBundledSummaryFailuresReportedOnceByCount() throws {
        let store = try UserModulesFixture.empty(in: self)
        let modules = ["first", "good", "last"].map {
            TranslationModule(id: $0, name: $0, abbreviation: $0, language: "en")
        }
        try store.write { try UserModulesFixture.addTranslation("good", in: $0) }
        var reports: [Int] = []
        func load(_ modules: [TranslationModule]) -> [LampExactID: TranslationSummary] {
            BundledModuleDatabase.loadSummaries(modules, reportFailures: { reports.append($0) }) { module in
                try store.read { try TranslationSummary.read(in: $0, moduleID: module.id) }
            }
        }
        XCTAssertEqual(Array(load(modules).keys), [LampExactID("good")])
        XCTAssertEqual(reports, [2])
        XCTAssertEqual(load([modules[1]]).count, 1)
        XCTAssertEqual(reports, [2])
    }

    func testDirectUserReadPropagatesMissingFile() async throws {
        let store = try UserModulesFixture.empty(in: self)
        try claim(store)
        let phone = store.phone
        _ = try await phone.conversionLibrary.install(from: compile(id, in: store).outputURL)
        try await phone.load()
        let url = try XCTUnwrap(phone.library.installedDatabaseURL(moduleID: id))
        try FileManager.default.removeItem(at: url)
        XCTAssertThrowsError(try store.translations.getVerse(translationId: id, ref: ref)) {
            XCTAssertEqual($0 as? LampLibraryError, .moduleNotFound(self.id))
        }
        XCTAssertThrowsError(try TranslationDatabase(userDb: store).getVerse(translationId: id, ref: ref)) {
            XCTAssertEqual($0 as? PhoneLibrary.ReadError, .unresolved)
        }
    }

    func testClaimedReaderKeepsExactIDUntilListingCanResolveIt() async throws {
        let store = try UserModulesFixture.empty(in: self)
        try claim(store)
        let phone = store.phone
        let api = TranslationDatabase(userDb: store, index: StrongsIndex(dbQueue: nil))
        _ = try await phone.conversionLibrary.install(from: compile("ASVs", in: store).outputURL)
        let saved = ["ASVs", "unknown", "BSBs", "ASVs"]
        try await phone.load {
            // Hold publication until both a restored and a new scene have opened.
            try await MainActor.run {
                XCTAssertThrowsError(try api.resolvedID("ASVs"))
                XCTAssertEqual(try api.getTranslation(id: "ASV")?.id, "ASV")
                XCTAssertEqual(api.held("ASVs"), "ASVs")
                XCTAssertEqual(api.held(saved), ["ASVs", "BSB"])
                XCTAssertNil(ReaderView.sceneTranslationUpdate(restored: "ASVs", preferred: "BSB", database: api))
                XCTAssertEqual(ReaderView.sceneTranslationUpdate(restored: "", preferred: "ASVs", database: api), "ASVs")
            }
            return try await phone.library.installedModuleFiles()
        }
        XCTAssertEqual(try api.resolvedID("ASVs"), "ASVs")
        XCTAssertEqual(try api.getTranslation(id: "ASVs")?.name, "Parallel")
        XCTAssertEqual(api.held(saved), ["ASVs", "BSB"])
        await MainActor.run {
            XCTAssertNil(ReaderView.sceneTranslationUpdate(restored: "ASVs", preferred: "BSB", database: api))
        }
        try await phone.remove(moduleID: "ASVs", kind: .translation)
        await MainActor.run {
            XCTAssertEqual(api.held("ASVs"), "ASV")
            XCTAssertEqual(ReaderView.sceneTranslationUpdate(restored: "ASVs", preferred: "BSB", database: api), "ASV")
        }
    }

    func testListingFinishesFirstAndCancelsLaunchTimer() async {
        let (gate, release) = AsyncStream<Void>.makeStream()
        let (timer, stop) = AsyncStream<Void>.makeStream()
        let cancelled = expectation(description: "Launch timer cancelled")
        let listing = Task { for await _ in gate {} }
        let wait = Task {
            await PhoneLibrary.waitForLaunch(listing) { _ in
                await withTaskCancellationHandler {
                    release.finish()
                    for await _ in timer {}
                } onCancel: {
                    cancelled.fulfill()
                }
            }
        }
        await fulfillment(of: [cancelled], timeout: 5)
        stop.finish()
        let finished = await wait.value
        XCTAssertTrue(finished)
    }

    @MainActor
    func testIndexPreparationRepeatsOnlyAfterLateListingFinishes() async {
        let (gate, release) = AsyncStream<Void>.makeStream()
        var published = false
        let listing = Task {
            for await _ in gate {}
            published = true
        }
        var passes: [Bool] = []
        let retry = LibraryOpening.prepareTranslationIndexes(afterTimeout: listing) { passes.append(published) }
        XCTAssertEqual(passes, [false])
        release.finish()
        await retry?.value
        XCTAssertEqual(passes, [false, true])
        XCTAssertNil(LibraryOpening.prepareTranslationIndexes(afterTimeout: nil) { passes.append(published) })
        XCTAssertEqual(passes, [false, true, true])
    }

    func testStalledLaunchStopsHoldingSplashAndStillPublishes() async throws {
        let store = try UserModulesFixture.empty(in: self)
        try await install(store)
        try claim(store)
        let phone = store.phone
        let (gate, release) = AsyncStream<Void>.makeStream()
        let entered = expectation(description: "Listing started")
        let listing = Task {
            do {
                try await phone.load {
                    entered.fulfill()
                    for await _ in gate {}
                    return try await phone.library.installedModuleFiles()
                }
            } catch { XCTFail("Listing failed: \(error)") }
        }
        await fulfillment(of: [entered], timeout: 5)
        let resumed = expectation(description: "Splash released while listing is stalled")
        let wait = Task {
            let finished = await PhoneLibrary.waitForLaunch(listing) { delay in
                XCTAssertEqual(delay, .seconds(1))
            }
            XCTAssertFalse(finished)
            XCTAssertNil(store.translations.catalog.rows[LampExactID("FIRST")])
            resumed.fulfill()
        }
        await fulfillment(of: [resumed], timeout: 5)
        release.finish()
        await listing.value
        await wait.value
        XCTAssertEqual(phone.summary(moduleID: id, kind: .translation)?.module.name, "Parallel")
        XCTAssertEqual(try store.translations.getTranslation(id: id)?.id, id)
        XCTAssertEqual(store.translations.catalog.rows.count, 2)
    }

    func testUnknownCatalogJoinsLaunchAndPublishes() async throws {
        let store = try UserModulesFixture.empty(in: self)
        try await install(store)
        try claim(store)
        let phone = store.phone
        let api = TranslationDatabase(userDb: store, index: StrongsIndex(dbQueue: nil))
        let notices = OSAllocatedUnfairLock(initialState: 0)
        let token = NotificationCenter.default.addObserver(forName: .translationsDidChange, object: phone, queue: nil) { _ in
            guard phone.summary(moduleID: "FIRST", kind: .translation) != nil else { return }
            XCTAssertTrue(Thread.isMainThread)
            notices.withLock { $0 += 1 }
        }
        defer { NotificationCenter.default.removeObserver(token) }
        try await phone.load {
            let files = try await phone.library.installedModuleFiles()
            try await MainActor.run {
                XCTAssertThrowsError(try api.getTranslation(id: "FIRST")) {
                    XCTAssertEqual($0 as? PhoneLibrary.ReadError, .unresolved)
                }
                let bundled = try XCTUnwrap(api.getTranslation(id: "BSB"))
                XCTAssertEqual(DeepLinkManager.linkedTranslation("FIRST", in: api), "FIRST")
                let fetch = ReaderView.VerseFetch.chapter(translationId: "FIRST", book: 1, chapter: 1)
                let change = fetch.translationAfterChange(preferred: "FIRST", defaultID: bundled.id,
                                                          lookup: api.getTranslation(id:))
                guard case .reload(nil) = change else { return XCTFail("Switched before the listing loaded") }
                XCTAssertThrowsError(try api.resolvedID("FIRST"))
                XCTAssertThrowsError(try api.getVerseNumbers(translationId: "FIRST", book: 1, chapter: 1)) {
                    XCTAssertEqual($0 as? PhoneLibrary.ReadError, .unresolved)
                }
                XCTAssertThrowsError(try api.getVerseRangeStats(translationId: "FIRST", startRef: 1, endRef: 2)) {
                    XCTAssertEqual($0 as? PhoneLibrary.ReadError, .unresolved)
                }
            }
            #if DEBUG
            XCTAssertEqual(phone.loadCount, 1)
            #endif
            return files
        }
        await MainActor.run { XCTAssertEqual(notices.withLock { $0 }, 1) }
        XCTAssertEqual(try api.resolvedID(id), id)
    }

    func testConfirmedAbsenceSwitchesReaderAndUsesDefaultForLink() async throws {
        let store = try UserModulesFixture.empty(in: self)
        try claim(store)
        try await store.phone.load()
        let api = TranslationDatabase(userDb: store, index: StrongsIndex(dbQueue: nil))
        try await MainActor.run {
            XCTAssertNil(try api.getTranslation(id: "FIRST"))
            XCTAssertNil(DeepLinkManager.linkedTranslation("FIRST", in: api))
            let bundled = try XCTUnwrap(api.getTranslation(id: "BSB"))
            let fetch = ReaderView.VerseFetch.chapter(translationId: "FIRST", book: 1, chapter: 1)
            let change = fetch.translationAfterChange(preferred: "absent", defaultID: bundled.id,
                                                      lookup: api.getTranslation(id:))
            guard case .switchTo(let next) = change else { return XCTFail("Kept a removed translation") }
            XCTAssertEqual(next.id, bundled.id)
        }
    }

    /// A translation still in the old store, which hasn't moved, is no
    /// translation to the reader, before the library is listed or after.
    func testRowsLeftInTheOldStoreAreNeverRead() async throws {
        let store = try UserModulesFixture.empty(in: self)
        func rows() throws -> [[Row]] {
            try store.read { db in
                try ["translations", "translation_books", "translation_verses", "translation_headings"].map {
                    try Row.fetchAll(db, sql: "SELECT * FROM \($0) ORDER BY rowid")
                }
            }
        }
        try await store.write { db in
            for name in ["FIRST", "ASVs"] { try UserModulesFixture.addTranslation(name, in: db) }
        }
        let before = try rows()
        XCTAssertEqual(before.map(\.count), [2, 2, 2, 2])
        let api = TranslationDatabase(
            userDb: store, bundledDb: try UserModulesFixture.bundle(["ASV", "BSB"], in: self), index: StrongsIndex(dbQueue: nil)
        )
        @Sendable func check(_ context: String) throws {
            XCTAssertEqual(try api.getAllTranslations().map(\.id), ["ASV", "BSB"], context)
            XCTAssertEqual(api.installedTranslationIDs(), ["ASV", "BSB"], context)
            XCTAssertEqual(try store.translations.getAllTranslations().map(\.id), [], context)
            XCTAssertNil(try api.resolvedID("FIRST"), context)
            XCTAssertNil(try api.getTranslation(id: "FIRST"), context)
            XCTAssertNil(try store.translations.getTranslation(id: "FIRST"), context)
            XCTAssertEqual(try api.resolvedID("ASVs"), "ASV", context)
            XCTAssertEqual(api.chapterCounts(translationId: "FIRST"), [:], context)
        }
        try check("Not listed")
        try await store.phone.load()
        XCTAssertFalse(store.isClaimed(.translation))
        try check("Listed")
        try await MainActor.run { try check("On main") }
        XCTAssertNil(try api.getVerse(translationId: "FIRST", ref: ref))
        XCTAssertEqual(try api.getVerse(translationId: "ASVs", ref: ref)?.translationId, "ASV")
        XCTAssertFalse(try api.getVerseRangeStats(translationId: "FIRST", startRef: ref, endRef: ref).isResolved)
        XCTAssertThrowsError(try api.verseSource(for: "FIRST")) {
            XCTAssertEqual($0 as? LampLibraryError, .moduleNotFound("FIRST"))
        }
        XCTAssertThrowsError(try store.translations.getVerse(translationId: "FIRST", ref: ref))
        let found = try api.searchAllTranslations(query: "beginning")
        XCTAssertEqual(Set(found.results.map(\.translationId)), ["ASV", "BSB"])
        XCTAssertEqual(found.unsearched, [])
        XCTAssertEqual(try rows(), before)
    }

    func testFailedRefreshAfterInstallInvalidatesAbsence() async throws {
        let store = try UserModulesFixture.empty(in: self)
        try claim(store)
        let phone = store.phone
        let api = TranslationDatabase(userDb: store, index: StrongsIndex(dbQueue: nil))
        try await phone.load()
        XCTAssertNil(try api.getTranslation(id: id))
        _ = try await phone.conversionLibrary.install(from: compile(id, in: store).outputURL)

        // Fail the real enumeration, then hold the next load open during lookup.
        let modules = phone.library.rootURL.appendingPathComponent("Modules")
        let saved = store.documentsURL.appendingPathComponent("saved")
        try FileManager.default.moveItem(at: modules, to: saved)
        try Data().write(to: modules)
        await phone.refreshAfterChange()
        #if DEBUG
        let failed = phone.loadCount
        for _ in 0..<50 { XCTAssertThrowsError(try store.translations.getTranslation(id: "FIRST")) }
        XCTAssertEqual(phone.loadCount, failed, "The failed enumeration must survive invalidating the listing")
        #endif
        try FileManager.default.removeItem(at: modules)
        try FileManager.default.moveItem(at: saved, to: modules)
        try await phone.load {
            XCTAssertNil(phone.installedModuleFiles)
            XCTAssertThrowsError(try api.getTranslation(id: "FIRST")) {
                XCTAssertEqual($0 as? PhoneLibrary.ReadError, .unresolved)
            }
            return try await phone.library.installedModuleFiles()
        }
        XCTAssertEqual(try api.getTranslation(id: id)?.id, id)
    }

    func testUnavailableSummaryBlocksOnlyItsLookupAndHighlightsButKeepsMigrationChoice() async throws {
        let store = try UserModulesFixture.empty(in: self)
        try await install(store)
        try claim(store)
        try store.write { try store.recordClaim(.highlights, in: $0) }
        let phone = store.phone
        let files = try await phone.library.installedModuleFiles()
        let url = try XCTUnwrap(phone.library.installedDatabaseURL(moduleID: id))
        let intact = try Data(contentsOf: url)
        try Data("broken".utf8).write(to: url, options: .atomic)
        try await phone.load { files }
        XCTAssertEqual(phone.installedModuleFiles?.count, 2)
        XCTAssertNil(phone.summary(moduleID: id, kind: .translation))
        let api = TranslationDatabase(userDb: store, index: StrongsIndex(dbQueue: nil))
        let legacy = LegacyRealmData(
            planIds: "legacy", planInAppBible: true, planExternalBible: nil, planWpm: 200,
            planNotification: false, planNotificationHour: 9, planNotificationMinute: 0,
            readerTranslationId: id, readerCrossReferenceSort: "r", readerFontSize: 19, completedReadingIds: []
        )
        try intact.write(to: url, options: .atomic)
        try await phone.load {
            // Keep the incomplete snapshot fixed until all callers have seen it.
            XCTAssertEqual(api.held("BSBs"), "BSB")
            XCTAssertEqual(api.held(["BSBs", "FIRST"]), ["BSB", "FIRST"])
            XCTAssertThrowsError(try api.getTranslation(id: "FIRST")) {
                XCTAssertEqual($0 as? PhoneLibrary.ReadError, .unresolved)
            }
            XCTAssertEqual(try api.getTranslation(id: "SECOND")?.id, "SECOND")
            XCTAssertNil(try api.getTranslation(id: "absent"))
            XCTAssertEqual(try api.resolvedID("FIRST"), "FIRST")
            var settings = UserSettings()
            settings.readerTranslationId = "SECOND"
            RealmMigrator.settingsUpdate(from: legacy, translations: api)(&settings)
            XCTAssertEqual(settings.readerTranslationId, "FIRST")
            XCTAssertEqual(settings.selectedPlanIds, "legacy")
            let manager = await HighlightManager(database: store)
            do {
                _ = try await manager.createHighlightSet(translationId: "FIRST")
                XCTFail("Created a set from an unavailable translation")
            } catch {
                XCTAssertEqual(error as? PhoneLibrary.ReadError, .unresolved)
                XCTAssertEqual(error.localizedDescription, "Lamp can’t read this translation yet. Please try again in a moment.")
            }
            let sets = try await store.phone.library.highlightSets()
            XCTAssertEqual(sets, [])
            return files
        }
        var settings = UserSettings()
        RealmMigrator.settingsUpdate(from: legacy, translations: api)(&settings)
        XCTAssertEqual(settings.readerTranslationId, id)
    }

    func testFirstReadStartsCatalogWithoutWaiting() async throws {
        let store = try UserModulesFixture.empty(in: self)
        try await install(store)
        try claim(store)
        let api = TranslationDatabase(userDb: store, index: StrongsIndex(dbQueue: nil))
        XCTAssertEqual(api.held(id), id)
        #if DEBUG
        XCTAssertEqual(store.phone.loadCount, 0)
        #endif
        let pending = await MainActor.run { store.translations }
        XCTAssertThrowsError(try pending.getTranslation(id: id))
        XCTAssertNil(pending.catalog.rows[LampExactID(id)])
        #if DEBUG
        XCTAssertEqual(store.phone.loadCount, 1)
        #endif
        _ = try store.phone.installedModules()
        XCTAssertEqual(try api.getTranslation(id: id)?.name, "Parallel")
        XCTAssertEqual(try store.translations.getTranslation(id: id)?.id, id)
        #if DEBUG
        XCTAssertEqual(store.phone.loadCount, 1)
        #endif
    }

    func testUnavailableTranslationDoesNotReloadOnEveryMetadataRead() async throws {
        let store = try UserModulesFixture.empty(in: self)
        try await install(store)
        try claim(store)
        let phone = store.phone
        let files = try await phone.library.installedModuleFiles()
        let url = try XCTUnwrap(phone.library.installedDatabaseURL(moduleID: id))
        let intact = try Data(contentsOf: url)
        let legacy = store.documentsURL.appendingPathComponent("invalid.sqlite")
        try MinimalLayout.shared.write(to: legacy)
        let writer = try DatabaseQueue(path: legacy.path)
        try await writer.write { try $0.execute(sql: "UPDATE translation_verses SET ref = NULL") }
        try writer.close()
        try Data(contentsOf: legacy).write(to: url, options: .atomic)
        try await phone.load { files }
        let api = TranslationDatabase(userDb: store, index: StrongsIndex(dbQueue: nil))
        for _ in 0..<50 {
            XCTAssertThrowsError(try api.getTranslation(id: id))
            XCTAssertEqual(try api.getTranslation(id: "SECOND")?.id, "SECOND")
            XCTAssertThrowsError(try store.translations.getTranslation(id: "FIRST"))
        }
        #if DEBUG
        XCTAssertEqual(phone.loadCount, 1)
        #endif
        try intact.write(to: url, options: .atomic)
        await phone.refreshAfterChange()
        XCTAssertEqual(try api.getTranslation(id: id)?.id, id)
        XCTAssertEqual(try store.translations.getTranslation(id: id)?.id, id)
        #if DEBUG
        XCTAssertEqual(phone.loadCount, 2)
        #endif
    }

    func testIndexPrunesOldSpellingAndLostStrongsFeature() async throws {
        let store = try UserModulesFixture.empty(in: self)
        try await install(store)
        try claim(store)
        try await store.phone.load()
        let api = TranslationDatabase(userDb: store)
        XCTAssertEqual(try api.getTranslation(id: "BSBs")?.id, "BSB")
        XCTAssertEqual(try api.getTranslation(id: id)?.features?.strongs, true)
        let cache = try DatabaseQueue()
        try await cache.write { db in
            try LampStrongsIndex.createTables(in: db)
            for key in ["BSBs", "BSB", "FIRST", "SECOND"] {
                try LampStrongsIndex.finish(translationID: key, fingerprint: "cached", in: db)
            }
        }
        let url = try XCTUnwrap(store.phone.library.installedDatabaseURL(moduleID: id))
        let editor = try DatabaseQueue(path: url.path)
        try await editor.write { try $0.execute(sql: "UPDATE translation_meta SET features_json = NULL") }
        try editor.close()
        try await store.phone.load()
        let updated = try XCTUnwrap(api.getTranslation(id: id))
        XCTAssertNil(updated.features?.strongs)
        _ = try StrongsIndex.translationsToIndex(in: api, readerTranslationId: nil, cache: cache)
        let kept = try await cache.read { db in
            try String.fetchAll(db, sql: "SELECT DISTINCT translation_id FROM strongs_index_translations ORDER BY translation_id")
        }
        XCTAssertEqual(kept, ["BSB", "SECOND"])
    }

    func testIncompleteListingBuildsAvailableIndexesAndKeepsUnknownAndUnreadableIDs() async throws {
        let store = try UserModulesFixture.empty(in: self)
        try await install(store)
        try claim(store)
        _ = try await store.phone.conversionLibrary.install(from: compile("ESV", in: store).outputURL)
        let files = try await store.phone.library.installedModuleFiles()
        _ = try await store.phone.conversionLibrary.install(from: compile("ASVs", in: store).outputURL)
        let esv = try XCTUnwrap(store.phone.library.installedDatabaseURL(moduleID: "ESV"))
        try FileManager.default.removeItem(at: esv)
        let url = try XCTUnwrap(store.phone.library.installedDatabaseURL(moduleID: id))
        let saved = store.documentsURL.appendingPathComponent("saved")
        try FileManager.default.moveItem(at: url, to: saved)
        try await store.phone.load { files }
        try FileManager.default.moveItem(at: saved, to: url)
        let api = TranslationDatabase(userDb: store, index: StrongsIndex(dbQueue: nil))
        let cache = try DatabaseQueue()
        try await cache.write { db in
            try LampStrongsIndex.createTables(in: db)
            for key in ["ASVs", "ESVs", "FIRST", "gone"] {
                try LampStrongsIndex.finish(translationID: key, fingerprint: "cached", in: db)
            }
        }
        func pending() throws -> [String] {
            try StrongsIndex.translationsToIndex(in: api, readerTranslationId: "SECOND", cache: cache).map(\.id)
        }
        func kept(_ key: String) throws -> Bool {
            try cache.read { try LampStrongsIndex.isCurrent(translationID: key, fingerprint: "cached", in: $0) }
        }
        XCTAssertEqual(try api.resolvedID(id), id)
        XCTAssertThrowsError(try api.resolvedID("ASVs"))
        XCTAssertEqual(try api.resolvedID("ESVs"), "ESV")
        XCTAssertThrowsError(try api.getTranslation(id: "ESVs"))
        let ids = try pending()
        XCTAssertEqual(ids.first, "SECOND")
        XCTAssertTrue(ids.contains("BSB"))
        XCTAssertFalse(ids.contains("FIRST"))
        XCTAssertFalse(try kept("gone"))
        XCTAssertTrue(try kept("FIRST"))
        XCTAssertTrue(try kept("ASVs"))
        XCTAssertTrue(try kept("ESVs"), "An unreadable alias cannot justify pruning the old spelling")
        try await store.phone.load { files }
        XCTAssertEqual(try api.resolvedID(id), id)
        XCTAssertTrue(try pending().contains(id))
        XCTAssertFalse(try kept("gone"))
    }

    private func searchFixture() async throws -> (ModuleDatabase, TranslationDatabase) {
        let store = try UserModulesFixture.empty(in: self)
        for name in [id, "SECOND", "EMPTY"] {
            let result = try compile(name, in: store, key: name == "EMPTY" ? "H1254" : "H9999",
                                     word: name == "EMPTY" ? "water" : "earthprobe")
            _ = try await store.phone.conversionLibrary.install(from: result.outputURL)
        }
        try claim(store)
        try await store.phone.load()
        let url = try XCTUnwrap(store.phone.library.installedDatabaseURL(moduleID: id))
        try Data("broken".utf8).write(to: url, options: .atomic)
        return (store, TranslationDatabase(userDb: store, index: StrongsIndex(dbQueue: nil)))
    }

    func testSearchReportsFailedOpenAndLostLocation() async throws {
        let (store, api) = try await searchFixture()
        let files = try XCTUnwrap(store.phone.installedModuleFiles)
        let url = try XCTUnwrap(store.phone.library.installedDatabaseURL(moduleID: id))
        func check() throws {
            let selected = try api.searchAllTranslations(query: "earthprobe", translationIds: [id, "SECOND", "absent"])
            XCTAssertEqual(selected.results.map(\.translationId), ["SECOND", "SECOND"])
            XCTAssertEqual(selected.unsearched, [id])
            let sweep = try api.searchAllTranslations(query: "earthprobe")
            XCTAssertEqual(sweep.results.map(\.translationId), ["SECOND", "SECOND"])
            XCTAssertEqual(sweep.unsearched, [id])
            let direct = try store.translations.searchVerses(query: "earthprobe", translationIds: [id], bookRange: nil, limit: 1)
            XCTAssertEqual(direct.unsearched, [id])
        }
        try check() // Failed open after resolving present.
        try FileManager.default.removeItem(at: url)
        try check() // No file after resolving present.
        try await store.phone.load { files }
        XCTAssertEqual(api.unreadableTranslations(), [id])
        try check() // A failed stat removed the location from the listing.
    }

    func testSearchPropagatesQueryFailureButGatherKeepsOtherTranslations() async throws {
        let (store, api) = try await searchFixture()
        let url = try XCTUnwrap(store.phone.library.installedDatabaseURL(moduleID: "EMPTY"))
        // Still a translation file, but the metadata query can no longer run.
        try DatabaseQueue(path: url.path).inDatabase { db in
            try db.execute(sql: "DROP TABLE IF EXISTS translation_meta; DROP TABLE IF EXISTS translations")
        }
        XCTAssertThrowsError(try api.searchAllTranslations(query: "earthprobe", translationIds: ["EMPTY"])) {
            XCTAssertTrue($0 is GRDB.DatabaseError)
        }
        var filter = ModuleSearchFilter()
        filter.types = [.translation]
        filter.moduleIds = ["EMPTY", "SECOND"]
        filter.preferredTranslationId = "EMPTY"
        let page = try await ModuleSearch(database: store, translationDb: api).searchByKind(query: "earthprobe", filter: filter)
        XCTAssertEqual(page.results.map(\.moduleId), ["SECOND", "SECOND"])
        XCTAssertEqual(page.unsearched, ["EMPTY"])
        XCTAssertNil(page.scripture?.preferred)
    }

    func testSearchWithoutListingReportsLibraryOnce() async throws {
        let store = try UserModulesFixture.empty(in: self, probe: { _ in true })
        try claim(store)
        do {
            try await store.phone.load { throw CocoaError(.fileReadUnknown) }
            XCTFail("Expected failed enumeration")
        } catch {}
        let api = TranslationDatabase(userDb: store)
        XCTAssertEqual(try api.searchAllTranslations(query: "earth", translationIds: [id]).unsearched, ["the library"])
        XCTAssertEqual(try api.searchAllTranslations(query: "earth", limit: 1).unsearched, ["the library"])
        #if DEBUG
        XCTAssertEqual(store.phone.loadCount, 1)
        #endif
    }

    func testBundledSearchDoesNotWaitForPersonalListing() async throws {
        let store = try UserModulesFixture.empty(in: self)
        try claim(store)
        let api = TranslationDatabase(userDb: store)
        let (gate, release) = AsyncStream<Void>.makeStream()
        let entered = expectation(description: "Listing in progress")
        let listing = Task {
            try await store.phone.load {
                entered.fulfill()
                for await _ in gate {}
                return []
            }
        }
        await fulfillment(of: [entered], timeout: 5)
        let answered = expectation(description: "Bundled verses available before the listing")
        let search = Task.detached {
            let result = try api.searchAllTranslations(query: "earth", translationIds: ["BSB"], limit: 1)
            XCTAssertEqual(result.results.first?.translationId, "BSB")
            answered.fulfill()
        }
        await fulfillment(of: [answered], timeout: 5)
        release.finish()
        try await listing.value
        try await search.value
    }

    func testSearchStillThrowsOnMainAndCancellation() async throws {
        let (store, api) = try await searchFixture()
        try await MainActor.run {
            for ids: Set<String>? in [[self.id], ["BSB"], nil] {
                XCTAssertThrowsError(try api.searchAllTranslations(query: "earth", translationIds: ids, limit: 1)) {
                    XCTAssertEqual($0 as? PhoneLibrary.ReadError, .mainThread)
                }
            }
        }
        let cancelled = Task.detached {
            withUnsafeCurrentTask { $0?.cancel() }
            return try store.translations.searchVerses(query: "earth", translationIds: ["SECOND"], bookRange: nil, limit: 1)
        }
        do {
            _ = try await cancelled.value
            XCTFail("Expected cancellation")
        } catch is CancellationError {}
    }

    func testBibleSearchFallsBackForDeletedSubject() async throws {
        let store = try UserModulesFixture.empty(in: self)
        let result = try compile("SECOND", in: store, key: "H9999", word: "earthprobe")
        _ = try await store.phone.conversionLibrary.install(from: result.outputURL)
        try claim(store)
        try await store.phone.load()
        let api = TranslationDatabase(userDb: store, index: StrongsIndex(dbQueue: nil))
        XCTAssertNil(try api.resolvedID("DELETED"))
        for strongs in [false, true] {
            let context = "strongs = \(strongs)"
            do {
                let page = try BibleSearch.run(query: strongs ? "H9999" : "earthprobe", strongs: strongs,
                                               translationId: "DELETED", bookRange: 1...1, shown: 5, database: api)
                XCTAssertEqual(page.scripture?.note(shortName: { $0 }), "None in DELETED", context)
                XCTAssertEqual(page.scripture?.choice.translationID, "SECOND", context)
                XCTAssertEqual(page.total, strongs ? 1 : 2, context)
                XCTAssertEqual(page.results.map(\.id).sorted(), strongs ? [ref] : [ref, ref + 2], context)
                XCTAssertEqual(page.unsearched, [], context)
            } catch {
                XCTFail("\(context) threw \(error)")
            }
        }
    }

    func testBibleSearchRequiresSubjectAndSkipsUnreadCandidate() async throws {
        let (_, api) = try await searchFixture()
        for strongs in [false, true] {
            func search(_ subject: String) throws -> (Int, [SearchResult], SearchScripture?, [String]) {
                try BibleSearch.run(query: strongs ? "H9999" : "earthprobe", strongs: strongs,
                                    translationId: subject, bookRange: 1...1, shown: 5, database: api)
            }
            XCTAssertThrowsError(try search(id), "strongs = \(strongs)")
            let (total, verses, scripture, unsearched) = try search("EMPTY")
            XCTAssertEqual(scripture?.preferred, "EMPTY")
            XCTAssertEqual(scripture?.choice.translationID, "SECOND")
            XCTAssertEqual(total, strongs ? 1 : 2)
            XCTAssertEqual(verses.map(\.id).sorted(), strongs ? [ref] : [ref, ref + 2])
            XCTAssertEqual(unsearched, [id])
        }
    }

    func testBibleSearchPropagatesSecondCountAndVerseFailure() async throws {
        final class FailingRead: TranslationDatabase {
            var failCount = true
            override func countStrongsOccurrences(translationId: String, strongsNum: String,
                                                   bookRange: ClosedRange<Int>?) throws -> Int {
                if failCount && translationId == "SECOND" { throw CocoaError(.fileReadUnknown) }
                return try super.countStrongsOccurrences(translationId: translationId, strongsNum: strongsNum, bookRange: bookRange)
            }
            override func searchVersesByStrongs(translationId: String, strongsNum: String,
                                                 bookRange: ClosedRange<Int>?, limit: Int) throws -> [TranslationSearchResult] {
                throw CocoaError(.fileReadCorruptFile)
            }
        }
        let (store, _) = try await searchFixture()
        let api = FailingRead(userDb: store, index: StrongsIndex(dbQueue: nil))
        for count in [true, false] {
            api.failCount = count
            XCTAssertThrowsError(try BibleSearch.run(query: "H9999", strongs: true, translationId: "EMPTY",
                                                     bookRange: 1...1, shown: 5, database: api)) {
                XCTAssertEqual(($0 as? CocoaError)?.code, count ? .fileReadUnknown : .fileReadCorruptFile)
            }
        }
    }

    func testSearchByKindPreservesCommentaryAndTaggedVerses() async throws {
        let (store, api) = try await searchFixture()
        let search = ModuleSearch(database: store, translationDb: api)
        var filter = ModuleSearchFilter()
        filter.types = [.translation, .commentary]
        filter.moduleIds = [id, "BSB", "SECOND", "tske"]
        filter.preferredTranslationId = id
        let page = try await search.searchByKind(query: "earth", filter: filter)
        XCTAssertTrue(page.results.contains { $0.moduleType == .commentary })
        XCTAssertEqual(try XCTUnwrap(page.scripture).choice.translationID, "BSB")
        XCTAssertNil(page.scripture?.preferred)
        XCTAssertTrue(page.preferredUnsearched)
        XCTAssertEqual(page.unsearched, [id])

        filter.types = [.translation]
        filter.strongsKey = "H9999"
        filter.preferredTranslationId = nil
        filter.moduleIds = [id, "SECOND"]
        let byKey = try await search.searchByKind(query: "", filter: filter)
        XCTAssertEqual(byKey.results.map(\.moduleId), ["SECOND"])
        XCTAssertEqual(byKey.unsearched, [id])

        // No location, so the missing translation never reaches the verses closure.
        let files = try XCTUnwrap(store.phone.installedModuleFiles)
        try FileManager.default.removeItem(at: XCTUnwrap(store.phone.library.installedDatabaseURL(moduleID: id)))
        try await store.phone.load { files }
        let missing = try await search.searchByKind(query: "", filter: filter)
        XCTAssertEqual(missing.unsearched, [id])
        filter.moduleIds = ["SECOND"]
        let filtered = try await search.searchByKind(query: "", filter: filter)
        XCTAssertEqual(filtered.unsearched, [])
    }

    func testSearchByKindReportsUnknownPreferredAndFilteredAlias() async throws {
        let store = try UserModulesFixture.empty(in: self)
        try claim(store)
        let phone = store.phone
        _ = try await phone.conversionLibrary.install(from: compile("ESV", in: store).outputURL)
        let files = try await phone.library.installedModuleFiles()
        _ = try await phone.conversionLibrary.install(from: compile("ASVs", in: store).outputURL)
        try FileManager.default.removeItem(at: XCTUnwrap(phone.library.installedDatabaseURL(moduleID: "ESV")))
        try await phone.load { files }
        let search = ModuleSearch(database: store, translationDb: TranslationDatabase(userDb: store))
        var filter = ModuleSearchFilter()
        filter.types = [.translation]
        for (requested, missed) in [("ESVs", "ESV"), ("ASVs", "ASVs")] {
            filter.moduleIds = [requested, "BSB"]
            filter.preferredTranslationId = requested
            let page = try await search.searchByKind(query: "earth", filter: filter, limit: 2)
            XCTAssertEqual(page.unsearched, [missed])
            XCTAssertTrue(page.preferredUnsearched)
            XCTAssertNil(page.scripture?.preferred)
            XCTAssertFalse(page.results.isEmpty)
        }
    }

    func testStrongSubjectWithRecoveredTextIsNotCountedAsMissing() async throws {
        let store = try UserModulesFixture.empty(in: self)
        try claim(store)
        let phone = store.phone
        _ = try await phone.conversionLibrary.install(from: compile(id, in: store).outputURL)
        let files = try await phone.library.installedModuleFiles()
        let url = try XCTUnwrap(phone.library.installedDatabaseURL(moduleID: id))
        let intact = try Data(contentsOf: url)
        try Data("broken".utf8).write(to: url, options: .atomic)
        try await phone.load { files }
        try intact.write(to: url, options: .atomic)
        let api = TranslationDatabase(userDb: store, index: StrongsIndex(dbQueue: nil))
        XCTAssertEqual(api.unreadableTranslations(), [id])
        let found = try BibleSearch.run(query: "H9999", strongs: true, translationId: id, bookRange: 1...1,
                                        shown: 5, database: api)
        XCTAssertEqual(found.unsearched, [])
    }

    func testHighlightReadFailureKeepsCompletedPreferredSearch() async throws {
        final class FailedHighlightRead: TranslationDatabase {
            override func getVerseTexts(translationId: String, refs: Set<Int>) throws -> [Int: String] {
                throw CocoaError(.fileReadUnknown)
            }
        }
        let (store, _) = try await searchFixture()
        let api = FailedHighlightRead(userDb: store, index: StrongsIndex(dbQueue: nil))
        let set = "marks"
        try store.saveModule(Module(id: set, type: .highlights, name: set, filePath: set + ".lamp", isEditable: true))
        try store.saveHighlightSet(HighlightSet(id: set, moduleId: set, name: set, translationId: "SECOND"))
        try store.saveHighlight(HighlightEntry(setId: set, ref: ref, sc: 0, ec: 4))
        try await UserModulesFixture.move([.highlights], in: store)
        let marks = try await HighlightStore(database: store).searchSource()
        var filter = ModuleSearchFilter()
        filter.types = [.translation, .highlights]
        filter.moduleIds = ["SECOND", "EMPTY", set]
        filter.preferredTranslationId = "SECOND"
        let page = try await ModuleSearch(database: store, translationDb: api).searchByKind(query: "earthprobe", filter: filter, highlights: marks)
        XCTAssertEqual(page.unsearched, ["SECOND"])
        XCTAssertEqual(page.scripture?.preferred, "SECOND")
        XCTAssertFalse(page.preferredUnsearched)
        XCTAssertEqual(SearchHistoryStore.historyCount(page.results.count, preferredUnsearched: page.preferredUnsearched), 2)
    }

    func testSearchHighlightsReportsOnlyTheFailedTranslation() async throws {
        let (store, api) = try await searchFixture()
        for name in [id, "SECOND"] {
            let set = "marks-" + name
            try store.saveModule(Module(id: set, type: .highlights, name: set, filePath: set + ".lamp", isEditable: true))
            try store.saveHighlightSet(HighlightSet(id: set, moduleId: set, name: set, translationId: name))
            try store.saveHighlight(HighlightEntry(setId: set, ref: ref, sc: 0, ec: 4))
        }
        try await UserModulesFixture.move([.highlights], in: store)
        let marks = try await HighlightStore(database: store).searchSource()
        var filter = ModuleSearchFilter()
        filter.types = [.highlights]
        filter.listsHighlights = true
        let page = try await ModuleSearch(database: store, translationDb: api).searchByKind(query: "", filter: filter, highlights: marks)
        XCTAssertEqual(page.unsearched, [id])
        XCTAssertEqual(page.results.compactMap(\.translationId), ["SECOND"])
    }

    func testSearchOmissionCountsTranslationsSeparatelyFromLibrary() {
        XCTAssertEqual(SearchScripture.omission(["the library", "A"], shortName: { $0 }),
                       "Couldn’t search the library and 1 translation")
        XCTAssertEqual(SearchScripture.omission(["A", "B", "the library"], shortName: { $0 }),
                       "Couldn’t search the library and 2 translations")
    }

    func testSearchHistoryNeedsCompletedSubject() {
        let submitted = LampSearchHistory.Entry(query: "earth", kinds: [.translation], translationID: "FIRST")
        XCTAssertTrue(SearchHistoryStore.stillCurrent(submitted, submitted))
        var changed = submitted
        changed.query = "water"
        XCTAssertFalse(SearchHistoryStore.stillCurrent(submitted, changed))
        changed = submitted
        changed.translationID = "SECOND"
        XCTAssertFalse(SearchHistoryStore.stillCurrent(submitted, changed))
        XCTAssertNil(SearchHistoryStore.historyCount(nil))
        XCTAssertNil(SearchHistoryStore.historyCount(0))
        XCTAssertNil(SearchHistoryStore.historyCount(3, preferredUnsearched: true))
        XCTAssertEqual(SearchHistoryStore.historyCount(3), 3)
    }

    @MainActor func testSearchNoteWithAndWithoutUnsearched() throws {
        let scripture = SearchScripture(preferred: nil, choice: LampScriptureChoice(translationID: "B", alsoIn: ["C"]))
        let complete = try XCTUnwrap(scripture.note(shortName: { $0 }))
        let partial = try XCTUnwrap(scripture.note(shortName: { $0 }, unsearched: ["A"]))
        XCTAssertEqual(complete, "Also in C")
        XCTAssertEqual(partial, "Also in C · Couldn’t search A")
        func width(_ note: String) throws -> Int {
            try XCTUnwrap(ImageRenderer(content: Text(note).font(.caption).fixedSize()).cgImage).width
        }
        XCTAssertGreaterThan(try width(partial), try width(complete))
        XCTAssertEqual(SearchScripture.omission(["A", "B"], shortName: { $0 }), "2 translations couldn’t be searched")
        XCTAssertEqual(SearchScripture.omission(["the library"], shortName: { $0 }), "Couldn’t search the library")
        XCTAssertNil(SearchScripture.omission([], shortName: { $0 }))
    }

    func testComparisonRequiresEveryReadForAbsence() async throws {
        let (_, api) = try await searchFixture()
        var comparison = TranslationComparison()
        XCTAssertTrue(comparison.taggedNowhere([]))
        XCTAssertEqual(comparison.renderingNote(othersTagIt: false), "No other installed translation tags this word.")
        let result = Result { try api.analyzeStrongs(key: "H9999", translationId: id, includingVerseText: false) }
        XCTAssertNil(comparison.accept(result, for: id))
        XCTAssertEqual(comparison.unsearched, [id])
        XCTAssertFalse(comparison.taggedNowhere([]))
        XCTAssertEqual(comparison.renderingNote(othersTagIt: false), "Couldn’t search FIRST.")
    }

    func testSearchSharesRoomByNameThenExactID() {
        func hit(_ id: String, _ name: String, _ ref: Int) -> TranslationSearchResult {
            TranslationSearchResult(id: "\(ref)", translationId: id, translationName: name, translationAbbrev: id,
                                    ref: ref, book: 1, chapter: 1, verse: ref, snippet: "", rank: 0)
        }
        let hits = [hit("Café", "B", 1), hit("Café", "B", 2), hit("Cafe\u{301}", "B", 3),
                    hit("Cafe\u{301}", "B", 4), hit("Z", "A", 5)]
        XCTAssertEqual(TranslationDatabase.share(hits, limit: 3).map(\.ref), [5, 3, 1])
    }

    func testMalformedRowsThrow() throws {
        try DatabaseQueue().inDatabase { db in
            try db.execute(sql: """
                CREATE TABLE translations(id, name, abbreviation);
                INSERT INTO translations VALUES ('FIRST', 'First', 'F');
                CREATE TABLE translation_verses(id, translation_id, ref, book, chapter, verse, text, paragraph, annotations_json);
                INSERT INTO translation_verses VALUES (1, 'FIRST', 1001001, 1, 1, 1, NULL, 0, NULL);
                CREATE TABLE translation_headings(id, translation_id, book, chapter, before_verse, level, text);
                INSERT INTO translation_headings VALUES (1, 'FIRST', 1, 1, 1, NULL, 'Opening');
                """)
            XCTAssertThrowsError(try TranslationRows.getVerse(db, translationId: id, ref: ref))
            XCTAssertThrowsError(try TranslationRows.getVerseRange(db, translationId: id, startRef: ref, endRef: ref))
            XCTAssertThrowsError(try TranslationRows.getHeadingsForChapter(db, translationId: id, book: 1, chapter: 1))
            XCTAssertThrowsError(try VerseRangeStats.fetch(db, translationId: id, startRef: ref, endRef: ref))
            XCTAssertThrowsError(try StrongsVerseQuery.verses(in: db, translationId: id, key: "H1254", refs: [ref]))
            try db.execute(sql: "UPDATE translations SET name = NULL")
            XCTAssertThrowsError(try TranslationVerseSearch.results(in: db, query: LampSearchQuery("word"),
                                                                   translationIds: nil, bookRange: nil, limit: 1))
        }
    }
}

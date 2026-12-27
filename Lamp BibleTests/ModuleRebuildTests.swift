import Foundation
import GRDB
import LampCore
import LampModuleKit
import XCTest
@testable import Lamp_Bible

final class ModuleRebuildTests: XCTestCase {
    func testTranslationRoundTrip() async throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: folder) }
        let store = try UserModulesFixture.settled(in: self) { result in
            if result.kind == .translation {
                try LampZlib.decompress(fileAt: result.outputURL, to: folder.appendingPathComponent(result.moduleID))
            }
        }
        // Land a second translation so its row IDs start above one. Two
        // headings at the same verse must keep their original order.
        let json = """
            {"meta":{"schemaVersion":"1.0","type":"translation","id":"SECOND","name":"Second",
             "abbreviation":"SEC","language":"en"},
             "books":[{"number":2,"id":"Exod","name":"Exodus","testament":"OT",
             "chapters":[{"chapter":1,"headings":[{"beforeVerse":1,"level":2,"text":"Opening"},
             {"beforeVerse":1,"level":1,"text":"Names"}],
             "verses":[{"v":1,"content":"Names"},{"v":2,"content":"Families"}]}]}]}
            """
        let second = try LampModuleCompiler().compile(
            data: Data(json.utf8), sourceFilename: "SECOND.json", destinationURL: folder.appendingPathComponent("SECOND.lamp")
        )
        try UserModulesFixture.copy(second, into: store)
        try LampZlib.decompress(fileAt: second.outputURL, to: folder.appendingPathComponent(second.moduleID))
        for (id, word) in [("HEB1", "ברא"), ("SECOND", "Families")] {
            let original = folder.appendingPathComponent(id)
            try await ModuleRebuild.withDatabase(kind: .translation, moduleID: id, from: store.fileURL) { url in
                let queue = try DatabaseQueue(path: url.path)
                try await queue.writeWithoutTransaction { db in
                    try db.execute(sql: "ATTACH DATABASE ? AS original", arguments: [original.path])
                    XCTAssertEqual(try Row.fetchAll(db, sql: "SELECT * FROM main.module_format"),
                                   try Row.fetchAll(db, sql: "SELECT * FROM original.module_format"))
                    for shape in LampModuleCompiledSchema.tables(for: .translation) {
                        let landing = try XCTUnwrap(CompiledModuleLanding.table(shape.table, of: .translation))
                        let compiled = try db.columns(in: shape.table)
                        XCTAssertEqual(compiled.map(\.name), shape.columns)
                        let held = try store.read { try $0.columns(in: landing.destination) }
                        for column in compiled where column.isNotNull {
                            XCTAssertTrue(try XCTUnwrap(held.first { $0.name == column.name }).isNotNull, column.name)
                        }
                        let names = shape.columns.filter { landing.notKept[$0] == nil }.joined(separator: ", ")
                        func rows(_ schema: String) throws -> [Row] {
                            try Row.fetchAll(db, sql: "SELECT \(names) FROM \(schema).\(shape.table) ORDER BY id")
                        }
                        let rebuilt = try rows("main")
                        XCTAssertFalse(rebuilt.isEmpty)
                        XCTAssertEqual(rebuilt, try rows("original"), shape.table)
                        if landing.notKept["id"] != nil {
                            XCTAssertEqual(try Int.fetchAll(db, sql: "SELECT id FROM main.\(shape.table) ORDER BY id"),
                                           Array(1..<(rebuilt.count + 1)))
                        }
                    }
                    XCTAssertEqual(try Int.fetchOne(db, sql: "SELECT COUNT(*) FROM main.verses_fts WHERE verses_fts MATCH ?",
                                                    arguments: [word]), 1)
                }
                try queue.close()
                let installed = try await store.phone.library.installReporting(compiledDatabaseAt: url)
                XCTAssertEqual(installed.module.id, id)
                XCTAssertEqual(installed.module.kind, .translation)
            }
        }
    }

    func testSharedTranslationRebuildUsesBookNumber() async throws {
        let source = try UserModulesFixture.empty(in: self)
        try source.write { db in
            try UserModulesFixture.addTranslation("SHARED", in: db)
            try db.execute(sql: """
                UPDATE translation_books SET id = 'legacy-key', book_number = 2, book_id = 'Exod', name = 'Exodus';
                UPDATE translation_verses SET book = 2, ref = 2001001;
                UPDATE translation_headings SET book = 2;
                """)
        }
        let shared = try UserModulesFixture.sharedTranslation("SHARED", from: source)
        let archive = source.documentsURL.appendingPathComponent("SHARED.lamp")
        try LampZlib.compress(fileAt: shared, to: archive)
        let store = try UserModulesFixture.empty(in: self)
        try await ModuleSyncManager(database: store).importModuleFromFile(url: archive, moduleType: .translation)
        try store.read { db in
            XCTAssertEqual(try String.fetchOne(db, sql: "SELECT id FROM translation_books WHERE book_number = 2"), "legacy-key")
        }
        try await ModuleRebuild.withDatabase(kind: .translation, moduleID: "SHARED", from: store.fileURL) { url in
            let queue = try DatabaseQueue(path: url.path)
            try await queue.read { db in
                XCTAssertEqual(try Int.fetchAll(db, sql: "SELECT id FROM books WHERE book_id = 'Exod'"), [2])
                XCTAssertEqual(try Int.fetchAll(db, sql: "SELECT book FROM verses"), [2])
                XCTAssertEqual(try Int.fetchAll(db, sql: "SELECT book FROM headings"), [2])
            }
        }
    }

    func testCommentaryVolumeAndSeriesRoundTrip() async throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: folder) }
        let store = try UserModulesFixture.settled(in: self) { result in
            guard result.kind == .commentary else { return }
            try LampZlib.decompress(fileAt: result.outputURL, to: folder.appendingPathComponent(result.moduleID))
        }
        for id in ["beginnings", "origins"] {
            let original = folder.appendingPathComponent(id)
            try await ModuleRebuild.withDatabase(kind: .commentary, moduleID: id, from: store.fileURL) { url in
                let queue = try DatabaseQueue(path: url.path)
                try await queue.writeWithoutTransaction { db in
                    try db.execute(sql: "ATTACH DATABASE ? AS original", arguments: [original.path])
                    var weak = Set<String>()
                    for table in ["module_format", "commentary_books", "commentary_units", "commentary_front_matter"]
                        + (id == "origins" ? ["series_meta"] : []) {
                        let rows = try Row.fetchAll(db, sql: "SELECT * FROM main.\(table) ORDER BY rowid")
                        XCTAssertFalse(rows.isEmpty)
                        XCTAssertEqual(rows, try Row.fetchAll(db, sql: "SELECT * FROM original.\(table) ORDER BY rowid"), table)
                        guard table != "module_format" else { continue }
                        let source = table == "series_meta" ? "commentary_series" : table
                        let held = try store.read { try $0.columns(in: source) }
                        for column in try db.columns(in: table) where column.isNotNull {
                            if try !XCTUnwrap(held.first { $0.name == column.name }).isNotNull {
                                weak.insert("\(table).\(column.name)")
                            }
                        }
                    }
                    XCTAssertEqual(weak, ["commentary_units.footnotes_text"])
                    for (table, word) in [("commentary_units", "compare"), ("commentary_front_matter", "places")] {
                        XCTAssertGreaterThan(try Int.fetchOne(db, sql: """
                            SELECT count(*) FROM \(table)_fts WHERE \(table)_fts MATCH ?
                            """, arguments: [word]) ?? 0, 0)
                    }
                }
                try queue.close()
                let installed = try await store.phone.library.installReporting(compiledDatabaseAt: url)
                XCTAssertEqual(installed.module.id, id)
                XCTAssertEqual(installed.module.kind, .commentary)
            }
        }
    }

    func testBookRoundTrip() async throws {
        let original = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: original) }
        let store = try UserModulesFixture.settled(in: self, editableBook: false) { result in
            if result.kind == .book { try LampZlib.decompress(fileAt: result.outputURL, to: original) }
        }
        try await ModuleRebuild.withDatabase(kind: .book, moduleID: "guide", from: store.fileURL) { url in
            let queue = try DatabaseQueue(path: url.path)
            try await queue.writeWithoutTransaction { db in
                try db.execute(sql: "ATTACH DATABASE ? AS original", arguments: [original.path])
                for shape in LampModuleCompiledSchema.tables(for: .book) {
                    let compiled = try db.columns(in: shape.table)
                    let held = try store.read { try $0.columns(in: shape.table) }
                    for column in compiled where column.isNotNull {
                        XCTAssertTrue(try XCTUnwrap(held.first { $0.name == column.name }).isNotNull, column.name)
                    }
                    XCTAssertEqual(compiled.map(\.name), shape.columns)
                }
                for table in ["module_format", "book_modules", "book_sections"] {
                    let rows = try Row.fetchAll(db, sql: "SELECT * FROM main.\(table) ORDER BY rowid")
                    XCTAssertFalse(rows.isEmpty)
                    XCTAssertEqual(rows, try Row.fetchAll(db, sql: "SELECT * FROM original.\(table) ORDER BY rowid"), table)
                }
                XCTAssertEqual(try String.fetchAll(db, sql: "SELECT id FROM main.book_sections ORDER BY rowid"),
                               ["guide:first", "guide:read"])
                XCTAssertEqual(try String.fetchOne(db, sql: "SELECT parent_id FROM main.book_sections WHERE depth = 1"),
                               "guide:first")
                XCTAssertTrue(try XCTUnwrap(String.fetchOne(db, sql: "SELECT media_json FROM main.book_modules")).contains("map.png"))
                XCTAssertEqual(try Int.fetchOne(db, sql: """
                    SELECT COUNT(*) FROM main.book_sections_fts WHERE book_sections_fts MATCH 'connections'
                    """), 1)
            }
            try queue.close()
            let installed = try await store.phone.library.installReporting(compiledDatabaseAt: url)
            XCTAssertEqual(installed.module.id, "guide")
            XCTAssertEqual(installed.module.kind, .book)
        }
    }

    func testDictionaryRoundTrip() async throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: folder) }
        let store = try UserModulesFixture.settled(in: self) { result in
            guard result.kind == .dictionary else { return }
            try LampZlib.decompress(fileAt: result.outputURL, to: folder.appendingPathComponent(result.moduleID))
        }
        let library = LampLibrary(rootURL: folder.appendingPathComponent("Library"), bundledModulesArchiveURL: nil)
        for id in ["roots", "terms"] {
            try await ModuleRebuild.withDatabase(kind: .dictionary, moduleID: id, from: store.fileURL) { url in
                let queue = try DatabaseQueue(path: url.path)
                try await queue.writeWithoutTransaction { db in
                    try db.execute(sql: "ATTACH DATABASE ? AS original", arguments: [folder.appendingPathComponent(id).path])
                    for shape in LampModuleCompiledSchema.tables(for: .dictionary) {
                        let landing = try XCTUnwrap(CompiledModuleLanding.table(shape.table, of: .dictionary))
                        let compiled = try db.columns(in: shape.table)
                        let held = try store.read { try $0.columns(in: landing.destination) }
                        for column in compiled where column.isNotNull {
                            XCTAssertTrue(try XCTUnwrap(held.first { $0.name == column.name }).isNotNull, column.name)
                        }
                        let names = shape.columns.filter { landing.notKept[$0] == nil }.joined(separator: ", ")
                        func rows(_ schema: String) throws -> [Row] {
                            try Row.fetchAll(db, sql: "SELECT \(names) FROM \(schema).\(shape.table) ORDER BY rowid")
                        }
                        XCTAssertEqual(try rows("main"), try rows("original"), shape.table)
                    }
                    XCTAssertEqual(try String.fetchOne(db, sql: "SELECT schema_version FROM main.module_metadata"),
                                   id == "terms" ? "3.1" : "3.0")
                    XCTAssertEqual(try String.fetchOne(db, sql: "SELECT type FROM main.module_metadata"), "dictionary")
                    if id == "terms" {
                        let hits = try LampModuleSearch.dictionaryArticles(
                            in: db, modules: [.init(id: id, name: "Themes", isHeadwordDictionary: true)],
                            query: LampSearchQuery("first"), limit: 5
                        )
                        XCTAssertEqual(hits.map(\.entryKey), ["light"])
                        XCTAssertTrue(try XCTUnwrap(String.fetchOne(db, sql: """
                            SELECT media_json FROM main.dictionary_articles WHERE key = 'light'
                            """)).contains("dawn.png"))
                    }
                }
                try queue.close()
                let installed = try await library.installReporting(compiledDatabaseAt: url)
                XCTAssertEqual(installed.module.id, id)
                XCTAssertEqual(installed.module.kind, .dictionary)
            }
        }
    }

    /// The old store may not have a row's search text yet. The file gets what
    /// the search upkeep would write, and the store is left to the upkeep.
    func testSearchTextNotYetWrittenIsFilledInOnlyInTheFile() async throws {
        let store = try UserModulesFixture.settled(in: self)
        try store.write { db in
            try db.execute(sql: """
                UPDATE commentary_units SET footnotes_text = NULL, footnotes_json =
                    '[{"id":"1","content":{"text":"See Zuntz","annotations":[{"type":"accordance"}]}},{"id":"2","content":"and\\/or"}]';
                UPDATE commentary_units SET footnotes_json = NULL WHERE title = 'The week';
                UPDATE commentary_units SET footnotes_text = 'as it came' WHERE title = 'Egypt';
                UPDATE dictionary_entries SET search_text = NULL, senses_json =
                    '[{"definition":"scarlet and\\/or red","senses":[{"gloss":"thread"}]}]';
                UPDATE dictionary_entries SET search_text = 'as it came', senses_json = '[]'
                    WHERE rowid = (SELECT max(rowid) FROM dictionary_entries);
                """)
        }
        func waiting() throws -> [Int] {
            try store.read { db in
                try ["commentary_units WHERE footnotes_text", "dictionary_entries WHERE search_text"].map {
                    try Int.fetchOne(db, sql: "SELECT count(*) FROM \($0) IS NULL") ?? 0
                }
            }
        }
        let modules: [(ModuleType, String)] = [(.commentary, "beginnings"), (.commentary, "origins"),
                                               (.dictionary, "roots"), (.dictionary, "terms")]
        func files() async throws -> [[String: [Row]]] {
            var files: [[String: [Row]]] = []
            for (kind, id) in modules {
                files.append(try await ModuleRebuild.withDatabase(kind: kind, moduleID: id, from: store.fileURL) { url in
                    let queue = try DatabaseQueue(path: url.path)
                    defer { try? queue.close() }
                    return try await queue.read { db in
                        func found(_ word: String) throws -> Int {
                            try kind == .commentary
                                ? LampModuleSearch.commentary(in: db, modules: [.init(id: id, name: id)],
                                                              query: LampSearchQuery(word), limit: 9).count
                                : LampModuleSearch.dictionaryEntries(in: db, dictionaries: [id],
                                                                     query: LampSearchQuery(word), limit: 9).count
                        }
                        // The index has the notes' words, and not the names in their JSON.
                        if kind == .commentary {
                            XCTAssertGreaterThan(try found("Zuntz"), 0, id)
                            XCTAssertEqual(try found("accordance"), 0, id)
                        }
                        // Two senses' words make no phrase, and a slash is written plain.
                        if id == "roots" {
                            XCTAssertGreaterThan(try found("\"and/or red\""), 0)
                            XCTAssertEqual(try found("\"red thread\""), 0)
                        }
                        let tables = try String.fetchAll(db, sql: """
                            SELECT name FROM sqlite_master WHERE type = 'table' AND sql NOT LIKE 'CREATE VIRTUAL%' ORDER BY name
                            """)
                        return try Dictionary(uniqueKeysWithValues: tables.map {
                            ($0, try Row.fetchAll(db, sql: "SELECT * FROM \($0.quotedDatabaseIdentifier)"))
                        })
                    }
                })
            }
            return files
        }

        let before = try waiting()
        XCTAssertGreaterThan(try XCTUnwrap(before.min()), 0)
        let first = try await files()
        XCTAssertEqual(try waiting(), before)
        XCTAssertTrue(first[2...].contains { $0["dictionary_entries"]?.contains { ($0["search_text"] as String?) == "as it came" } == true })
        XCTAssertTrue(first[1]["commentary_units"]?.contains { ($0["footnotes_text"] as String?) == "as it came" } == true)

        let defaults = TemporaryDefaults()
        await SearchIndexMaintenance.maintain(store, defaults: defaults.defaults).value
        XCTAssertEqual(try waiting(), [0, 0])
        let second = try await files()
        for (index, module) in modules.enumerated() {
            XCTAssertEqual(first[index].keys.sorted(), second[index].keys.sorted(), module.1)
            for (table, rows) in first[index] { XCTAssertEqual(rows, second[index][table], "\(module.1) \(table)") }
        }
    }

    func testDictionaryArticlesWithoutMediaStillRequire31() async throws {
        let store = try UserModulesFixture.settled(in: self)
        try store.write { try $0.execute(sql: "UPDATE dictionary_articles SET media_json = NULL") }
        try await ModuleRebuild.withDatabase(kind: .dictionary, moduleID: "terms", from: store.fileURL) { url in
            let queue = try DatabaseQueue(path: url.path)
            try await queue.read { db in
                XCTAssertEqual(try String.fetchOne(db, sql: "SELECT schema_version FROM module_metadata"), "3.1")
            }
        }
    }

    func testPlanRoundTrip() async throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: folder) }
        let original = folder.appendingPathComponent("original.sqlite")
        let store = try UserModulesFixture.settled(in: self) { result in
            if result.kind == .plan { try LampZlib.decompress(fileAt: result.outputURL, to: original) }
        }
        let library = LampLibrary(rootURL: folder.appendingPathComponent("Library"), bundledModulesArchiveURL: nil)
        try await ModuleRebuild.withDatabase(kind: .plan, moduleID: "start", from: store.fileURL) { url in
            let queue = try DatabaseQueue(path: url.path)
            try await queue.writeWithoutTransaction { db in
                try db.execute(sql: "ATTACH DATABASE ? AS original", arguments: [original.path])
                var nullableOnPhone: Set<String> = []
                for shape in LampModuleCompiledSchema.tables(for: .plan) {
                    let compiled = try db.columns(in: shape.table)
                    XCTAssertEqual(compiled.map(\.name), shape.columns)
                    let held = try store.read { try $0.columns(in: shape.table) }
                    for column in compiled where column.isNotNull {
                        let phone = try XCTUnwrap(held.first { $0.name == column.name })
                        if !phone.isNotNull { nullableOnPhone.insert("\(shape.table).\(column.name)") }
                    }
                    let order = shape.table == "plans" ? "id" : "day"
                    func rows(_ schema: String) throws -> [Row] {
                        try Row.fetchAll(db, sql: "SELECT * FROM \(schema).\(shape.table) ORDER BY \(order)")
                    }
                    XCTAssertEqual(try rows("main"), try rows("original"), shape.table)
                }
                XCTAssertEqual(nullableOnPhone, ["plans.duration", "plan_days.readings_json"])
            }
            try queue.close()
            let installed = try await library.installReporting(compiledDatabaseAt: url)
            XCTAssertEqual(installed.module.id, "start")
            XCTAssertEqual(installed.module.kind, .plan)
        }
    }

    func testQuizRoundTrip() async throws {
        // The fixture compiles both quizzes and lands them through copyCompiled.
        // Save the originals before the fixture removes its build directory.
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: folder) }
        let store = try UserModulesFixture.settled(in: self) { result in
            guard result.kind == .quiz else { return }
            try LampZlib.decompress(fileAt: result.outputURL, to: folder.appendingPathComponent(result.moduleID))
        }
        try addRichQuiz(at: folder.appendingPathComponent("rich"), to: store)
        // data_version is comparable only on the same connection, including in WAL mode.
        let observer = try DatabaseQueue(path: store.fileURL.path)
        func version() throws -> Int {
            try observer.read { try XCTUnwrap(Int.fetchOne($0, sql: "PRAGMA data_version")) }
        }
        let before = try version()
        let library = LampLibrary(rootURL: folder.appendingPathComponent("Library"), bundledModulesArchiveURL: nil)
        for (id, word) in [("practice", "earth"), ("review", "beginning"), ("rich", "light")] {
            let original = folder.appendingPathComponent(id)
            let temporary = try await ModuleRebuild.withDatabase(kind: .quiz, moduleID: id, from: store.fileURL) { url in
                try self.checkQuiz(url, against: original, store: store, id: id, word: word)
                let installed = try await library.installReporting(compiledDatabaseAt: url)
                XCTAssertEqual(installed.module.id, id)
                XCTAssertEqual(installed.module.kind, .quiz)
                return url
            }
            XCTAssertEqual(try version(), before, id)
            XCTAssertEqual(temporary.deletingLastPathComponent().deletingLastPathComponent().standardizedFileURL.path,
                           ModuleRebuild.temporaryRoot.standardizedFileURL.path)
            XCTAssertFalse(FileManager.default.fileExists(atPath: temporary.deletingLastPathComponent().path))
        }
    }

    // The JSON compiler requires a nonempty theme. A compiled file can
    // still hold an empty one, so populate core's schema directly.
    private func addRichQuiz(at url: URL, to store: ModuleDatabase) throws {
        let compiler = LampModuleCompiler()
        try compiler.makeEmptyDatabase(kind: .quiz, moduleID: "rich", at: url)
        let queue = try DatabaseQueue(path: url.path)
        try queue.write { db in
            try db.execute(sql: #"""
                INSERT INTO quiz_modules (id, plan_id, name, questions_per_reading, age_groups_json)
                VALUES ('rich', 'start', 'Creation', 1,
                        '[{"id":"adult","label":"Adult","ageRange":"18+"},{"id":"child","label":"Child","ageRange":"6-9"}]');
                INSERT INTO quiz_questions
                    (quiz_module_id, day, sv, ev, age_group, question_index, question_json, answer_json, theme)
                VALUES
                    ('rich', 2, 1001003, 1001005, 'adult', 0, '"What is אוֹר 🌅?"', '"Light 🌅 אוֹר"', ''),
                    ('rich', 2, 1001003, 1001005, 'child', 0, '"What came first?"', '"Day"', 'creation'),
                    ('rich', 1, 1001001, 1001002, 'adult', 0, '"Who created?"', '"God"', 'creation'),
                    ('rich', 1, 1001001, 1001002, 'child', 0, '"What was dark?"', '"The deep"', 'creation');
                """#)
        }
        try queue.close()
        try compiler.finishDatabase(at: url)
        try store.writeWithoutTransaction { db in
            try db.execute(sql: "ATTACH DATABASE ? AS compiled", arguments: [url.path])
            defer { try? db.execute(sql: "DETACH DATABASE compiled") }
            try db.inTransaction {
                for shape in LampModuleCompiledSchema.tables(for: .quiz) {
                    try ModuleSyncManager.copyCompiled(shape.table, of: .quiz, from: "compiled", order: "id", in: db)
                }
                return .commit
            }
        }
    }

    private func checkQuiz(_ url: URL, against original: URL, store: ModuleDatabase, id: String, word: String) throws {
        let queue = try DatabaseQueue(path: url.path)
        try queue.writeWithoutTransaction { db in
            try db.execute(sql: "ATTACH DATABASE ? AS original", arguments: [original.path])
            var nullableOnPhone: Set<String> = []
            for shape in LampModuleCompiledSchema.tables(for: .quiz) {
                let landing = try XCTUnwrap(CompiledModuleLanding.table(shape.table, of: .quiz))
                let held = try store.read { try $0.columns(in: landing.destination) }
                let compiled = try db.columns(in: shape.table)
                XCTAssertEqual(compiled.map(\.name), shape.columns)
                for column in compiled where column.isNotNull && landing.notKept[column.name] == nil {
                    let phone = try XCTUnwrap(held.first { $0.name == column.name })
                    if !phone.isNotNull { nullableOnPhone.insert("\(shape.table).\(column.name)") }
                }

                let columns = compiled.map(\.name).filter { landing.notKept[$0] == nil }.joined(separator: ", ")
                func rows(_ schema: String) throws -> [Row] {
                    try Row.fetchAll(db, sql: "SELECT \(columns) FROM \(schema).\(shape.table) ORDER BY id")
                }
                XCTAssertEqual(try rows("main"), try rows("original"), "\(id) / \(shape.table)")
            }
            XCTAssertEqual(nullableOnPhone, ["quiz_modules.age_groups_json"])
            let count = try Int.fetchOne(db, sql: "SELECT questions_per_reading FROM main.quiz_modules")
            XCTAssertEqual(count, id == "review" ? nil : 1)
            let ids = try Int.fetchAll(db, sql: "SELECT id FROM main.quiz_questions ORDER BY id")
            XCTAssertEqual(ids, id == "rich" ? [1, 2, 3, 4] : (id == "review" ? [1, 2] : [1]))
            let hits = try ModuleSearch.quizResults(
                in: db, source: "user", query: LampSearchQuery(word), filter: ModuleSearchFilter(), limit: 10
            )
            XCTAssertEqual(hits.map(\.moduleId), [id])
        }
        try queue.close()
    }

    func testQuizWithoutAgeGroupsIsRefused() async throws {
        let store = try UserModulesFixture.settled(in: self)
        try store.write { db in
            try db.execute(sql: "UPDATE quiz_modules SET age_groups_json = NULL WHERE id = 'review'")
        }
        try await assertRefused(store, column: "age_groups_json")
    }

    func testDuplicateQuizQuestionIsRefused() async throws {
        let store = try UserModulesFixture.settled(in: self)
        try store.write { db in
            try db.execute(sql: "UPDATE quiz_questions SET question_index = 0 WHERE quiz_module_id = 'review'")
        }
        try await assertRefused(store, column: "question_index")
    }

    private func assertRefused(_ store: ModuleDatabase, column: String) async throws {
        let files = FileManager.default
        let root = ModuleRebuild.temporaryRoot
        try files.createDirectory(at: root, withIntermediateDirectories: true)
        let before = try files.contentsOfDirectory(atPath: root.path).sorted()
        do {
            try await ModuleRebuild.withDatabase(kind: .quiz, moduleID: "review", from: store.fileURL) { _ in
                XCTFail("Handed off an invalid quiz")
            }
        } catch ModuleRebuild.Failure.notRebuildable(let kind, let id, let reason) {
            XCTAssertEqual(kind, .quiz)
            XCTAssertEqual(id, "review")
            XCTAssertEqual(reason, column)
        }
        XCTAssertEqual(try files.contentsOfDirectory(atPath: root.path).sorted(), before)
    }

    func testMissingHeaderIsRefused() async throws {
        let store = try UserModulesFixture.empty(in: self)
        do {
            try await ModuleRebuild.withDatabase(kind: .quiz, moduleID: "absent", from: store.fileURL) { _ in
                XCTFail("Handed off a database without a header")
            }
        } catch ModuleRebuild.Failure.missingModule("absent") {}
    }

    func testSelectionAndBusyTimeout() async throws {
        let store = try UserModulesFixture.settled(in: self)
        try await ModuleRebuild.withDatabase(kind: .quiz, moduleID: "practice", from: store.fileURL, selecting: [
            "quiz_modules": ["name": "upper(name)"],
            "quiz_questions": ["theme": "CAST((SELECT timeout FROM pragma_busy_timeout) AS TEXT)"]
        ]) { url in
            let queue = try DatabaseQueue(path: url.path)
            try await queue.read { db in
                XCTAssertEqual(try String.fetchOne(db, sql: "SELECT name FROM quiz_modules"), "PRACTICE")
                XCTAssertEqual(try String.fetchOne(db, sql: "SELECT theme FROM quiz_questions"), "5000")
            }
        }
    }

    func testSeriesFlagReachesCompiler() async throws {
        let store = try UserModulesFixture.settled(in: self)
        do {
            try await ModuleRebuild.withDatabase(kind: .quiz, moduleID: "review", from: store.fileURL, asSeries: true) { _ in
                XCTFail("Only commentary can be a series")
            }
        } catch ModuleCompilationError.invalidValue(path: "asSeries", expected: _) {}
    }

    func testCancellationBetweenTablesRollsBackHeader() throws {
        let store = try UserModulesFixture.settled(in: self)
        let url = store.documentsURL.appendingPathComponent("cancel.sqlite")
        try LampModuleCompiler().makeEmptyDatabase(kind: .quiz, moduleID: "review", at: url)
        var checks = 0
        // Reaching the second INSERT would instead throw an SQL error.
        XCTAssertThrowsError(try ModuleRebuild.copy(kind: .quiz, moduleID: "review", from: store.fileURL, to: url,
                                                   selecting: ["quiz_questions": ["theme": "no_such_function()"]]) {
            checks += 1
            if checks == 2 { throw CancellationError() }
        }) { XCTAssertTrue($0 is CancellationError) }
        let queue = try DatabaseQueue(path: url.path)
        try queue.read { db in
            XCTAssertEqual(try Int.fetchOne(db, sql: "SELECT COUNT(*) FROM quiz_modules"), 0)
        }
    }
}

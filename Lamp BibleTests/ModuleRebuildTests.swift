import Foundation
import GRDB
import LampCore
import LampModuleKit
import XCTest
@testable import Lamp_Bible

final class ModuleRebuildTests: XCTestCase {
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
        let library = LampLibrary(rootURL: folder.appendingPathComponent("Library"), bundledModulesArchiveURL: nil)
        for (id, word) in [("practice", "earth"), ("review", "beginning")] {
            let original = folder.appendingPathComponent(id)
            let temporary = try await ModuleRebuild.withDatabase(kind: .quiz, moduleID: id, from: store.fileURL) { url in
                try self.checkQuiz(url, against: original, store: store, id: id, word: word)
                let installed = try await library.installReporting(compiledDatabaseAt: url)
                XCTAssertEqual(installed.module.id, id)
                XCTAssertEqual(installed.module.kind, .quiz)
                return url
            }
            XCTAssertFalse(FileManager.default.fileExists(atPath: temporary.deletingLastPathComponent().path))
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
            XCTAssertEqual(ids, id == "review" ? [1, 2] : [1])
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
        do {
            try await ModuleRebuild.withDatabase(kind: .quiz, moduleID: "review", from: store.fileURL) { _ in
                XCTFail("A quiz missing age groups cannot be rebuilt")
            }
        } catch let error as GRDB.DatabaseError {
            XCTAssertEqual(error.extendedResultCode, .SQLITE_CONSTRAINT_NOTNULL)
            XCTAssertTrue(error.message?.contains("quiz_modules.age_groups_json") == true)
        }
    }
}

import Foundation
import GRDB
import LampCore
import LampModuleKit
import SQLite3
import XCTest
@testable import Lamp_Bible

final class PhoneLibraryTests: XCTestCase {
    private func makeLibrary() throws -> PhoneLibrary {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        addTeardownBlock { try FileManager.default.removeItem(at: folder) }
        return PhoneLibrary(rootURL: folder.appendingPathComponent("Library"), capacity: 2)
    }

    private func install(_ id: String, in phone: PhoneLibrary) async throws {
        let json = """
            {"meta":{"schemaVersion":"1.0","id":"\(id)","type":"plan","name":"Plan \(id)",
              "description":"Genesis","author":"J. Smith","fullDescription":"Read the opening verse.",
              "source":"Study guide","license":"CC0"},
             "days":[{"day":1,"readings":[{"sv":1001001,"ev":1001001}]}]}
            """
        let folder = phone.library.rootURL.deletingLastPathComponent()
        let result = try LampModuleCompiler().compile(
            data: Data(json.utf8), sourceFilename: "\(id).json",
            destinationURL: folder.appendingPathComponent("\(id).lamp")
        )
        _ = try await phone.conversionLibrary.install(from: result.outputURL)
    }

    private func name(_ id: String, in phone: PhoneLibrary) throws -> String? {
        try phone.read(moduleID: id, kind: .plan) { db in
            XCTAssertEqual(sqlite3_db_readonly(db.sqliteConnection, "main"), 1)
            return try String.fetchOne(db, sql: "SELECT name FROM plans WHERE id = ?", arguments: [id])
        }
    }

    func testLoadMissingRoot() async throws {
        let phone = try makeLibrary()
        let root = phone.library.rootURL
        XCTAssertFalse(FileManager.default.fileExists(atPath: root.path))
        try await phone.load()
        XCTAssertTrue(phone.installedModuleFiles.isEmpty)
        let children = try FileManager.default.contentsOfDirectory(atPath: root.path)
        XCTAssertEqual(children.sorted(), ["Databases", "Modules"])
    }

    func testReadCompiledPlan() async throws {
        let phone = try makeLibrary()
        XCTAssertFalse(phone.library === phone.conversionLibrary)
        try await install("start", in: phone)
        try await phone.load()
        XCTAssertEqual(phone.installedModuleFiles.map { $0.module.id }, ["start"])
        XCTAssertEqual(try name("start", in: phone), "Plan start")
        XCTAssertThrowsError(try phone.read(moduleID: "start", kind: .quiz) { _ in XCTFail() })
    }

    #if DEBUG
    @MainActor
    func testDebugGuardRefusesMainThread() {
        XCTAssertFalse(PhoneLibrary.readAllowed)
    }

    func testEvictsLeastRecentlyUsedAndReopens() async throws {
        let phone = try makeLibrary()
        for id in ["first", "second", "third"] { try await install(id, in: phone) }
        try await phone.load()
        for id in ["first", "second", "first", "third"] {
            XCTAssertEqual(try name(id, in: phone), "Plan \(id)")
        }
        XCTAssertEqual(phone.cachedModuleIDs, ["first", "third"])
        XCTAssertEqual(try name("second", in: phone), "Plan second")
        XCTAssertEqual(phone.cachedModuleIDs, ["third", "second"])
    }

    func testRemovalDropsOpenReader() async throws {
        let phone = try makeLibrary()
        try await install("start", in: phone)
        try await phone.load()
        XCTAssertEqual(try name("start", in: phone), "Plan start")
        XCTAssertEqual(phone.cachedModuleIDs, ["start"])
        try await phone.conversionLibrary.remove(moduleID: "start")
        XCTAssertThrowsError(try name("start", in: phone)) {
            XCTAssertEqual($0 as? LampLibraryError, .moduleNotFound("start"))
        }
        XCTAssertTrue(phone.cachedModuleIDs.isEmpty)
        try await phone.load()
        XCTAssertTrue(phone.installedModuleFiles.isEmpty)
        XCTAssertThrowsError(try name("start", in: phone))
    }
    #endif
}

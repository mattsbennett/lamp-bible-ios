import Foundation
import GRDB
import LampCore
import LampModuleKit
import SQLite3
import XCTest
@testable import Lamp_Bible

/// These suites exercise claims on fixtures only. Check disk as well as
/// the in-memory owners so a leaked install cannot hide behind an old listing.
func assertSharedLibraryIsEmpty(file: StaticString = #filePath, line: UInt = #line) {
    let store = ModuleDatabase.shared
    XCTAssertEqual(try store.read { try Int.fetchOne($0, sql: "SELECT COUNT(*) FROM library_claims") },
                   0, file: file, line: line)
    XCTAssertFalse(ModuleType.allCases.contains(where: store.isClaimed), file: file, line: line)
    for name in ["Modules", "Databases"] {
        let folder = PhoneLibrary.shared.library.rootURL.appendingPathComponent(name)
        if FileManager.default.fileExists(atPath: folder.path) {
            XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: folder.path), [], name,
                           file: file, line: line)
        }
    }
}

final class PhoneLibraryTests: XCTestCase {
    private func makeLibrary(isMainThread: @escaping @Sendable () -> Bool = { Thread.isMainThread }) throws -> PhoneLibrary {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        addTeardownBlock { assertSharedLibraryIsEmpty() }
        addTeardownBlock { try FileManager.default.removeItem(at: folder) }
        return PhoneLibrary(rootURL: folder.appendingPathComponent("Library"), capacity: 2, isMainThread: isMainThread)
    }

    private func install(_ id: String, title: String? = nil, in phone: PhoneLibrary) async throws {
        let name = title ?? "Plan \(id)"
        let json = """
            {"meta":{"schemaVersion":"1.0","id":"\(id)","type":"plan","name":"\(name)",
              "description":"Genesis","author":"J. Smith","fullDescription":"Read the opening verse.",
              "source":"Study guide","license":"CC0"},
             "days":[{"day":1,"readings":[{"sv":1001001,"ev":1001001}]}]}
            """
        try await installJSON(json, id: id, in: phone)
    }

    private func installJSON(_ json: String, id: String, in phone: PhoneLibrary) async throws {
        let folder = phone.library.rootURL.deletingLastPathComponent().appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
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

    func testOnlySuccessfulNotesRefreshSupersedesAnOlderLoad() async throws {
        let phone = try makeLibrary()
        let first = try await phone.refreshEditableNotes {
            do {
                try await phone.refreshEditableNotes { throw CocoaError(.fileReadUnknown) }
                XCTFail("Expected the newer listing to fail")
            } catch CocoaError.fileReadUnknown {}
            XCTAssertNil(phone.editableNotes)
            return []
        }
        XCTAssertTrue(first)
        XCTAssertEqual(phone.editableNotes, [])
        let module = try await phone.library.createEditableModule(kind: .notes, name: "Study")
        let stale = try await phone.refreshEditableNotes {
            let unchanged = try await phone.refreshEditableNotes { [] }
            XCTAssertFalse(unchanged)
            return [module]
        }
        XCTAssertFalse(stale)
        XCTAssertEqual(phone.editableNotes, [])
    }

    func testLoadMissingRoot() async throws {
        let phone = try makeLibrary()
        XCTAssertNil(phone.installedModuleFiles)
        let root = phone.library.rootURL
        XCTAssertFalse(FileManager.default.fileExists(atPath: root.path))
        try await phone.load()
        XCTAssertEqual(phone.installedModuleFiles, [])
        let children = try FileManager.default.contentsOfDirectory(atPath: root.path)
        XCTAssertEqual(children.sorted(), ["Databases", "Modules"])
    }

    func testRemoveRefusesSameIDOfAnotherKind() async throws {
        let phone = try makeLibrary()
        try await install("start", in: phone)
        try await phone.load()
        let file = try XCTUnwrap(phone.installedModuleFiles?.first)
        do {
            try await phone.remove(moduleID: "start", kind: .quiz)
            XCTFail("Removed a plan as a quiz")
        } catch LampLibraryError.moduleNotFound("start") {}
        XCTAssertTrue(FileManager.default.fileExists(atPath: file.fileURL.path))
        XCTAssertEqual(try name("start", in: phone), "Plan start")
    }

    func testReadCompiledPlan() async throws {
        let phone = try makeLibrary()
        XCTAssertFalse(phone.library === phone.conversionLibrary)
        try await install("start", in: phone)
        try await phone.load()
        XCTAssertEqual(phone.installedModuleFiles?.map { $0.module.id }, ["start"])
        XCTAssertEqual(try name("start", in: phone), "Plan start")
        XCTAssertThrowsError(try phone.read(moduleID: "start", kind: .quiz) { _ in XCTFail() })
    }

    func testReadRefusesMainThread() async throws {
        let phone = try makeLibrary(isMainThread: { true })
        try await install("start", in: phone)
        try await phone.load()
        XCTAssertThrowsError(try phone.installedModules()) {
            XCTAssertEqual($0 as? PhoneLibrary.ReadError, .mainThread)
        }
        XCTAssertThrowsError(try phone.read(moduleID: "start", kind: .plan) { _ in XCTFail() }) {
            XCTAssertEqual($0 as? PhoneLibrary.ReadError, .mainThread)
        }
        XCTAssertThrowsError(try phone.readForListing(moduleID: "start", kind: .plan, { _ in () }, ifUnavailable: {})) {
            XCTAssertEqual($0 as? PhoneLibrary.ReadError, .mainThread)
        }
    }

    func testInstalledModulesStartsFirstLoad() async throws {
        let phone = try makeLibrary()
        try await install("start", in: phone)
        XCTAssertNil(phone.installedModuleFiles)
        XCTAssertEqual(try phone.installedModules().map { $0.module.id }, ["start"])
        XCTAssertEqual(phone.installedModuleFiles?.map { $0.module.id }, ["start"])
    }

    func testReadStartsFirstLoad() async throws {
        let phone = try makeLibrary()
        try await install("start", in: phone)
        XCTAssertEqual(try name("start", in: phone), "Plan start")
    }

    func testDatabaseURLMatchesCoreInstall() async throws {
        let phone = try makeLibrary()
        try await install("start", in: phone)
        let files = try await phone.library.installedModuleFiles()
        let file = try XCTUnwrap(files.first)
        let databases = phone.library.rootURL.appendingPathComponent("Databases")
        let urls = try FileManager.default.contentsOfDirectory(at: databases, includingPropertiesForKeys: nil)
        let paths = urls.filter { $0.pathExtension == "sqlite" }.map { $0.standardizedFileURL.path }
        XCTAssertEqual(paths, [try XCTUnwrap(phone.library.installedDatabaseURL(moduleID: file.module.id)).standardizedFileURL.path])
    }

    func testLoadOnlyStatsListedFiles() async throws {
        let phone = try makeLibrary()
        try await install("start", in: phone)
        let files = try await phone.library.installedModuleFiles()
        let file = try XCTUnwrap(files.first)
        let database = try XCTUnwrap(phone.library.installedDatabaseURL(moduleID: file.module.id))
        for url in [file.fileURL, database] {
            try FileManager.default.setAttributes([.posixPermissions: 0], ofItemAtPath: url.path)
            XCTAssertThrowsError(try FileHandle(forReadingFrom: url))
        }
        try await phone.load { files }
        XCTAssertEqual(phone.installedModuleFiles, files)
        #if DEBUG
        XCTAssertTrue(phone.cachedModuleIDs.isEmpty)
        #endif
    }

    func testOutsideArchiveIsSkippedAndDatabaseStaysUnderRoot() async throws {
        let phone = try makeLibrary()
        let other = try makeLibrary()
        for library in [phone, other] { try await install("start", in: library) }
        let files = try await other.library.installedModuleFiles()
        let file = try XCTUnwrap(files.first)
        let database = try XCTUnwrap(phone.library.installedDatabaseURL(moduleID: file.module.id))
        XCTAssertEqual(database.deletingLastPathComponent().standardizedFileURL.path,
                       phone.library.rootURL.appendingPathComponent("Databases").standardizedFileURL.path)
        try await phone.load { files }
        XCTAssertEqual(phone.installedModuleFiles, [])
    }

    func testPartialLoadKeepsGoodModule() async throws {
        let phone = try makeLibrary()
        for id in ["bad", "good"] { try await install(id, in: phone) }
        let files = try await phone.library.installedModuleFiles()
        let bad = try XCTUnwrap(files.first { $0.module.id == "bad" })
        try FileManager.default.removeItem(at: try XCTUnwrap(phone.library.installedDatabaseURL(moduleID: bad.module.id)))
        try await phone.load { files }
        XCTAssertEqual(phone.installedModuleFiles?.map { $0.module.id }, ["good"])
        XCTAssertEqual(try name("good", in: phone), "Plan good")
    }

    func testNewerFailureDoesNotSuppressOlderSuccess() async throws {
        let phone = try makeLibrary()
        try await install("start", in: phone)
        try await phone.load {
            let files = try await phone.library.installedModuleFiles()
            do {
                try await phone.load { throw CocoaError(.fileReadNoPermission) }
                XCTFail("The newer load should fail")
            } catch let error as CocoaError {
                XCTAssertEqual(error.code, .fileReadNoPermission)
            }
            return files
        }
        XCTAssertEqual(phone.installedModuleFiles?.map { $0.module.id }, ["start"])
    }

    func testNewerSuccessSupersedesOlderListing() async throws {
        let phone = try makeLibrary()
        try await install("start", in: phone)
        try await phone.load {
            let files = try await phone.library.installedModuleFiles()
            try await phone.load { [] }
            return files
        }
        XCTAssertEqual(phone.installedModuleFiles, [])
    }

    func testReinstallReadsReplacementWithoutReload() async throws {
        let phone = try makeLibrary()
        try await install("start", in: phone)
        try await phone.load()
        XCTAssertEqual(try name("start", in: phone), "Plan start")
        try await install("start", title: "Revised", in: phone)
        XCTAssertEqual(try name("start", in: phone), "Revised")
        XCTAssertEqual(try name("start", in: phone), "Revised")
    }

    func testReplacementOfDifferentKindRefusesStalePlanRead() async throws {
        let phone = try makeLibrary()
        try await install("start", in: phone)
        XCTAssertEqual(try name("start", in: phone), "Plan start")
        let plans = try phone.installedModules()
        try await phone.conversionLibrary.remove(moduleID: "start")
        let quiz = """
            {"meta":{"schemaVersion":"1.0","id":"start","type":"quiz","planId":"P","name":"Quiz",
                     "ageGroups":[{"id":"adult","label":"Adult","ageRange":"18+"}]},
             "days":[{"day":1,"readings":[{"sv":1001001,"ev":1001999,"quizzes":{"adult":[{
               "question":{"text":"Who?"},"answer":"God.","theme":"doctrine","christFocused":false,"references":[1001001]
             }]}}]}]}
            """
        try await installJSON(quiz, id: "start", in: phone)
        XCTAssertThrowsError(try phone.read(moduleID: "start", kind: .plan) { _ in XCTFail() }) {
            XCTAssertEqual($0 as? LampLibraryError, .moduleNotFound("start"))
        }
        // Simulate replacement between fetching the metadata and statting the files.
        try await phone.load { plans }
        XCTAssertEqual(phone.installedModuleFiles, plans)
        XCTAssertThrowsError(try phone.read(moduleID: "start", kind: .plan) { _ in XCTFail() }) {
            XCTAssertEqual($0 as? LampLibraryError, .moduleNotFound("start"))
        }
        try await phone.load()
        try phone.read(moduleID: "start", kind: .quiz) { _ in }
    }

    #if DEBUG
    func testConcurrentReadsShareOneConnectionPerModule() async throws {
        let phone = try makeLibrary()
        for id in ["first", "second"] { try await install(id, in: phone) }
        try await withThrowingTaskGroup(of: Void.self) { group in
            for index in 0..<24 {
                let id = index.isMultiple(of: 2) ? "first" : "second"
                group.addTask {
                    let value = try phone.read(moduleID: id, kind: .plan) { db in
                        try String.fetchOne(db, sql: "SELECT name FROM plans")
                    }
                    XCTAssertEqual(value, "Plan \(id)")
                }
            }
            try await group.waitForAll()
        }
        XCTAssertEqual(phone.openCount, 2)
    }

    func testReloadKeepsOnlySurvivingReaders() async throws {
        let phone = try makeLibrary()
        for id in ["first", "second"] { try await install(id, in: phone) }
        for id in ["first", "second"] { _ = try name(id, in: phone) }
        try await phone.conversionLibrary.remove(moduleID: "second")
        try await phone.load()
        XCTAssertEqual(phone.cachedModuleIDs, ["first"])
        XCTAssertEqual(try name("first", in: phone), "Plan first")
        XCTAssertEqual(phone.openCount, 2)
    }

    func testCannotOpenReplacementDropsReader() async throws {
        let phone = try makeLibrary()
        try await install("start", in: phone)
        _ = try name("start", in: phone)
        let file = try XCTUnwrap(phone.installedModuleFiles?.first)
        let database = try XCTUnwrap(phone.library.installedDatabaseURL(moduleID: file.module.id))
        try FileManager.default.setAttributes([.posixPermissions: 0], ofItemAtPath: database.path)
        XCTAssertThrowsError(try name("start", in: phone)) {
            XCTAssertEqual($0 as? LampLibraryError, .moduleNotFound("start"))
        }
        XCTAssertTrue(phone.cachedModuleIDs.isEmpty)
    }

    func testRemovalDuringOpenDropsReader() async throws {
        let phone = try makeLibrary()
        try await install("start", in: phone)
        _ = try name("start", in: phone)
        let file = try XCTUnwrap(phone.installedModuleFiles?.first)
        try await install("start", title: "Revised", in: phone)
        phone.afterOpen.withLock { hook in
            hook = { try FileManager.default.removeItem(at: file.fileURL) }
        }
        XCTAssertThrowsError(try name("start", in: phone)) {
            XCTAssertEqual($0 as? LampLibraryError, .moduleNotFound("start"))
        }
        XCTAssertTrue(phone.cachedModuleIDs.isEmpty)
    }
    #endif

    func testLogCaseOmitsFilePath() {
        let error = NSError(domain: NSPOSIXErrorDomain, code: Int(ENOENT),
                            userInfo: [NSFilePathErrorKey: "/private/example"])
        XCTAssertEqual(PhoneLibrary.errorCase(error), "POSIX \(ENOENT)")
        XCTAssertEqual(PhoneLibrary.errorCase(LampLibraryError.moduleNotFound("/private/example")),
                       "LampLibraryError.moduleNotFound")
    }

    #if DEBUG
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
        XCTAssertEqual(phone.installedModuleFiles, [])
        XCTAssertThrowsError(try name("start", in: phone))
    }
    #endif
}

import Foundation
import GRDB
import LampCore
import LampModuleKit
import XCTest
@testable import Lamp_Bible

final class PlanReadsTests: XCTestCase {
    private func conversion(_ store: ModuleDatabase) -> LibraryConversion {
        LibraryConversion(database: store, phone: store.phone,
                          support: store.documentsURL.appendingPathComponent("Support"),
                          kinds: [.plan], availableBytes: { _ in .max })
    }

    private func convert(_ store: ModuleDatabase, fetching server: LibraryServer? = nil) async throws {
        let job = conversion(store)
        if let server {
            let bundle = await server.file(LampSyncSettingsStore.path)
            let manifest = try LampSyncSettingsBundle.decode(XCTUnwrap(bundle).data).manifest
            await job.run(.init(source: UserModulesFixture.source, storage: LibraryServerStorage(server: server),
                                manifest: manifest))
            let paths = await server.fetches
            XCTAssertEqual(paths, ["Plans/start.lamp"])
        } else {
            await job.run(nil)
        }
        XCTAssertTrue(store.isClaimed(.plan))
        try store.write { try $0.execute(sql: "DELETE FROM plan_days; DELETE FROM plans") }
    }

    private func answers(_ store: ModuleDatabase) throws -> [Data] {
        let reads = store.plans
        let encoder = JSONEncoder()
        encoder.outputFormatting = .sortedKeys
        let plans = try reads.getAllPlans()
        XCTAssertEqual(plans.map(\.id), ["start"])
        let plan = try XCTUnwrap(reads.getPlan(id: "start"))
        XCTAssertEqual(plan.name, "Beginnings")
        let day = try XCTUnwrap(reads.getPlanDay(planId: "start", day: 1))
        XCTAssertEqual(day.readings.first?.sv, 1_001_001)
        XCTAssertNil(try reads.getPlanDay(planId: "start", day: 2))
        XCTAssertNil(try reads.getPlan(id: "missing"))
        XCTAssertNil(try reads.getPlanDay(planId: "missing", day: 1))
        let files = try reads.installedPlanFiles()
        XCTAssertEqual(files.map { $0.filePath }, ["start.lamp"])
        // The hash isn't carried into the library (the parity test's one exception).
        if store.isClaimed(.plan) { XCTAssertNil(files.first?.fileHash) }
        let search = ModuleSearch(database: store)
        let filter = ModuleSearchFilter(types: [.plan], moduleIds: ["start"])
        let hits = try search.search(query: "Genesis", filter: filter)
        XCTAssertEqual(hits.map(\.moduleId), ["start"])
        XCTAssertEqual(hits.map(\.moduleName), ["J. Smith"])
        return try [encoder.encode(plans), encoder.encode(plan), encoder.encode(day),
                    encoder.encode(files.map { [$0.id, $0.filePath] }),
                    encoder.encode(hits.map { [$0.id, $0.moduleId, $0.moduleName, $0.title, $0.snippet] })]
    }

    func testEveryReadAfterFetchAndRebuild() async throws {
        for fetch in [true, false] {
            let (store, server, _) = try await UserModulesFixture.agreed(in: self)
            let before = try answers(store)
            try await convert(store, fetching: fetch ? server : nil)
            XCTAssertEqual(try answers(store), before)
        }
    }

    func testTiesAndVanishedFileInListAndSearch() async throws {
        let store = try UserModulesFixture.settled(in: self)
        try store.write { db in
            try db.execute(sql: """
                INSERT INTO plans (id, name, author, duration, file_path)
                VALUES ('alpha', 'Beginnings', 'Other', 1, 'alpha.lamp');
                INSERT INTO plan_days SELECT 'alpha', day, readings_json FROM plan_days WHERE plan_id = 'start';
                """)
        }
        let search = ModuleSearch(database: store)
        let filter = ModuleSearchFilter(types: [.plan], moduleIds: ["start", "alpha"])
        func check() throws {
            XCTAssertEqual(try store.plans.getAllPlans().map(\.id), ["alpha", "start"])
            let page = try search.searchByKind(query: "Beginnings", filter: filter, limit: 1)
            XCTAssertEqual(page.results.map(\.moduleId), ["alpha"])
            XCTAssertEqual(page.moreIn, [.plan])
            let hits = try search.search(query: "Beginnings", filter: filter)
            XCTAssertEqual(hits.map(\.moduleId), ["alpha", "start"])
            XCTAssertEqual(hits.map(\.moduleName), ["Other", "J. Smith"])
        }
        try check()
        try await convert(store)
        let files = try store.phone.installedModules().sorted { $0.module.id > $1.module.id }
        try await store.phone.load { files }
        try check()
        let removed = try XCTUnwrap(files.first { $0.module.id == "alpha" })
        try FileManager.default.removeItem(at: removed.fileURL)
        XCTAssertNil(try store.plans.getPlan(id: "alpha"))
        XCTAssertEqual(try store.plans.getAllPlans().map(\.id), ["start"])
        XCTAssertEqual(try store.plans.installedPlanFiles().map { $0.id }, ["start"])
        XCTAssertEqual(try search.search(query: "Beginnings", filter: filter).map(\.moduleId), ["start"])
    }

    func testSearchFiltersByExactID() throws {
        let store = try UserModulesFixture.settled(in: self)
        try store.write { db in
            try db.execute(sql: """
                INSERT INTO plans (id, name, author, duration) VALUES
                ('Café', 'Spelling', 'First', 1), ('Cafe\u{301}', 'Spelling', 'Second', 1)
                """)
        }
        for (id, author) in [("Café", "First"), ("Cafe\u{301}", "Second")] {
            let filter = ModuleSearchFilter(types: [.plan], moduleIds: [id])
            let hits = try ModuleSearch(database: store).search(query: "Spelling", filter: filter)
            XCTAssertEqual(hits.map { LampExactID($0.moduleId) }, [LampExactID(id)])
            XCTAssertEqual(hits.map(\.moduleName), [author])
        }
    }

    @MainActor func testSheetReadsOffMain() async throws {
        let store = try UserModulesFixture.settled(in: self)
        try await convert(store)
        let plan = await PlanSearchResultSheet.loadPlan(id: "start", database: store)
        XCTAssertEqual(plan?.name, "Beginnings")
    }

    func testChangedAttributionStopsClaim() async throws {
        let store = try UserModulesFixture.settled(in: self)
        var job = conversion(store)
        var reached = false
        job.hook = { step in
            if step == .beforeFlip {
                reached = true
                try store.write { try $0.execute(sql: "UPDATE plans SET license = 'Changed'") }
            }
        }
        await job.run(nil)
        XCTAssertTrue(reached)
        XCTAssertFalse(store.isClaimed(.plan))
    }

    func testNullBlocksWholeKindAndNamesColumn() async throws {
        let cases: [(String, String, LibraryConversionPreflight.Blocker)] = [
            ("UPDATE plans SET duration = NULL", "duration", .missingDuration),
            ("UPDATE plan_days SET readings_json = NULL", "readings_json", .missingReadingsJSON)
        ]
        for (sql, column, blocker) in cases {
            let store = try UserModulesFixture.settled(in: self)
            try store.write { db in
                try db.execute(sql: sql)
                try db.execute(sql: "INSERT INTO plans (id, name, duration) VALUES ('valid', 'Valid', 1)")
            }
            let reports = try LibraryConversionPreflight.read(store, kind: .plan, source: nil, availableBytes: .max)
            XCTAssertEqual(reports.first?.blockers, [blocker])
            var job = conversion(store)
            var lines: [LibraryConversionPreflight.LogLine] = []
            job.logBlocker = { lines.append($0) }
            await job.run(nil)
            XCTAssertEqual(lines, [.init(publicText: "Library conversion plan blocked: \(blocker.rawValue)", moduleID: "start")])
            XCTAssertFalse(store.isClaimed(.plan))
            XCTAssertEqual(try store.plans.getAllPlans().count, 2)
            do {
                try await ModuleRebuild.withDatabase(kind: .plan, moduleID: "start", from: store.fileURL) { _ in
                    XCTFail("Rebuilt without \(column)")
                }
            } catch ModuleRebuild.Failure.notRebuildable(let kind, let id, let reason) {
                XCTAssertEqual(kind, .plan)
                XCTAssertEqual(id, "start")
                XCTAssertEqual(reason, column)
            }
        }
    }
}

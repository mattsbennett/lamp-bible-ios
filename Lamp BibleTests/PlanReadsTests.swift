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
                          kinds: [.plan], exceptionDefaults: conversionDefaults(), availableBytes: { _ in .max })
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

    private func answers(_ store: ModuleDatabase) async throws -> [Data] {
        let reads = store.plans
        let encoder = JSONEncoder()
        encoder.outputFormatting = .sortedKeys
        let plans = try reads.getAllPlans()
        XCTAssertEqual(plans.map(\.id), ["start"])
        let plan = try XCTUnwrap(reads.getPlan(id: "start"))
        XCTAssertEqual(plan.name, "Beginnings")
        XCTAssertEqual(plan.planDescription, "Genesis")
        XCTAssertEqual(plan.author, "J. Smith")
        XCTAssertEqual(plan.fullDescription, "Read the opening verse.")
        XCTAssertEqual(plan.duration, 1)
        XCTAssertEqual(plan.readingsPerDay, 1)
        XCTAssertEqual(try encoder.encode(plans), try encoder.encode([plan]))
        let day = try XCTUnwrap(reads.getPlanDay(planId: "start", day: 1))
        XCTAssertEqual(day.planId, "start")
        XCTAssertEqual(day.day, 1)
        XCTAssertEqual(day.readings.map { [$0.sv, $0.ev] }, [[1_001_001, 1_001_001]])
        XCTAssertNil(try reads.getPlanDay(planId: "start", day: 2))
        XCTAssertNil(try reads.getPlan(id: "missing"))
        XCTAssertNil(try reads.getPlanDay(planId: "missing", day: 1))
        let files = try reads.installedPlanFiles(claims: store.claimedKinds)
        XCTAssertEqual(files.map { $0.filePath }, ["start.lamp"])
        XCTAssertEqual(files.map(\.id), ["start"])
        XCTAssertNil(files.first?.fileHash)
        let search = ModuleSearch(database: store)
        let filter = ModuleSearchFilter(types: [.plan], moduleIds: ["start"])
        let hits = try await search.search(query: "Genesis", filter: filter)
        XCTAssertEqual(hits.map(\.moduleId), ["start"])
        XCTAssertEqual(hits.map(\.moduleName), ["J. Smith"])
        XCTAssertEqual(hits.map(\.title), ["Beginnings"])
        XCTAssertEqual(hits.map(\.snippet), ["Read the opening verse."])
        return try [encoder.encode(plans), encoder.encode(plan), encoder.encode(day),
                    encoder.encode(files.map { [$0.id, $0.filePath] }),
                    encoder.encode(hits.map { [$0.id, $0.moduleId, $0.moduleName, $0.title, $0.snippet] })]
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

    private func twoPlans() throws -> ModuleDatabase {
        let store = try UserModulesFixture.settled(in: self)
        try store.write { db in
            try db.execute(sql: """
                INSERT INTO plans (id, name, author, duration, file_path)
                VALUES ('alpha', 'Beginnings', 'Other', 1, 'alpha.lamp');
                INSERT INTO plan_days SELECT 'alpha', day, readings_json FROM plan_days WHERE plan_id = 'start';
                """)
        }
        return store
    }

    func testDamagedPlanKeepsOtherPlansInListsSearchAndSharing() async throws {
        let store = try twoPlans()
        try await convert(store)
        // Publish the listing before damaging the file, with no cached readers.
        let reopened = try ModuleDatabase(at: store.fileURL)
        try await reopened.phone.load()
        let url = try XCTUnwrap(reopened.phone.library.installedDatabaseURL(moduleID: "alpha"))
        try Data("not a database".utf8).write(to: url, options: .atomic)

        #if DEBUG
        let opens = reopened.phone.openCount
        #endif
        XCTAssertEqual(try reopened.registry.installedPlanFiles().map { $0.filePath }, ["alpha.lamp", "start.lamp"])
        #if DEBUG
        XCTAssertEqual(reopened.phone.openCount, opens)
        #endif
        XCTAssertThrowsError(try reopened.plans.getPlan(id: "alpha"))
        XCTAssertEqual(try reopened.plans.getAllPlans().map(\.id), ["start"])
        let filter = ModuleSearchFilter(types: [.plan], moduleIds: ["start", "alpha"])
        let hits = try await ModuleSearch(database: reopened).search(query: "Beginnings", filter: filter)
        XCTAssertEqual(hits.map(\.moduleId), ["start"])
    }

    func testTiesAndVanishedFileInListAndSearch() async throws {
        let store = try twoPlans()
        let search = ModuleSearch(database: store)
        let filter = ModuleSearchFilter(types: [.plan], moduleIds: ["start", "alpha"])
        func check() async throws {
            XCTAssertEqual(try store.plans.getAllPlans().map(\.id), ["alpha", "start"])
            let page = try await search.searchByKind(query: "Beginnings", filter: filter, limit: 1)
            XCTAssertEqual(page.results.map(\.moduleId), ["alpha"])
            XCTAssertEqual(page.moreIn, [.plan])
            let hits = try await search.search(query: "Beginnings", filter: filter)
            XCTAssertEqual(hits.map(\.moduleId), ["alpha", "start"])
            XCTAssertEqual(hits.map(\.moduleName), ["Other", "J. Smith"])
        }
        try await convert(store)
        let files = try store.phone.installedModules().sorted { $0.module.id > $1.module.id }
        try await store.phone.load { files }
        try await check()
        let removed = try XCTUnwrap(files.first { $0.module.id == "alpha" })
        try FileManager.default.removeItem(at: removed.fileURL)
        XCTAssertNil(try store.plans.getPlan(id: "alpha"))
        XCTAssertEqual(try store.plans.getAllPlans().map(\.id), ["start"])
        XCTAssertEqual(try store.plans.installedPlanFiles().map { $0.id }, ["start"])
        let left = try await search.search(query: "Beginnings", filter: filter)
        XCTAssertEqual(left.map(\.moduleId), ["start"])
    }

    func testSearchFiltersByExactID() async throws {
        let store = try UserModulesFixture.settled(in: self)
        try store.write { db in
            try db.execute(sql: """
                INSERT INTO plans (id, name, author, duration) VALUES
                ('Café', 'Spelling', 'First', 1), ('Cafe\u{301}', 'Spelling', 'Second', 1)
                """)
        }
        try await convert(store)
        for (id, author) in [("Café", "First"), ("Cafe\u{301}", "Second")] {
            let filter = ModuleSearchFilter(types: [.plan], moduleIds: [id])
            let hits = try await ModuleSearch(database: store).search(query: "Spelling", filter: filter)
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

    func testNullSetsAsideOnlyTheAffectedPlanAndNamesColumn() async throws {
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
            await conversion(store).run(nil)
            XCTAssertTrue(store.isClaimed(.plan))
            XCTAssertFalse(try store.phone.installedModules().contains { $0.module.id == "start" })
            XCTAssertEqual(try store.plans.getAllPlans().map(\.id), ["valid"])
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

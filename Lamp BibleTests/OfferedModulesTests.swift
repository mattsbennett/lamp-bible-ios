import LampModuleKit
import XCTest
@testable import Lamp_Bible

@MainActor
final class OfferedModulesTests: XCTestCase {
    private let suite = TemporaryDefaults()

    private func library(bundling ids: [String] = ["ASV", "BSB"]) throws -> (store: ModuleDatabase, reads: TranslationDatabase) {
        let store = try UserModulesFixture.empty(in: self)
        return (store, TranslationDatabase(
            userDb: store, bundledDb: try UserModulesFixture.bundle(ids, in: self), index: StrongsIndex(dbQueue: nil)
        ))
    }

    private func moduleFile(in store: ModuleDatabase) throws -> URL {
        let json = """
            {"meta":{"schemaVersion":"1.0","id":"KJV","type":"translation","name":"King James Version","abbreviation":"KJV","language":"en","versification":"eng"},
             "books":[{"id":"John","name":"John","number":43,"testament":"NT","chapters":[{"chapter":3,"verses":[
               {"v":16,"content":{"text":"For God so loved the world"}}]}]}]}
            """
        return try LampModuleCompiler().compile(
            data: Data(json.utf8), sourceFilename: "KJV.json", destinationURL: store.documentsURL.appendingPathComponent("KJV.lamp")
        ).outputURL
    }

    private func offers(_ reads: TranslationDatabase, storefront: String?, hidden: String = "") async throws -> [String] {
        try await PhoneBibles.load(database: reads, hidden: hidden, storefront: storefront).shelf.offers.map(\.id)
    }

    func testBiblesOffersTheKJVOnlyWhereItMay() async throws {
        let (_, reads) = try library()
        for storefront in ["USA", "IRL", "AUS"] {
            let offered = try await offers(reads, storefront: storefront)
            XCTAssertEqual(offered, ["KJV"], storefront)
        }
        for storefront in ["GBR", "IMN", "JEY", "GGY", nil] {
            let offered = try await offers(reads, storefront: storefront)
            XCTAssertEqual(offered, [], storefront ?? "unknown")
        }
    }

    func testAHeldKJVIsNotOffered() async throws {
        let bundled = try await offers(library(bundling: ["BSB", "KJV"]).reads, storefront: "USA")
        XCTAssertEqual(bundled, [])
        let hiddenBundled = try await offers(library(bundling: ["BSB", "KJV"]).reads, storefront: "USA", hidden: "KJV")
        XCTAssertEqual(hiddenBundled, [])

        let (store, reads) = try library()
        let before = try await offers(reads, storefront: "USA")
        XCTAssertEqual(before, ["KJV"])
        try await ModuleSyncManager(database: store).importModuleFromFile(url: moduleFile(in: store), moduleType: .translation)
        let shelf = try await PhoneBibles.load(database: reads, hidden: "", storefront: "USA").shelf
        XCTAssertEqual(shelf.offers, [])
        XCTAssertTrue(shelf.sections.flatMap(\.rows).contains { $0.moduleID == "KJV" })
        let hidden = try await PhoneBibles.load(database: reads, hidden: "KJV", storefront: "USA").shelf
        XCTAssertEqual(hidden.offers, [], "Hidden, not missing")
        XCTAssertFalse(hidden.sections.flatMap(\.rows).contains { $0.moduleID == "KJV" })
    }

    func testThePromptIsForAWantedKJVNobodyHoldsAndComesOnce() throws {
        let (_, reads) = try library()
        func due(_ chosen: [String], _ storefront: String?, in database: TranslationDatabase? = nil) -> OfferedModulePrompt? {
            OfferedModulePrompt.due(chosen: chosen, storefront: storefront, defaults: suite.defaults, database: database ?? reads)
        }
        XCTAssertNil(due(["", "BSB"], "USA"), "Never read the KJV")
        XCTAssertNil(due(["", "imported-KJV"], "USA"), "The reader's own import is another module")
        XCTAssertNil(due(["KJV"], "USA", in: try library(bundling: ["BSB", "KJV"]).reads))
        XCTAssertEqual(due(["", "", "KJV"], "USA"), .download(.kjv), "The saved default")
        XCTAssertEqual(due(["KJV", "BSB", "BSB"], "USA"), .download(.kjv), "An open reader")
        XCTAssertEqual(due(["KJVs"], "USA"), .download(.kjv))
        for storefront in ["GBR", "IMN", "JEY", "GGY"] {
            XCTAssertEqual(due(["KJV"], storefront), .notOffered(.kjv), storefront)
        }
        XCTAssertNil(due(["KJV"], nil), "It waits for a launch that knows the storefront")

        due(["KJV"], "USA")?.answered(in: suite.defaults)
        XCTAssertNil(due(["KJV"], "USA"))
        XCTAssertNil(due(["KJV"], "GBR"))
    }

    private final class Calls {
        var fetched = 0, installed = 0, held = false
    }

    private func download(
        _ calls: Calls, storefront: String? = "USA", install: ((URL) async throws -> Void)? = nil,
        fetch: @escaping () async throws -> LampModuleDownload.Outcome
    ) -> OfferedModuleDownload {
        OfferedModuleDownload(
            .kjv, storefront: { storefront }, isHeld: { calls.held },
            fetch: { _, _ in calls.fetched += 1; return try await fetch() },
            install: { calls.installed += 1; try await install?($0) }
        )
    }

    func testEachFailureSaysOneThingAndInstallsNothing() async throws {
        var said = Set<String>()
        for outcome in [LampModuleDownload.Outcome.offline, .notOfferedHere, .regionUnknown, .damaged, .tryLater] {
            let calls = Calls()
            let download = download(calls) { outcome }
            guard case .failed(let message) = await download.start().value else { return XCTFail("\(outcome)") }
            XCTAssertEqual(download.state, .failed(message))
            XCTAssertFalse(message.isEmpty)
            XCTAssertTrue(said.insert(message).inserted, message)
            XCTAssertEqual(calls.fetched, 1, "Asked once")
            XCTAssertEqual(calls.installed, 0)
        }
    }

    func testARefusedStorefrontOrAHeldKJVAsksTheServerForNothing() async throws {
        for storefront in ["GBR", "IMN", "JEY", "GGY", nil] {
            let calls = Calls()
            let end = await download(calls, storefront: storefront) { .tryLater }.start().value
            guard case .failed = end else { return XCTFail(storefront ?? "unknown") }
            XCTAssertEqual(calls.fetched, 0)
        }
        let calls = Calls()
        calls.held = true
        let end = await download(calls) { .tryLater }.start().value
        XCTAssertEqual(end, .installed)
        XCTAssertEqual(calls.fetched, 0)
    }

    func testCancellingOffersItAgain() async throws {
        let calls = Calls()
        let download = download(calls) { try await Task.sleep(for: .seconds(60)); return .tryLater }
        let task = download.start()
        XCTAssertEqual(download.state, .downloading(0))
        XCTAssertEqual(download.start(), task, "A second tap joins the first")
        while calls.fetched == 0 { await Task.yield() }
        download.cancel()
        let end = await task.value
        XCTAssertEqual(end, .offered)
        XCTAssertEqual(download.state, .offered)
        XCTAssertEqual(calls.installed, 0)
    }

    func testTheFileIsInstalledThenRemoved() async throws {
        let (store, reads) = try library()
        let file = try moduleFile(in: store)
        let calls = Calls()
        let download = download(calls, install: { url in
            try await ModuleSyncManager(database: store).importModuleFromFile(url: url, moduleType: .translation)
        }) { .ready(file) }
        let end = await download.start().value
        XCTAssertEqual(end, .installed)
        XCTAssertEqual(try reads.resolvedID("KJV"), "KJV")
        XCTAssertFalse(FileManager.default.fileExists(atPath: file.path))
    }

    func testAFailedInstallIsSaidAndItsFileRemoved() async throws {
        let (store, _) = try library()
        for held in [false, true] {
            let file = try moduleFile(in: store)
            let calls = Calls()
            let end = await download(calls, install: { _ in
                calls.held = held
                throw CocoaError(.fileWriteOutOfSpace)
            }) { .ready(file) }.start().value
            if held {
                XCTAssertEqual(end, .installed, "Only the copy for sync failed")
            } else {
                XCTAssertEqual(end, .failed("The King James Version couldn’t be saved on this device."))
            }
            XCTAssertFalse(FileManager.default.fileExists(atPath: file.path))
        }
    }

    func testADownloadIsShownThoughTheBundledOneWasHidden() {
        var settings = UserSettings()
        settings.hiddenTranslations = "KJVs,YLT,KJV"
        OfferedModuleDownload.show(.kjv, in: &settings)
        XCTAssertEqual(settings.hiddenTranslations, "YLT")
    }
}

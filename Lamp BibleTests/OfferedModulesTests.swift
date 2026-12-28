import LampModuleKit
import XCTest
@testable import Lamp_Bible

extension UserModulesFixture {
    /// John 3:16 as the module Lamp offers, or as a copy of the reader's own.
    static func offeredKJV(in store: ModuleDatabase, text: String = "For God so loved the world") throws -> URL {
        let json = """
            {"meta":{"schemaVersion":"1.0","id":"KJV","type":"translation","name":"King James Version","abbreviation":"KJV","language":"en","versification":"eng"},
             "books":[{"id":"John","name":"John","number":43,"testament":"NT","chapters":[{"chapter":3,"verses":[
               {"v":16,"content":{"text":"\(text)"}}]}]}]}
            """
        let folder = store.documentsURL.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
        return try LampModuleCompiler().compile(
            data: Data(json.utf8), sourceFilename: "KJV.json", destinationURL: folder.appendingPathComponent("KJV.lamp")
        ).outputURL
    }
}

@MainActor
final class OfferedModulesTests: XCTestCase {
    private let suite = TemporaryDefaults()

    private func library(bundling ids: [String] = ["ASV", "BSB"]) async throws -> (store: ModuleDatabase, reads: TranslationDatabase) {
        let store = try await UserModulesFixture.claimed(in: self)
        return (store, TranslationDatabase(
            userDb: store, bundledDb: try UserModulesFixture.bundle(ids, in: self), index: StrongsIndex(dbQueue: nil)
        ))
    }

    /// What the KJV has at John 3:16, read as a page reads it, off the main thread.
    private func kjv(in reads: TranslationDatabase) async throws -> String? {
        try await Task.detached { try reads.getVerse(translationId: "KJV", ref: 43_003_016)?.text }.value
    }

    private func offers(_ reads: TranslationDatabase, storefront: String?, hidden: String = "") async throws -> [String] {
        try await PhoneBibles.load(database: reads, hidden: hidden, storefront: storefront).shelf.offers.map(\.id)
    }

    func testBiblesOffersTheKJVOnlyWhereItMay() async throws {
        let (_, reads) = try await library()
        for storefront in ["USA", "IRL", "AUS"] {
            let offered = try await offers(reads, storefront: storefront)
            XCTAssertEqual(offered, ["KJV"], storefront)
        }
        for storefront in ["GBR", "IMN", "JEY", "GGY", nil, "", "US", "usa", "USA ", "ÜSA"] {
            let offered = try await offers(reads, storefront: storefront)
            XCTAssertEqual(offered, [], storefront ?? "unknown")
        }
    }

    func testAHeldKJVIsNotOffered() async throws {
        let bundled = try await offers(library(bundling: ["BSB", "KJV"]).reads, storefront: "USA")
        XCTAssertEqual(bundled, [])
        let hiddenBundled = try await offers(library(bundling: ["BSB", "KJV"]).reads, storefront: "USA", hidden: "KJV")
        XCTAssertEqual(hiddenBundled, [])

        let (store, reads) = try await library()
        let before = try await offers(reads, storefront: "USA")
        XCTAssertEqual(before, ["KJV"])
        try await ModuleSyncManager(database: store).importModuleFromFile(url: UserModulesFixture.offeredKJV(in: store), moduleType: .translation)
        let shelf = try await PhoneBibles.load(database: reads, hidden: "", storefront: "USA").shelf
        XCTAssertEqual(shelf.offers, [])
        XCTAssertTrue(shelf.sections.flatMap(\.rows).contains { $0.moduleID == "KJV" })
        let hidden = try await PhoneBibles.load(database: reads, hidden: "KJV", storefront: "USA").shelf
        XCTAssertEqual(hidden.offers, [], "Hidden, not missing")
        XCTAssertFalse(hidden.sections.flatMap(\.rows).contains { $0.moduleID == "KJV" })
    }

    func testThePromptIsForAWantedKJVNobodyHoldsAndComesOnce() async throws {
        let (_, reads) = try await library()
        func due(
            _ saved: String, window: [String] = ["", ""], hidden: String = "", _ storefront: String?,
            in database: TranslationDatabase? = nil
        ) -> OfferedModulePrompt? {
            var settings = UserSettings()
            settings.readerTranslationId = saved
            settings.hiddenTranslations = hidden
            return OfferedModulePrompt.due(
                settings: settings, window: window, storefront: storefront, defaults: suite.defaults, database: database ?? reads
            )
        }
        XCTAssertNil(due("BSB", "USA"), "Never read the KJV")
        XCTAssertNil(due("imported-KJV", "USA"), "The reader's own import is another module")
        let bundled = try await library(bundling: ["BSB", "KJV"]).reads
        XCTAssertNil(due("KJV", "USA", in: bundled))
        XCTAssertEqual(due("KJV", "USA"), .download(.kjv), "The saved default")
        XCTAssertEqual(due("KJVs", "USA"), .download(.kjv))
        XCTAssertEqual(due("BSB", window: ["KJV", "BSB"], "USA"), .download(.kjv), "An open reader")
        XCTAssertNil(due("BSB", window: ["KJV", "BSB"], hidden: "KJV", "USA"), "Hidden, and not the default")
        XCTAssertNil(due("BSB", window: ["KJV", "BSB"], hidden: "YLT,KJVs", "GBR"))
        XCTAssertEqual(due("KJV", hidden: "KJV", "USA"), .download(.kjv), "Hidden, but the default")
        for storefront in ["GBR", "IMN", "JEY", "GGY"] {
            XCTAssertEqual(due("KJV", storefront), .notOffered(.kjv), storefront)
        }
        for storefront in [nil, "", "GB", "US", "usa"] {
            XCTAssertNil(due("KJV", storefront), "It waits for a launch that knows the storefront")
        }

        due("KJV", "USA")?.answered(in: suite.defaults)
        XCTAssertNil(due("KJV", "USA"))
        XCTAssertNil(due("KJV", "GBR"))
    }

    private final class Calls {
        var fetched = 0, installed = 0, held = false, finished = 0, asked = 0
    }

    private func download(
        _ calls: Calls, storefront: String? = "USA", isHeld: (() throws -> Bool)? = nil,
        install: OfferedModuleDownload.Install? = nil, endedNow: @escaping () -> Int = { 0 },
        fetch: @escaping () async throws -> LampModuleDownload.Outcome
    ) -> OfferedModuleDownload {
        OfferedModuleDownload(
            .kjv, storefront: { storefront }, isHeld: isHeld ?? { calls.held },
            fetch: { _, _ in calls.fetched += 1; return try await fetch() },
            install: { calls.installed += 1; return try await install?($0, $1, $2) ?? true },
            endedNow: endedNow, downloaded: { calls.finished += 1 }, asked: { calls.asked += 1 }
        )
    }

    func testEachFailureSaysOneThingAndInstallsNothing() async throws {
        for (outcome, message) in [
            (LampModuleDownload.Outcome.offline, "You’re offline. Connect to the internet, then try again."),
            (.notOfferedHere, "Lamp doesn’t offer the King James Version in your country."),
            (.regionUnknown, "Lamp couldn’t tell which country you’re in, so it can’t offer this download."),
            (.damaged, "The download didn’t arrive whole. Try again."),
            (.tryLater, "The download isn’t available right now. Try again later."),
        ] {
            let calls = Calls()
            let download = download(calls) { outcome }
            let end = await download.start().value
            XCTAssertEqual(end, .failed(message))
            XCTAssertEqual(download.state, end)
            XCTAssertEqual(calls.fetched, 1, "Asked once")
            XCTAssertEqual(calls.installed, 0)
        }
    }

    func testARefusedStorefrontOrAHeldKJVAsksTheServerForNothing() async throws {
        let refused = OfferedModuleDownload.message(for: .notOfferedHere, module: .kjv)
        let unknown = OfferedModuleDownload.message(for: .regionUnknown, module: .kjv)
        for (storefront, message) in [
            ("GBR", refused), ("IMN", refused), ("JEY", refused), ("GGY", refused), (nil, unknown), ("US", unknown), ("", unknown),
        ] {
            let calls = Calls()
            let end = await download(calls, storefront: storefront) { .tryLater }.start().value
            XCTAssertEqual(end, .failed(message), storefront ?? "none")
            XCTAssertEqual(calls.fetched, 0)
        }
        let calls = Calls()
        calls.held = true
        let end = await download(calls) { .tryLater }.start().value
        XCTAssertEqual(end, .offered, "Not said to be downloaded")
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
        let (store, reads) = try await library()
        let manager = ModuleSyncManager(database: store)
        let file = try UserModulesFixture.offeredKJV(in: store)
        let calls = Calls()
        let end = await download(
            calls, isHeld: { try OfferedModuleDownload.isHeld(.kjv, in: reads) }, install: manager.installOffered
        ) { .ready(file) }.start().value
        XCTAssertEqual(end, .installed)
        XCTAssertEqual(calls.finished, 1)
        XCTAssertEqual(try reads.resolvedID("KJV"), "KJV")
        XCTAssertFalse(FileManager.default.fileExists(atPath: file.path))
    }

    func testAFailedInstallIsSaidAndItsFileRemoved() async throws {
        let (store, _) = try await library()
        let file = try UserModulesFixture.offeredKJV(in: store)
        let calls = Calls()
        let end = await download(calls, install: { _, _, _ in throw CocoaError(.fileWriteOutOfSpace) }) { .ready(file) }.start().value
        let device = UIDevice.current.userInterfaceIdiom == .pad ? "iPad" : "iPhone"
        XCTAssertEqual(end, .failed("Lamp couldn’t save the download. Check that this \(device) has free space, then try again."))
        XCTAssertEqual(calls.finished, 0)
        XCTAssertFalse(FileManager.default.fileExists(atPath: file.path))
    }

    /// Room on the device has nothing to do with it.
    func testADownloadWithTranslationsUnclaimedSaysToOpenLampAgain() async throws {
        let store = try UserModulesFixture.empty(in: self)
        let file = try UserModulesFixture.offeredKJV(in: store)
        let calls = Calls()
        let end = await download(calls, install: ModuleSyncManager(database: store).installOffered) { .ready(file) }.start().value
        XCTAssertEqual(end, .failed("Lamp hasn’t finished setting up your translations. Close Lamp and open it again."))
        XCTAssertEqual(calls.finished, 0)
        XCTAssertFalse(FileManager.default.fileExists(atPath: file.path))
    }

    /// A wipe clears what the reader wrote and leaves the Bibles they
    /// install, so one while the download comes down doesn't end it, as it
    /// doesn't a translation picked before it. The install says it began
    /// with the reader's tap.
    func testAWipeDuringTheDownloadDoesNotEndIt() async throws {
        let (store, reads) = try await library()
        let manager = ModuleSyncManager(database: store)
        let file = try UserModulesFixture.offeredKJV(in: store)
        func wipe() async throws {
            try await store.personalWrites.close()
            store.personalWrites.commit()
        }
        var began: [Int] = []
        let calls = Calls()
        let end = await download(
            calls, isHeld: { try OfferedModuleDownload.isHeld(.kjv, in: reads) },
            install: { began.append($1); return try await manager.installOffered(from: $0, since: $1, isHeld: $2) },
            endedNow: { store.personalWrites.count }
        ) { try await wipe(); return .ready(file) }.start().value
        XCTAssertEqual(store.personalWrites.count, 1)
        XCTAssertEqual(began, [0])
        XCTAssertEqual(end, .installed)
        XCTAssertEqual(try reads.resolvedID("KJV"), "KJV")

        let own = try UserModulesFixture.offeredKJV(in: store, text: "The reader's own copy")
        let picked = try await ModuleSyncManager.readDocument(at: own, since: store.personalWrites.count)
        try await wipe()
        try await manager.importDocument(picked)
        let words = try await kjv(in: reads)
        XCTAssertEqual(words, "The reader's own copy")
    }

    /// By sync, or from the reader's own file, while the bytes come down.
    func testAKJVArrivingAnotherWayStopsTheDownload() async throws {
        let calls = Calls()
        let download = download(calls) { try await Task.sleep(for: .seconds(60)); return .tryLater }
        let task = download.start()
        while calls.fetched == 0 { await Task.yield() }
        NotificationCenter.default.post(name: .translationsDidChange, object: nil)
        for _ in 0..<50 { await Task.yield() }
        XCTAssertEqual(download.state, .downloading(0), "Some other translation changed")
        calls.held = true
        NotificationCenter.default.post(name: .translationsDidChange, object: nil)
        try await settle(download)
        XCTAssertEqual(download.state, .offered)
        download.cancel()
        _ = await task.value
        XCTAssertEqual(calls.installed, 0)
        XCTAssertEqual(calls.finished, 0, "It came by sync, so one hidden stays hidden")
    }

    private func settle(_ download: OfferedModuleDownload) async throws {
        for _ in 0..<200 {
            guard case .downloading = download.state else { return }
            try await Task.sleep(for: .milliseconds(5))
        }
    }

    /// It is said once that it has come, which can be before the first byte.
    func testAKJVArrivingAsTheDownloadStartsStopsIt() async throws {
        let calls = Calls()
        var answer: CheckedContinuation<String?, Never>?
        let download = OfferedModuleDownload(
            .kjv,
            storefront: {
                calls.held = true
                NotificationCenter.default.post(name: .translationsDidChange, object: nil)
                return await withCheckedContinuation { answer = $0 }
            },
            isHeld: { calls.held },
            fetch: { _, _ in calls.fetched += 1; return .tryLater }, install: { _, _, _ in true }, endedNow: { 0 }, downloaded: {}, asked: {}
        )
        let task = download.start()
        while answer == nil { await Task.yield() }
        try await Task.sleep(for: .milliseconds(100))
        answer?.resume(returning: "USA")
        let end = await task.value
        XCTAssertEqual(end, .offered)
        XCTAssertEqual(calls.fetched, 0)
    }

    /// Cancelled, it is offered again, whatever was about to be said.
    func testCancellingWinsOverAFailureOnItsWay() async throws {
        for storefront in [nil, "GBR", "USA"] {
            let calls = Calls()
            var answer: CheckedContinuation<String?, Never>?
            let download = OfferedModuleDownload(
                .kjv, storefront: { await withCheckedContinuation { answer = $0 } }, isHeld: { false },
                fetch: { _, _ in calls.fetched += 1; return .offline }, install: { _, _, _ in true }, endedNow: { 0 }, downloaded: {}, asked: {}
            )
            let task = download.start()
            while answer == nil { await Task.yield() }
            download.cancel()
            answer?.resume(returning: storefront)
            let end = await task.value
            XCTAssertEqual(end, .offered, storefront ?? "unknown")
            XCTAssertEqual(calls.fetched, 0)
        }

        let (store, _) = try await library()
        let file = try UserModulesFixture.offeredKJV(in: store)
        for outcome in [LampModuleDownload.Outcome.offline, .damaged, .ready(file)] {
            let calls = Calls()
            var finish: CheckedContinuation<LampModuleDownload.Outcome, Never>?
            let download = download(calls) { await withCheckedContinuation { finish = $0 } }
            let task = download.start()
            while finish == nil { await Task.yield() }
            download.cancel()
            finish?.resume(returning: outcome)
            let end = await task.value
            XCTAssertEqual(end, .offered, "\(outcome)")
            XCTAssertEqual(calls.installed, 0)
        }
        XCTAssertFalse(FileManager.default.fileExists(atPath: file.path))
    }

    func testACancelledDownloadsProgressIsNotTheNextOnes() async throws {
        var ticks: [@Sendable (Double) -> Void] = []
        let download = OfferedModuleDownload(
            .kjv, storefront: { "USA" }, isHeld: { false },
            fetch: { ticks.append($1); try await Task.sleep(for: .seconds(60)); return .tryLater },
            install: { _, _, _ in true }, endedNow: { 0 }, downloaded: {}, asked: {}
        )
        let first = download.start()
        while ticks.isEmpty { await Task.yield() }
        download.cancel()
        _ = await first.value
        let second = download.start()
        while ticks.count < 2 { await Task.yield() }
        ticks[0](0.7)
        for _ in 0..<50 { await Task.yield() }
        XCTAssertEqual(download.state, .downloading(0))
        ticks[1](0.2)
        for _ in 0..<50 { await Task.yield() }
        XCTAssertEqual(download.state, .downloading(0.2))
        download.cancel()
        _ = await second.value
    }

    /// While the library can't say whether one is here, it isn't put over
    /// one that may be, and nobody is asked about it.
    func testAKJVThatMayBeHereIsNeitherReplacedNorAskedAbout() async throws {
        let store = try UserModulesFixture.empty(in: self, probe: { _ in true })
        try await store.write { try store.recordClaim(.translation, in: $0) }
        let unlisted = TranslationDatabase(userDb: store, bundledDb: try UserModulesFixture.bundle(["ASV", "BSB"], in: self))
        XCTAssertThrowsError(try OfferedModuleDownload.isHeld(.kjv, in: unlisted))
        let later = OfferedModuleDownload.State.failed(OfferedModuleDownload.message(for: .tryLater, module: .kjv))
        let calls = Calls()
        let end = await download(calls, isHeld: { try OfferedModuleDownload.isHeld(.kjv, in: unlisted) }) { .tryLater }.start().value
        XCTAssertEqual(end, later)
        XCTAssertEqual(calls.fetched, 0)

        // Listed as it began, and not once it had come down.
        let (listed, reads) = try await library()
        let file = try UserModulesFixture.offeredKJV(in: listed)
        let after = Calls()
        let install = await download(
            after, isHeld: { try OfferedModuleDownload.isHeld(.kjv, in: after.fetched == 0 ? reads : unlisted) },
            install: ModuleSyncManager(database: listed).installOffered
        ) { .ready(file) }.start().value
        XCTAssertEqual(install, later)
        XCTAssertEqual(after.installed, 1)
        XCTAssertEqual(after.finished, 0)
        XCTAssertNil(try reads.resolvedID("KJV"))
        XCTAssertFalse(FileManager.default.fileExists(atPath: file.path))

        let question = OfferedModuleQuestion()
        var looks = 0
        await question.ask(in: UUID(), isCovered: { false }, pause: .milliseconds(1), defaults: suite.defaults, database: unlisted) {
            looks += 1
            return looks < 4 ? .download(.kjv) : nil
        }
        XCTAssertNil(question.prompt)
        XCTAssertEqual(looks, 4)
    }

    func testOneWindowAsksAtATimeAndOneAnswerSettlesThemAll() async throws {
        let (_, reads) = try await library()
        let question = OfferedModuleQuestion()
        let first = UUID(), second = UUID()
        var settings = UserSettings()
        settings.readerTranslationId = "KJV"
        var looks = 0
        func ask(_ window: UUID, isCovered: @escaping () -> Bool = { false }) async {
            await question.ask(in: window, isCovered: isCovered, pause: .milliseconds(2), defaults: suite.defaults, database: reads) {
                looks += 1
                return OfferedModulePrompt.due(
                    settings: settings, window: [], storefront: "USA", defaults: suite.defaults, database: reads
                )
            }
        }
        // Something else is up. It is asked once that has gone.
        var covered = true
        let waiting = Task { await ask(first, isCovered: { covered }) }
        for _ in 0..<200 where looks < 5 { try await Task.sleep(for: .milliseconds(5)) }
        XCTAssertNil(question.prompt)
        covered = false
        await waiting.value
        XCTAssertEqual(question.window, first)
        XCTAssertEqual(question.prompt, .download(.kjv))

        // Another window waits, and asks if this one goes unanswered.
        looks = 0
        let other = Task { await ask(second) }
        for _ in 0..<200 where looks < 5 { try await Task.sleep(for: .milliseconds(5)) }
        XCTAssertEqual(question.window, first)
        question.leave(second)
        XCTAssertEqual(question.window, first, "Not its to put away")
        question.leave(first)
        await other.value
        XCTAssertEqual(question.window, second)

        looks = 0
        let again = Task { await ask(first) }
        for _ in 0..<200 where looks < 5 { try await Task.sleep(for: .milliseconds(5)) }
        question.answer(.download(.kjv), in: suite.defaults)
        XCTAssertNil(question.prompt)
        await again.value
        XCTAssertNil(question.window, "Answered in the other window")
    }

    /// Downloading from Bibles answers the question, which can be waiting
    /// for that very screen to close, or up in another window.
    func testStartingTheDownloadSettlesTheQuestion() async throws {
        let (_, reads) = try await library()
        let question = OfferedModuleQuestion()
        var settings = UserSettings()
        settings.readerTranslationId = "KJV"
        func due() -> OfferedModulePrompt? {
            OfferedModulePrompt.due(
                settings: settings, window: [], storefront: "USA", defaults: suite.defaults, database: reads
            )
        }
        let started = OfferedModuleDownload(
            .kjv, storefront: { "USA" }, isHeld: { false },
            fetch: { _, _ in try await Task.sleep(for: .seconds(60)); return .tryLater },
            install: { _, _, _ in true }, endedNow: { 0 }, downloaded: {}, asked: { question.answer(.download(.kjv), in: self.suite.defaults) }
        )
        func ask(_ defaults: UserDefaults, due: @escaping () async -> OfferedModulePrompt?) async {
            await question.ask(
                in: UUID(), isCovered: { false }, pause: .milliseconds(1), defaults: defaults, database: reads,
                isUnderWay: { _ in started.isUnderWay }, due: due
            )
        }
        await ask(suite.defaults) { due() }
        XCTAssertEqual(question.prompt, .download(.kjv))
        XCTAssertFalse(started.isUnderWay)
        let task = started.start()
        XCTAssertNil(question.prompt)
        XCTAssertNil(due(), "Asked for already")

        // Not once it is under way, even with no answer kept.
        let unanswered = TemporaryDefaults()
        var looks = 0
        await ask(unanswered.defaults) {
            looks += 1
            return looks < 4 ? .download(.kjv) : nil
        }
        XCTAssertNil(question.prompt)
        XCTAssertEqual(looks, 4)
        started.cancel()
        _ = await task.value
        XCTAssertFalse(started.isUnderWay)
    }

    /// A window can be looking at what is due while the question is answered
    /// in another, or by a download that starts, and fails, meanwhile.
    func testAnAnswerGivenWhileAnotherWindowLooksSettlesItThereToo() async throws {
        let (_, reads) = try await library()
        var settings = UserSettings()
        settings.readerTranslationId = "KJV"
        for byDownloading in [false, true] {
            let suite = TemporaryDefaults()
            let question = OfferedModuleQuestion()
            func due() -> OfferedModulePrompt? {
                OfferedModulePrompt.due(
                    settings: settings, window: [], storefront: "USA", defaults: suite.defaults, database: reads
                )
            }
            func ask(_ window: UUID, due: () async -> OfferedModulePrompt?) async {
                await question.ask(
                    in: window, isCovered: { false }, pause: .milliseconds(1), defaults: suite.defaults, database: reads,
                    isUnderWay: { _ in false }, due: due
                )
            }
            await ask(UUID()) { due() }
            XCTAssertEqual(question.prompt, .download(.kjv))

            var look: CheckedContinuation<Void, Never>?
            var found: [OfferedModulePrompt?] = []
            let other = Task {
                await ask(UUID()) {
                    found.append(due())
                    if found.count == 1 { await withCheckedContinuation { look = $0 } }
                    return found.last ?? nil
                }
            }
            while look == nil { await Task.yield() }
            if byDownloading {
                let download = OfferedModuleDownload(
                    .kjv, storefront: { "USA" }, isHeld: { false }, fetch: { _, _ in .offline }, install: { _, _, _ in true },
                    endedNow: { 0 }, downloaded: {}, asked: { question.answer(.download(.kjv), in: suite.defaults) }
                )
                _ = await download.start().value
                XCTAssertFalse(download.isUnderWay)
            } else {
                question.answer(.download(.kjv), in: suite.defaults)
            }
            look?.resume()
            await other.value
            XCTAssertNil(question.prompt, "Asked again")
            XCTAssertNil(question.window)
            XCTAssertEqual(found, [.download(.kjv), nil], "It was due as it looked")
        }
    }

    func testAKJVThatComesTakesThePromptAway() async throws {
        let (store, reads) = try await library()
        let question = OfferedModuleQuestion()
        await question.ask(in: UUID(), isCovered: { false }, defaults: suite.defaults, database: reads) { .download(.kjv) }
        question.closeIfHeld(in: reads)
        XCTAssertEqual(question.prompt, .download(.kjv), "Some other translation changed")
        try await ModuleSyncManager(database: store).importModuleFromFile(url: UserModulesFixture.offeredKJV(in: store), moduleType: .translation)
        question.closeIfHeld(in: reads)
        XCTAssertNil(question.prompt)
        XCTAssertNil(question.window)
    }

    /// However it came: one brought by sync or from a file was never asked
    /// about, and its reader knows of it.
    func testAReaderIsNotAskedAboutAKJVTheyDeleted() async throws {
        let (store, reads) = try await library()
        var settings = UserSettings()
        settings.readerTranslationId = "KJV"
        func due() -> OfferedModulePrompt? {
            OfferedModulePrompt.due(
                settings: settings, window: ["KJV", "BSB"], storefront: "USA", defaults: suite.defaults, database: reads
            )
        }
        XCTAssertEqual(due(), .download(.kjv))
        try await ModuleSyncManager(database: store).importModuleFromFile(url: UserModulesFixture.offeredKJV(in: store), moduleType: .translation)
        XCTAssertNil(due())
        let user = UserDatabase(directory: store.documentsURL.appendingPathComponent("UserData"))
        try await ModuleDeletion(type: .translation, moduleID: "KJV", name: "KJV")
            .perform(in: store, settings: user, defaults: suite.defaults, reads: reads, removed: { _ in })
        XCTAssertNil(try reads.resolvedID("KJV"))
        XCTAssertNil(due())
    }

    /// Their own copy goes while the app still bundles one. The update that
    /// drops that leaves them with none, and asks.
    func testAReaderWhoStillHasTheBundledKJVIsAskedOnceItGoes() async throws {
        let (store, reads) = try await library(bundling: ["BSB", "KJV"])
        try await ModuleSyncManager(database: store).importModuleFromFile(url: UserModulesFixture.offeredKJV(in: store), moduleType: .translation)
        let user = UserDatabase(directory: store.documentsURL.appendingPathComponent("UserData"))
        try user.updateSettings { $0.readerTranslationId = "KJV" }
        try await ModuleDeletion(type: .translation, moduleID: "KJV", name: "KJV")
            .perform(in: store, settings: user, defaults: suite.defaults, reads: reads, removed: { _ in })
        XCTAssertNotNil(try reads.resolvedID("KJV"), "The app's own")
        let updated = TranslationDatabase(
            userDb: store, bundledDb: try UserModulesFixture.bundle(["BSB"], in: self), index: StrongsIndex(dbQueue: nil)
        )
        XCTAssertEqual(OfferedModulePrompt.due(
            settings: user.getSettings(), window: ["KJV"], storefront: "USA", defaults: suite.defaults, database: updated
        ), .download(.kjv))
    }

    /// The pass under way can be the one bringing it.
    func testTheInstallWaitsForThePassAndGivesWayToWhatItBrought() async throws {
        let (store, reads) = try await library()
        let manager = ModuleSyncManager(database: store)
        let own = try UserModulesFixture.offeredKJV(in: store, text: "The reader's own copy")
        let file = try UserModulesFixture.offeredKJV(in: store)
        let calls = Calls()
        let download = download(
            calls, isHeld: { try OfferedModuleDownload.isHeld(.kjv, in: reads) }, install: manager.installOffered
        ) { .ready(file) }
        var task: Task<OfferedModuleDownload.State, Never>?
        try await LibrarySyncPass.withPassGate(manager, schedule: {}) {
            task = download.start()
            while download.state != .installing { try await Task.sleep(for: .milliseconds(5)) }
            try await Task.sleep(for: .milliseconds(200))
            XCTAssertFalse(reads.holds(.kjv), "It installed during a pass")
            try await manager.importModuleFromFile(url: own, moduleType: .translation)
        }
        let end = await task?.value
        XCTAssertEqual(end, .offered)
        XCTAssertEqual(calls.finished, 0)
        let words = try await kjv(in: reads)
        XCTAssertEqual(words, "The reader's own copy")
        XCTAssertEqual(try store.translations.getAllTranslations().map(\.id), ["KJV"])
        XCTAssertFalse(FileManager.default.fileExists(atPath: file.path))
    }

    /// Two picks at once are taken in turn, so neither lands on the other.
    func testAFileTheReaderPicksMeanwhileIsNotReplaced() async throws {
        let (store, reads) = try await library()
        let manager = ModuleSyncManager(database: store)
        let own = try UserModulesFixture.offeredKJV(in: store, text: "The reader's own copy")
        let file = try UserModulesFixture.offeredKJV(in: store)
        var begun = 0
        var release: CheckedContinuation<Void, Never>?
        manager.beforeInstall = {
            begun += 1
            if begun == 1 { await withCheckedContinuation { release = $0 } }
        }
        let picked = Task { try await manager.importModuleFromFile(url: own, moduleType: .translation) }
        while release == nil { try await Task.sleep(for: .milliseconds(5)) }
        let offered = Task {
            try await manager.installOffered(from: file, since: 0) { try OfferedModuleDownload.isHeld(.kjv, in: reads) }
        }
        try await Task.sleep(for: .milliseconds(300))
        XCTAssertEqual(begun, 1, "It didn't wait for the reader's own file")
        release?.resume()
        try await picked.value
        let installed = try await offered.value
        XCTAssertFalse(installed)
        let words = try await kjv(in: reads)
        XCTAssertEqual(words, "The reader's own copy")
        XCTAssertEqual(try store.translations.getAllTranslations().map(\.id), ["KJV"])
    }

    func testADownloadIsShownThoughTheBundledOneWasHidden() {
        var settings = UserSettings()
        settings.hiddenTranslations = "KJVs,YLT,KJV"
        OfferedModuleDownload.show(.kjv, in: &settings)
        XCTAssertEqual(settings.hiddenTranslations, "YLT")
    }
}

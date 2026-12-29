import CryptoKit
import GRDB
import LampCore
import LampModuleKit
import SwiftUI
import XCTest
import os
@testable import Lamp_Bible

@MainActor
final class PictureEditionsTests: XCTestCase {
    private let animals = LampPictureEdition.fauna
    private static let later = "The pictures aren’t available right now. Try again later."
    private static let full = "Lamp couldn’t save the download. Check that this "
        + "\(UIDevice.current.userInterfaceIdiom == .pad ? "iPad" : "iPhone") has free space, then try again."
    private var shown: [Hosted] = []
    /// How often an open article has been read.
    private var reads = 0

    override func tearDown() async throws {
        shown.forEach { $0.close() }
        shown = []
    }

    // MARK: A library with the app's own dictionaries

    private func library(moved: Bool = true) async throws -> ModuleDatabase {
        let store = try UserModulesFixture.empty(in: self)
        try claimCollections(store)
        if moved { try await claimSync(store) }
        return store
    }

    private func claimSync(_ store: ModuleDatabase) async throws {
        try await Task.detached { _ = try store.claimSync(generation: store.generation) { _ in } }.value
        XCTAssertTrue(store.isSyncClaimed)
    }

    private func bundle(_ ids: [String] = LampPictureEdition.all.map(\.moduleID)) throws -> BundledModuleDatabase {
        let queue = try DatabaseQueue()
        try queue.write { db in
            try db.execute(sql: """
                CREATE TABLE lexicons (id TEXT PRIMARY KEY, name TEXT NOT NULL, description TEXT,
                    key_type TEXT NOT NULL, language TEXT NOT NULL)
                """)
            for id in ids + ["crafts"] {
                try db.execute(sql: "INSERT INTO lexicons VALUES (?, ?, NULL, 'headword', 'english')", arguments: [id, id])
            }
        }
        return BundledModuleDatabase(database: queue)
    }

    private static let plate = UIGraphicsImageRenderer(size: CGSize(width: 40, height: 30)).pngData {
        UIColor.brown.setFill()
        $0.fill(CGRect(x: 0, y: 0, width: 40, height: 30))
    }

    /// A small edition, as it would come down, with its picture inside
    /// unless `isBare`.
    private func edition(
        _ id: String = "ubs_fauna", text: String = "A made-up baboon with a plate.", isBare: Bool = false, blocks: [String]? = nil
    ) throws -> URL {
        let picture = #"{"type":"image","mediaId":"plate"}"#
        let hasSecond = blocks != nil
        let blocks = (blocks ?? [text, ""]).map {
            $0.isEmpty ? picture : $0.hasPrefix("{") ? $0 : #"{"type":"paragraph","content":{"text":"\#($0)"}}"#
        }.joined(separator: ",")
        // An article of the test's own blocks has another entry like it.
        let second = hasSecond ? #",{"key":"2.3.2","lemma":"Baboon","division":"Mammals","blocks":[\#(blocks)]}"# : ""
        let json = """
            {"meta":{"schemaVersion":"3.1","id":"\(id)","type":"dictionary","name":"Animals in the Bible",
              "keyType":"headword","language":"english"},
             "entries":[{"key":"2.3.1","lemma":"Baboon","division":"Mammals","blocks":[\(blocks)]}\(second)],
             "media":[{"id":"plate","type":"image","filename":"plate.png","mimeType":"image/png","alt":"A baboon",
                "width":40,"height":30}]}
            """
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
        addTeardownBlock { try? FileManager.default.removeItem(at: folder) }
        let plain = folder.appendingPathComponent("plain"), compiled = plain.appendingPathComponent("\(id).lamp")
        try FileManager.default.createDirectory(at: plain, withIntermediateDirectories: false)
        let database = folder.appendingPathComponent("open.sqlite")
        _ = try LampModuleCompiler().compile(data: Data(json.utf8), sourceFilename: "\(id).json", destinationURL: compiled)
        if isBare { return compiled }
        try LampZlib.decompress(fileAt: compiled, to: database)
        let queue = try DatabaseQueue(path: database.path)
        try queue.write { db in
            try db.execute(sql: """
                CREATE TABLE module_media (path TEXT NOT NULL PRIMARY KEY, size INTEGER NOT NULL,
                    sha256 TEXT NOT NULL, bytes BLOB NOT NULL)
                """)
            let sha = SHA256.hash(data: Self.plate).map { String(format: "%02x", $0) }.joined()
            try db.execute(sql: "INSERT INTO module_media VALUES ('plate.png', ?, ?, ?)",
                           arguments: [Self.plate.count, sha, Self.plate])
        }
        try queue.close()
        let file = folder.appendingPathComponent("\(id).lamp")
        try LampZlib.compress(fileAt: database, to: file)
        return file
    }

    private func offered(_ store: ModuleDatabase, _ bundle: BundledModuleDatabase) async throws -> [String] {
        var ids: [String] = []
        for edition in LampPictureEdition.all where try await edition.checkOffered(in: store, bundle: bundle) {
            ids.append(edition.moduleID)
        }
        return ids
    }

    private func texts(_ store: ModuleDatabase) async throws -> [String] {
        try await Task.detached {
            try store.dictionaries.dictionaryIDs().compactMap { id in
                try store.phone.read(moduleID: id, kind: .dictionary) {
                    try String.fetchOne($0, sql: "SELECT search_text FROM dictionary_articles")
                }
            }
        }.value
    }

    private func isThere(_ file: URL) -> Bool { FileManager.default.fileExists(atPath: file.path) }

    // MARK: What is offered

    func testItIsOfferedWhereTheAppsOwnCopyIsRead() async throws {
        let store = try await library(), own = try bundle()
        let all = try await offered(store, own)
        XCTAssertEqual(all, ["ubs_fauna", "ubs_flora", "ubs_realia"])
        let fewer = try await offered(store, bundle(["ubs_flora"]))
        XCTAssertEqual(fewer, ["ubs_flora"], "The app must hold it itself")

        try await ModuleSyncManager(database: store).importModuleFromFile(url: edition(), moduleType: .dictionary)
        let rest = try await offered(store, own)
        XCTAssertEqual(rest, ["ubs_flora", "ubs_realia"])

        // Neither of these can be listed, and both IDs are taken.
        let files = store.phone.library.rootURL
        let archive = LibraryConversion.archive(of: "ubs_flora", in: files)
        try Data("not a module".utf8).write(to: archive)
        let name = LibraryConversion.archive(of: "ubs_realia", in: files).deletingPathExtension().lastPathComponent
        try Data("not a database".utf8).write(to: files.appendingPathComponent("Databases/\(name).sqlite"))
        let none = try await offered(store, own)
        XCTAssertEqual(none, [])
        let installed = try await store.phone.library.installedModules().map(\.id)
        XCTAssertEqual(installed, ["ubs_fauna"])
    }

    /// Until sync is claimed, a dictionary's pictures are looked for in the
    /// folder the app had before the library.
    func testNothingIsOfferedBeforeTheMoveToTheLibraryEnds() async throws {
        let store = try await library(moved: false), own = try bundle()
        let before = try await offered(store, own)
        XCTAssertEqual(before, [])
        let read = try await DictionaryArticlePages.read(baboon, fontSize: 17, user: store)
        XCTAssertNil(try XCTUnwrap(read).pictureEdition)
        try await claimSync(store)
        let after = try await offered(store, own)
        XCTAssertEqual(after.count, 3)
    }

    private let baboon = DictionaryArticlePlace(moduleID: "ubs_fauna", key: "2.3.1")

    func testOnlyAnArticleOfTheseDictionariesCarriesTheOffer() async throws {
        let store = try await library()
        let page = try await DictionaryArticlePages.read(baboon, fontSize: 17, user: store)
        XCTAssertEqual(page?.title, "Baboon")
        XCTAssertEqual(page?.pictureEdition, .fauna)
        let teaching = try await DictionaryArticlePages.read(
            .init(moduleID: "bible_teaching", key: "god"), fontSize: 17, user: store)
        XCTAssertNil(try XCTUnwrap(teaching).pictureEdition)
    }

    // MARK: The download

    private final class Calls {
        var fetched = 0, installed = 0, changed = 0, passes = 0
        var asked: [LampOfferedModule] = [], ticks: [@Sendable (Double) -> Void] = []
    }

    private func download(
        _ calls: Calls, _ store: ModuleDatabase, manager: ModuleSyncManager? = nil,
        bundle: BundledModuleDatabase? = nil, install: PictureEditionDownload.Install? = nil,
        fetch: @escaping () async throws -> LampModuleDownload.Outcome
    ) throws -> PictureEditionDownload {
        let manager = manager ?? ModuleSyncManager(database: store), own = try bundle ?? self.bundle()
        let animals = animals
        return PictureEditionDownload(
            animals, manager: { manager }, bundle: { own },
            fetch: { calls.fetched += 1; calls.asked.append($0); calls.ticks.append($1); return try await fetch() },
            install: {
                calls.installed += 1
                if let install { return try await install($0, $1, $2) }
                return try await manager.installPictures(of: animals, from: $0, since: $1, bundle: own, begin: $2)
            },
            changed: { calls.changed += 1; PictureEditionDownload.announce() }, askForPass: { calls.passes += 1 }
        )
    }

    private func never() async throws -> LampModuleDownload.Outcome {
        try await Task.sleep(for: .seconds(600))
        return .tryLater
    }

    func testEachFailureSaysOneThingAndCanBeTriedAgain() async throws {
        let store = try await library()
        for (outcome, message) in [
            (LampModuleDownload.Outcome.offline, "You’re offline. Connect to the internet, then try again."),
            (.damaged, "The download didn’t arrive whole. Try again."),
            (.regionUnknown, Self.later), (.notOfferedHere, Self.later), (.tryLater, Self.later),
        ] {
            let calls = Calls()
            var answers = [LampModuleDownload.Outcome.ready(try edition()), outcome]
            let download = try download(calls, store, install: { _, _, _ in .init() }) { answers.removeLast() }
            let end = await download.start().value
            XCTAssertEqual(end, .failed(message))
            XCTAssertEqual(download.state, end)
            XCTAssertEqual(calls.fetched, 1, "Asked once")
            XCTAssertEqual([calls.installed, calls.changed, calls.passes], [0, 0, 0])
            let again = await download.start().value
            XCTAssertEqual(again, .installed)
        }
    }

    func testAFailedSaveIsSaidAndItsFileRemoved() async throws {
        let store = try await library()
        for (error, message) in [
            (CocoaError(.fileWriteOutOfSpace) as Error, Self.full), (POSIXError(.ENOSPC), Self.full),
            (LampLibraryError.insufficientSpace, Self.full), (LampLibraryError.decompressionFailed, Self.later),
            (PhoneLibrary.ReadError.unresolved, Self.later), (PersonalWriteEnded.unfinished, Self.later),
        ] {
            let calls = Calls(), file = try edition()
            let end = await (try download(calls, store, install: { _, _, _ in throw error }) { .ready(file) }).start().value
            XCTAssertEqual(end, .failed(message), "\(error)")
            XCTAssertEqual([calls.installed, calls.changed, calls.passes], [1, 0, 0])
            XCTAssertFalse(isThere(file))
        }
        let calls = Calls()
        let end = await (try download(calls, store) { throw CocoaError(.fileWriteOutOfSpace) }).start().value
        XCTAssertEqual(end, .failed(Self.full), "The bytes couldn't be kept as they came")
        XCTAssertEqual(calls.installed, 0)
    }

    /// Nor is any country asked about: the file wanted refuses none.
    func testTheFileFetchedIsTheEditionsOwnForEveryCountry() async throws {
        let calls = Calls()
        _ = await (try download(calls, library()) { .tryLater }).start().value
        XCTAssertEqual(calls.asked, [animals.download])
        for edition in LampPictureEdition.all {
            XCTAssertEqual(edition.download.refusedStorefronts, [])
            XCTAssertTrue(PictureEditionDownload.of(edition) === PictureEditionDownload.of(edition), "Kept outside the views")
            XCTAssertEqual(PictureEditionDownload.of(edition).edition, edition)
        }
    }

    func testCancellingLeavesNothingAndOffersItAgain() async throws {
        let calls = Calls(), store = try await library(), file = try edition()
        var finish: CheckedContinuation<LampModuleDownload.Outcome, Never>?
        let download = try download(calls, store) { await withCheckedContinuation { finish = $0 } }
        let task = download.start()
        XCTAssertEqual(download.state, .downloading(0))
        await until("it is fetching") { finish != nil }
        download.cancel()
        finish?.resume(returning: .ready(file))
        let end = await task.value
        XCTAssertEqual(end, .offered)
        XCTAssertEqual(download.state, .offered)
        XCTAssertEqual([calls.installed, calls.changed, calls.passes], [0, 0, 0])
        XCTAssertFalse(isThere(file))
    }

    func testACancelledDownloadsProgressIsNotTheNextOnes() async throws {
        let calls = Calls()
        let download = try download(calls, try await library()) { try await self.never() }
        let first = download.start()
        await until("the first is fetching") { calls.ticks.count == 1 }
        XCTAssertEqual(download.start(), first, "A second tap joins the first")
        download.cancel()
        _ = await first.value
        let second = download.start()
        await until("the second is fetching") { calls.ticks.count == 2 }
        calls.ticks[0](0.7)
        calls.ticks[1](0.2)
        await until("a tick is drawn") { download.state != .downloading(0) }
        XCTAssertEqual(download.state, .downloading(0.2))
        calls.ticks[1](0.1)
        for _ in 0..<200 { await Task.yield() }
        XCTAssertEqual(download.state, .downloading(0.2), "It never goes back")
        calls.ticks[1](0.3)
        await until("the next is drawn") { download.state == .downloading(0.3) }
        download.cancel()
        _ = await second.value
    }

    // MARK: The install

    func testThePicturesGoInAndEverythingReadsTheNewCopy() async throws {
        let store = try await library(), calls = Calls(), file = try edition()
        let before = try await Task.detached { try store.dictionaries.bundledHeadwords().map(\.moduleId) }.value
        XCTAssertTrue(before.contains("ubs_fauna"))

        let download = try download(calls, store) { .ready(file) }
        let end = await download.start().value
        XCTAssertEqual(end, .installed)
        XCTAssertEqual([calls.installed, calls.changed, calls.passes], [1, 1, 1])
        XCTAssertFalse(isThere(file))

        let page = try await DictionaryArticlePages.read(baboon, fontSize: 17, user: store)
        XCTAssertNil(try XCTUnwrap(page).pictureEdition)
        let picture = try XCTUnwrap(page?.mediaByID["plate"])
        let url = try XCTUnwrap(page?.mediaLookup.url(for: picture, moduleId: "ubs_fauna"))
        XCTAssertEqual(try Data(contentsOf: url), Self.plate)
        XCTAssertTrue(url.path.hasPrefix(store.phone.library.rootURL.path))

        let (bundled, listed, hits) = try await Task.detached {
            var filter = ModuleSearchFilter()
            filter.types = [.dictionary]
            let search = ModuleSearch(database: store)
            return (try store.dictionaries.bundledHeadwords().map(\.moduleId),
                    search.getSearchableModules().filter { $0.id == "ubs_fauna" }.map(\.isBundled),
                    try await search.search(query: "made-up", filter: filter))
        }.value
        XCTAssertFalse(bundled.contains("ubs_fauna"))
        XCTAssertEqual(listed, [false], "Listed once, as the installed one")
        XCTAssertEqual(hits.filter { $0.moduleId == "ubs_fauna" }.map(\.articlePlace), [baboon])
    }

    /// As Module Manager deletes it. The pictures go too, which gives the
    /// space back, and the app's own text is read again.
    func testDeletingItBringsBackTheAppsOwnTextAndTheOffer() async throws {
        let store = try await library(), calls = Calls()
        var files = [try edition(), try edition()]
        let download = try download(calls, store, bundle: .shared) { .ready(files.removeLast()) }
        let end = await download.start().value
        XCTAssertEqual(end, .installed)
        let folder = store.phone.library.rootURL.appendingPathComponent("Media/Dictionaries/ubs_fauna")
        XCTAssertTrue(isThere(folder.appendingPathComponent("plate.png")))
        let page = try await DictionaryArticlePages.read(baboon, fontSize: 17, user: store)
        XCTAssertNil(try XCTUnwrap(page).pictureEdition)

        try await ModuleDeletion(type: .dictionary, moduleID: "ubs_fauna", name: "Animals", since: store.personalWrites.count)
            .perform(in: store, removed: { _ in })
        XCTAssertFalse(isThere(folder))
        let offered = try await offered(store, .shared)
        XCTAssertEqual(offered, ["ubs_fauna", "ubs_flora", "ubs_realia"])
        let host = show(self.page(store, download))
        try await host.eventually("the offer") { host.says("153 pictures") }
        XCTAssertFalse(host.says("made-up"))
        XCTAssertEqual(download.state, .offered)

        try await host.tap("Download Pictures, Animals in the Bible")
        try await host.eventually("the picture") { host.says("A baboon") }
        XCTAssertTrue(isThere(folder.appendingPathComponent("plate.png")))
    }

    func testItWaitsForAPassAndThenGoesIn() async throws {
        let store = try await library(), calls = Calls(), manager = ModuleSyncManager(database: store), file = try edition()
        let download = try download(calls, store, manager: manager) { .ready(file) }
        LibrarySyncPass.takeGate(manager)
        let task = download.start()
        await until("it is waiting") { calls.installed == 1 && download.state == .waiting }
        for _ in 0..<200 { await Task.yield() }
        XCTAssertEqual(download.state, .waiting)
        let during = try await texts(store)
        XCTAssertEqual(during, [])
        LibrarySyncPass.releaseGate(manager, schedule: {})
        let end = await task.value
        XCTAssertEqual(end, .installed)
        XCTAssertFalse(manager.isSyncing)
        let after = try await texts(store)
        XCTAssertEqual(after.count, 1)
    }

    func testTheGateIsHeldWhileItGoesIn() async throws {
        let store = try await library(), manager = ModuleSyncManager(database: store)
        var held: Bool?
        let done = try await manager.installPictures(
            of: animals, from: edition(), since: store.personalWrites.count, bundle: bundle(), begin: { held = manager.isSyncing }
        )
        XCTAssertEqual(done?.files.map(\.outcome), [.placed])
        XCTAssertEqual(held, true)
        XCTAssertFalse(manager.isSyncing)
    }

    func testCancellingTheWaitLeavesThePassAlone() async throws {
        let store = try await library(), calls = Calls(), manager = ModuleSyncManager(database: store), file = try edition()
        let download = try download(calls, store, manager: manager) { .ready(file) }
        LibrarySyncPass.takeGate(manager)
        let task = download.start()
        await until("it is waiting") { calls.installed == 1 && download.state == .waiting }
        for _ in 0..<200 { await Task.yield() }
        download.cancel()
        await until("the wait ends") { download.state == .offered }
        XCTAssertTrue(manager.isSyncing, "The pass still has the gate")
        LibrarySyncPass.releaseGate(manager, schedule: {})
        let end = await task.value
        XCTAssertEqual(end, .offered)
        XCTAssertFalse(isThere(file))
        let installed = try await texts(store)
        XCTAssertEqual(installed, [])
    }

    func testAWipeMeanwhileEndsIt() async throws {
        let store = try await library(), manager = ModuleSyncManager(database: store), file = try edition()
        func wipe() async throws {
            try await store.personalWrites.close()
            store.personalWrites.commit()
        }
        // As it downloads, and as it waits for a pass.
        let calls = Calls()
        let first = try download(calls, store, manager: manager) { try await wipe(); return .ready(file) }
        let end = await first.start().value
        XCTAssertEqual(end, .offered)
        XCTAssertEqual([calls.changed, calls.passes], [0, 0])

        let waiting = Calls(), another = try edition()
        let second = try download(waiting, store, manager: manager) { .ready(another) }
        LibrarySyncPass.takeGate(manager)
        let task = second.start()
        await until("it is waiting") { waiting.installed == 1 && second.state == .waiting }
        try await wipe()
        LibrarySyncPass.releaseGate(manager, schedule: {})
        let ended = await task.value
        XCTAssertEqual(ended, .offered)
        let installed = try await texts(store)
        XCTAssertEqual(installed, [])

        // The wipe said so while the bytes came down.
        let told = Calls()
        let third = try download(told, store, manager: manager) { try await self.never() }
        let running = third.start()
        await until("it is fetching") { told.fetched == 1 }
        try await wipe()
        NotificationCenter.default.post(name: .personalDataWiped, object: nil)
        await until("it stops") { third.state == .offered }
        third.cancel()
        _ = await running.value

        // Asked for since, it goes in.
        let since = Calls(), last = try edition()
        let fourth = await (try download(since, store, manager: manager) { .ready(last) }).start().value
        XCTAssertEqual(fourth, .installed)
    }

    /// A file already in a picture's place is kept. The offer has gone by
    /// then, so it is said over whatever screen is up.
    func testPicturesLeftOutAreSaid() async throws {
        for isInTheWay in [true, false] {
            let store = try await library(), calls = Calls(), file = try edition()
            let place = store.phone.library.rootURL.appendingPathComponent("Media/Dictionaries/ubs_fauna/plate.png")
            let other = Data("another picture".utf8)
            if isInTheWay {
                try FileManager.default.createDirectory(at: place.deletingLastPathComponent(), withIntermediateDirectories: true)
                try other.write(to: place)
            }
            let heard = OSAllocatedUnfairLock(initialState: [String]())
            let download = try download(calls, store) { .ready(file) }
            let end = await Notice.$heard.withValue({ title, message in heard.withLock { $0 += [title, message] } }) {
                await download.start().value
            }
            XCTAssertEqual(end, .installed)
            XCTAssertEqual(try Data(contentsOf: place), isInTheWay ? other : Self.plate)
            XCTAssertEqual(heard.withLock { $0 }, isInTheWay
                ? ["Added the pictures to “Animals in the Bible”", "1 of them couldn’t be put in place."] : [])
        }
    }

    // MARK: A copy that comes another way

    private func bringBySync(_ store: ModuleDatabase, _ file: URL) async throws {
        _ = try await store.phone.library.installReporting(from: file, dating: .keepSourceDate)
        await store.phone.refreshAfterChange()
    }

    func testACopyThatComesBySyncStopsTheDownload() async throws {
        let store = try await library(), calls = Calls()
        let download = try download(calls, store) { try await self.never() }
        let task = download.start()
        await until("it is fetching") { calls.fetched == 1 }
        PictureEditionDownload.announce()
        for _ in 0..<200 { await Task.yield() }
        XCTAssertEqual(download.state, .downloading(0), "Some other dictionary changed")
        try await bringBySync(store, edition(text: "The server's own"))
        PictureEditionDownload.announce()
        await until("it stops") { download.state == .offered }
        download.cancel()
        _ = await task.value
        XCTAssertEqual([calls.installed, calls.changed, calls.passes], [0, 0, 0], "Whoever brought it says so")
    }

    /// A file the reader opens is listed without word of it.
    func testACopyFromAFileStopsTheDownloadAndIsAnnounced() async throws {
        let store = try await library(), calls = Calls(), manager = ModuleSyncManager(database: store)
        let download = try download(calls, store, manager: manager) { try await self.never() }
        let task = download.start()
        await until("it is fetching") { calls.fetched == 1 }
        try await manager.importModuleFromFile(url: edition(text: "The reader's own"), moduleType: .dictionary)
        calls.ticks[0](0.4)
        await until("it stops") { download.state == .offered }
        download.cancel()
        _ = await task.value
        XCTAssertEqual([calls.installed, calls.changed, calls.passes], [0, 1, 0])
    }

    /// The pass it waits for can end with word of something else.
    func testACopyFromAFileIsAnnouncedWhenOtherWordStopsTheWait() async throws {
        let store = try await library(), calls = Calls(), manager = ModuleSyncManager(database: store), file = try edition()
        let download = try download(calls, store, manager: manager, bundle: .shared) { .ready(file) }
        let host = show(page(store, download))
        try await host.eventually("the offer") { host.says("153 pictures") }
        LibrarySyncPass.takeGate(manager)
        let task = download.start()
        await until("it is waiting") { calls.installed == 1 && download.state == .waiting }
        try await manager.importModuleFromFile(url: edition(text: "The reader's own"), moduleType: .dictionary)
        NotificationCenter.default.post(name: .libraryModulesDidChange, object: nil,
                                        userInfo: [LibraryModulesChange.typesKey: Set([ModuleType.notes])])
        let end = await task.value
        XCTAssertEqual(end, .offered)
        XCTAssertEqual([calls.changed, calls.passes], [1, 0])
        XCTAssertTrue(manager.isSyncing, "The pass still has the gate")
        LibrarySyncPass.releaseGate(manager, schedule: {})
        try await host.eventually("the reader's own text") { host.says("The reader's own") }
        XCTAssertFalse(host.says("Download Pictures"))
    }

    func testNothingIsPutOverACopyThatIsHere() async throws {
        // Here before the tap.
        let store = try await library(), calls = Calls(), manager = ModuleSyncManager(database: store)
        try await manager.importModuleFromFile(url: edition(text: "The reader's own"), moduleType: .dictionary)
        let first = await (try download(calls, store, manager: manager) { .tryLater }).start().value
        XCTAssertEqual(first, .offered)
        XCTAssertEqual([calls.fetched, calls.changed], [0, 1], "The article open still offers it")

        // Brought by the pass it waited for.
        let other = try await library(), waiting = Calls(), busy = ModuleSyncManager(database: other), file = try edition()
        let second = try download(waiting, other, manager: busy) { .ready(file) }
        LibrarySyncPass.takeGate(busy)
        let task = second.start()
        await until("it is waiting") { waiting.installed == 1 && second.state == .waiting }
        try await bringBySync(other, edition(text: "The server's own"))
        LibrarySyncPass.releaseGate(busy, schedule: {})
        let end = await task.value
        XCTAssertEqual(end, .offered)
        XCTAssertEqual([waiting.changed, waiting.passes], [1, 0])
        XCTAssertFalse(isThere(file))
        let texts = try await texts(store) + texts(other)
        XCTAssertEqual(texts.map { $0.contains("own") }, [true, true])

        // One that can't be read has the ID all the same.
        let third = try await library(), own = try bundle()
        let archive = LibraryConversion.archive(of: "ubs_fauna", in: third.phone.library.rootURL)
        _ = try await third.phone.library.installedModules()
        try Data("unreadable".utf8).write(to: archive)
        let done = try await ModuleSyncManager(database: third).installPictures(
            of: animals, from: edition(), since: 0, bundle: own, begin: {}
        )
        XCTAssertNil(done)
        XCTAssertEqual(try Data(contentsOf: archive), Data("unreadable".utf8))
    }

    /// Not the file that was asked for: the library says no, and stays as it was.
    func testAnotherModulesFileIsRefused() async throws {
        let store = try await library(), calls = Calls(), file = try edition("ubs_flora")
        let end = await (try download(calls, store) { .ready(file) }).start().value
        XCTAssertEqual(end, .failed(Self.later))
        let installed = try await store.phone.library.installedModules().map(\.id)
        XCTAssertEqual(installed, [])
    }

    // MARK: The row and the open article

    private func show(_ view: some View) -> Hosted {
        let host = Hosted(view)
        shown.append(host)
        return host
    }

    private func label(_ host: Hosted, _ words: String) -> String? {
        host.spoken.compactMap(\.accessibilityLabel).first { $0.contains(words) }
    }

    func testTheRowsNumbersFollowTheLocale() {
        func summary(_ edition: LampPictureEdition, _ locale: String) -> [String] {
            let words = PictureEditionRow.summary(of: edition, locale: Locale(identifier: locale))
            return [words.pictures, words.size]
        }
        XCTAssertEqual(summary(.fauna, "en_US"), ["153 pictures", "64 MB download"])
        XCTAssertEqual(summary(.flora, "en_US"), ["198 pictures", "104 MB download"])
        XCTAssertEqual(summary(.realia, "en_GB"), ["282 pictures", "109 MB download"])
        XCTAssertEqual(summary(.fauna, "ar_EG"), ["١٥٣ pictures", "٦٤ MB download"])
    }

    func testVoiceOverNamesTheDictionaryInEveryState() async throws {
        let store = try await library(), calls = Calls(), manager = ModuleSyncManager(database: store), file = try edition()
        var outcomes = [LampModuleDownload.Outcome.ready(file), .offline]
        var go: CheckedContinuation<Void, Never>?, goIn: CheckedContinuation<Void, Never>?
        let own = try bundle(), animals = animals
        let download = try download(calls, store, manager: manager, bundle: own, install: { file, since, begin in
            let done = try await manager.installPictures(of: animals, from: file, since: since, bundle: own, begin: begin)
            await withCheckedContinuation { goIn = $0 }
            return done
        }) {
            await withCheckedContinuation { go = $0 }
            return outcomes.removeLast()
        }
        let host = show(PictureEditionRow(download: download))
        try await host.eventually("the offer") { label(host, "Animals in the Bible: 153 pictures, 64 MB download") != nil }
        try await host.tap("Download Pictures, Animals in the Bible")
        try await host.eventually("the bar") { label(host, "Downloading pictures, Animals in the Bible") != nil }
        XCTAssertNotNil(label(host, "Cancel, Animals in the Bible pictures"))
        await until("it is fetching") { go != nil }
        go?.resume()
        go = nil
        try await host.eventually("the failure") { label(host, "Animals in the Bible: You’re offline.") != nil }

        LibrarySyncPass.takeGate(manager)
        try await host.tap("Download Pictures, Animals in the Bible")
        await until("it is fetching again") { go != nil }
        go?.resume()
        try await host.eventually("the wait") { label(host, "Waiting to add the pictures, Animals in the Bible") != nil }
        XCTAssertNotNil(label(host, "Cancel, Animals in the Bible pictures"))
        LibrarySyncPass.releaseGate(manager, schedule: {})
        try await host.eventually("the install") { label(host, "Adding the pictures, Animals in the Bible") != nil }
        XCTAssertNil(label(host, "Cancel"), "It is let finish")
        await until("it has gone in") { goIn != nil }
        goIn?.resume()
        await until("it ends") { download.state == .installed }
    }

    private func page(
        _ store: ModuleDatabase, _ download: PictureEditionDownload, anchor: String? = nil, inSheet: Bool = false,
        selection: DictionaryEntrySelection? = nil
    ) -> some View {
        DictionaryArticlePageView(
            opening: DictionaryArticlePlace(.dictionaryEntry(moduleID: "ubs_fauna", key: "2.3.1", anchor: anchor)) ?? baboon,
            text: .current, translationID: "BSB", navigate: nil, onOpen: { _, _ in .handled },
            selection: selection, cancelLinks: {}, onTitle: { _ in self.reads += 1 }, actions: nil, expectedID: nil,
            closeSheet: inSheet ? {} : nil, back: nil,
            user: store, pictures: { _ in download }, onSenses: { _ in }
        )
    }

    func testTheOpenArticleShowsThePicturesWhereItWas() async throws {
        let store = try await library(), calls = Calls(), file = try edition()
        let download = try download(calls, store, bundle: .shared) { .ready(file) }
        let host = show(page(store, download))
        var scroll: UIScrollView?
        try await host.eventually("the offer") {
            scroll = host.find(UIScrollView.self)
            return scroll != nil && host.says("153 pictures")
        }
        try await host.tap("Download Pictures, Animals in the Bible")
        try await host.eventually("the picture") { host.says("A baboon") }
        XCTAssertTrue(host.says("A made-up baboon with a plate."))
        XCTAssertFalse(host.says("the pictures"))
        XCTAssertFalse(host.says("Download Pictures"))
        XCTAssertTrue(host.find(UIScrollView.self) === scroll, "The same page, not one opened at the top")
    }

    /// Leaving the article doesn't stop it, and coming back finds it.
    func testTheDownloadOutlivesTheArticle() async throws {
        let store = try await library(), calls = Calls()
        let download = try download(calls, store, bundle: .shared) { try await self.never() }
        let host = show(page(store, download))
        try await host.tap("Download Pictures, Animals in the Bible")
        await until("it is fetching") { calls.fetched == 1 }
        host.close()
        calls.ticks[0](0.5)
        await until("it goes on") { download.state == .downloading(0.5) }
        let again = show(page(store, download))
        try await again.eventually("the bar") { again.says("Downloading pictures") }
        let task = download.start()
        download.cancel()
        _ = await task.value
    }

    /// A picture that comes after its article is looked for again.
    func testAPictureNotFoundIsLookedForAgain() async throws {
        let store = try await library(), calls = Calls()
        try await bringBySync(store, edition(isBare: true))
        let host = show(page(store, try download(calls, store, bundle: .shared) { .tryLater }))
        try await host.eventually("the gap") { host.says("Failed to load image") }
        let folder = store.phone.library.rootURL.appendingPathComponent("Media/Dictionaries/ubs_fauna")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        try Self.plate.write(to: folder.appendingPathComponent("plate.png"))
        PictureEditionDownload.announce()
        try await host.eventually("the picture") { host.says("A baboon") }
    }

    private func paragraphs(_ range: ClosedRange<Int>) -> [String] {
        range.map { "Paragraph \($0). " + String(repeating: "The baboon sat on the wall and looked at the king. ", count: 1 + $0 % 4) }
    }

    /// The numbered paragraphs on screen, and how far down each starts.
    private func tops(_ host: Hosted) -> [(number: Int, y: CGFloat)] {
        let bar = host.find(UIScrollView.self)?.adjustedContentInset.top ?? 0
        // Each can be spoken for by more than one element.
        var found: [Int: CGFloat] = [:]
        for element in host.spoken {
            let frame = element.accessibilityFrame
            guard let words = element.accessibilityLabel, words.hasPrefix("Paragraph "),
                  let number = Int(words.dropFirst(10).prefix { $0.isNumber }),
                  frame.maxY > bar + 1, frame.minY < host.window.bounds.height else { continue }
            found[number] = frame.minY
        }
        return found.sorted { $0.key < $1.key }.map { ($0.key, $0.value) }
    }

    /// An open article of numbered paragraphs, scrolled until the start of
    /// one is `past` points above the page's top.
    private func reading(
        _ store: ModuleDatabase, _ blocks: [String], at paragraph: Int? = nil, past: CGFloat = 1, anchor: String? = nil,
        inSheet: Bool = false, path: Path? = nil, selection: DictionaryEntrySelection? = nil
    ) async throws -> (host: Hosted, scroll: UIScrollView) {
        try await bringBySync(store, edition(isBare: true, blocks: blocks))
        let folder = store.phone.library.rootURL.appendingPathComponent("Media/Dictionaries/ubs_fauna")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        try Self.plate.write(to: folder.appendingPathComponent("plate.png"))
        let page = page(store, try download(Calls(), store, bundle: .shared) { .tryLater }, anchor: anchor, inSheet: inSheet,
                        selection: selection)
        let host = show(path.map { AnyView(Stack(path: $0, page: page)) } ?? AnyView(page))
        try await host.eventually("the article") { host.find(UIScrollView.self) != nil && !tops(host).isEmpty }
        let scroll = try XCTUnwrap(host.find(UIScrollView.self))
        if let paragraph { try await scrollDown(host, scroll, to: paragraph, past: past) }
        return (host, scroll)
    }

    private func scrollDown(_ host: Hosted, _ scroll: UIScrollView, to paragraph: Int, past: CGFloat = 1) async throws {
        // In steps, as a reader goes, since only what is near is measured.
        for step in 0... {
            let first = try XCTUnwrap(tops(host).first), top = scroll.adjustedContentInset.top
            if first.number > paragraph || first.number == paragraph && first.y <= top - past { break }
            guard step < 400 else {
                XCTFail("Paragraph \(paragraph) never reached the page's top; \(first.number) is there")
                throw CancellationError()
            }
            let step: CGFloat = first.number < paragraph - 12 ? 400 : 20
            scroll.setContentOffset(CGPoint(x: 0, y: scroll.contentOffset.y + step), animated: false)
            try await settled(scroll)
        }
        XCTAssertEqual(tops(host).first?.number, paragraph)
    }

    /// Three looks that find the page as it was.
    private func settled(_ scroll: UIScrollView) async throws {
        var last = CGRect.null, same = 0
        for _ in 0..<1_000 where same < 3 {
            try await Task.sleep(for: .milliseconds(20))
            let now = CGRect(origin: scroll.contentOffset, size: scroll.contentSize)
            (same, last) = (now == last ? same + 1 : 0, now)
        }
        guard same == 3 else {
            XCTFail("The page never came to rest; it was last at \(last)")
            throw CancellationError()
        }
    }

    /// The new copy in the old one's place, once it is drawn: a line of its
    /// own is then on screen, below what must not move. `pushed` is for a
    /// page that isn't held, where that line is pushed off.
    private func replace(
        _ store: ModuleDatabase, _ host: Hosted, _ scroll: UIScrollView, with blocks: [String], pushed: Bool = false
    ) async throws {
        let seen = tops(host), before = reads, line = "Copy \(reads)."
        var blocks = blocks
        if seen[0].number == 1, seen[0].y >= scroll.adjustedContentInset.top {
            blocks.insert(line, at: 0)
        } else if let next = blocks.firstIndex(where: { $0.contains("Paragraph \(seen[seen.count > 1 ? 1 : 0].number).") }) {
            blocks.insert(line, at: next + 1)
        }
        try await bringBySync(store, edition(isBare: true, blocks: blocks))
        PictureEditionDownload.announce()
        try await host.eventually("the new copy") {
            guard reads > before else { return false }
            // One paragraph can fill the page, and hide the line below it.
            return pushed ? tops(host).first?.number != seen[0].number : seen.count == 1 || host.says(line)
        }
        try await settled(scroll)
    }

    /// The page is the finger's while it is dragged or glides, and is held
    /// again once it rests. The scroll view tells its delegate of each, and
    /// from there SwiftUI has its phase.
    func testAMovingPageIsLeftToTheFinger() async throws {
        let blocks = paragraphs(1...120)
        for glides in [false, true] {
            let store = try await library()
            let (host, scroll) = try await reading(store, blocks, at: 16)
            let delegate = try XCTUnwrap(scroll.delegate)
            delegate.scrollViewWillBeginDragging?(scroll)
            if glides { delegate.scrollViewDidEndDragging?(scroll, willDecelerate: true) }
            try await settled(scroll)
            let new = ["", ""] + blocks
            // The words are pushed down, and earlier ones are at the top.
            try await replace(store, host, scroll, with: new, pushed: true)
            XCTAssertLessThan(try XCTUnwrap(tops(host).first).number, 16, "\(glides)")

            if glides { delegate.scrollViewDidEndDecelerating?(scroll) } else {
                delegate.scrollViewDidEndDragging?(scroll, willDecelerate: false)
            }
            try await settled(scroll)
            let before = try XCTUnwrap(tops(host).first)
            try await replace(store, host, scroll, with: ["", ""] + new)
            let after = try XCTUnwrap(tops(host).first)
            XCTAssertEqual(after.number, before.number, "\(glides)")
            XCTAssertEqual(after.y, before.y, accuracy: 0.5, "\(glides)")
            host.close()
        }
    }

    /// Pictures that come in above it move nothing the reader sees.
    func testTheParagraphBeingReadStaysWhereItIs() async throws {
        let plain = paragraphs(1...120)
        var tall = plain
        tall[9] = "Paragraph 10. " + String(repeating: "The baboon sat on the wall and looked at the king. ", count: 60)
        for (blocks, paragraph, past, inSheet) in [
            (plain, 1, 1.0, false), (plain, 10, 1, true), (plain, 40, 1, false), (tall, 10, 300, false),
        ] {
            let store = try await library()
            let (host, scroll) = try await reading(store, blocks, at: paragraph, past: past, inSheet: inSheet)
            let before = try XCTUnwrap(tops(host).first), offset = scroll.contentOffset.y
            var sideways: CGFloat = 0
            let watch = scroll.observe(\.contentOffset) { scroll, _ in
                MainActor.assumeIsolated { sideways = max(sideways, abs(scroll.contentOffset.x)) }
            }
            let new = [""] + blocks.prefix(1) + ["", ""] + blocks.dropFirst()
            try await replace(store, host, scroll, with: new)
            let after = try XCTUnwrap(tops(host).first)
            XCTAssertEqual(after.number, before.number, "At \(paragraph)")
            XCTAssertEqual(after.y, before.y, accuracy: 0.5, "At \(paragraph)")
            XCTAssertGreaterThan(scroll.contentOffset.y, offset + 200, "The pictures came in above")
            XCTAssertEqual(sideways, 0)

            // Read again and again with nothing new, it doesn't creep.
            for _ in 0..<5 { try await replace(store, host, scroll, with: new) }
            XCTAssertEqual(try XCTUnwrap(tops(host).first).y, before.y, accuracy: 0.5, "At \(paragraph)")
            watch.invalidate()
            host.close()
        }
    }

    func testAReaderAtTheHeadStaysThere() async throws {
        let store = try await library()
        let (host, scroll) = try await reading(store, paragraphs(1...120))
        let head = scroll.contentOffset.y
        try await replace(store, host, scroll, with: ["", ""] + paragraphs(1...120))
        XCTAssertEqual(scroll.contentOffset.y, head)
        // Down a little, with the first block's top still in view.
        scroll.setContentOffset(CGPoint(x: 0, y: head + 30), animated: false)
        try await settled(scroll)
        try await replace(store, host, scroll, with: ["", "", ""] + paragraphs(1...120))
        XCTAssertEqual(scroll.contentOffset.y, head + 30)
    }

    /// The next paragraph the new copy still has stays instead.
    func testAParagraphThatIsGoneLeavesTheNextWhereItWas() async throws {
        let store = try await library(), old = paragraphs(1...120)
        let (host, scroll) = try await reading(store, old, at: 16)
        let before = tops(host)
        try await replace(store, host, scroll, with: ["", ""] + old.filter { !$0.hasPrefix("Paragraph \(before[0].number).") })
        let after = try XCTUnwrap(tops(host).first { $0.number == before[1].number })
        XCTAssertEqual(after.y, before[1].y, accuracy: 0.5)
    }

    /// Going to another entry ends the glide with the page that had it.
    func testAnEntryChosenInAGlideIsHeldToo() async throws {
        let store = try await library(), blocks = paragraphs(1...120)
        let words = ["2.3.1", "2.3.2"].map { LampDictionaryIndex.Headword(moduleID: "ubs_fauna", key: $0, title: "Baboon") }
        let selection = try XCTUnwrap(DictionaryEntrySelection(words, opening: baboon, sources: []))
        let (host, first) = try await reading(store, blocks, at: 16, selection: selection)
        first.delegate?.scrollViewWillBeginDragging?(first)
        first.delegate?.scrollViewDidEndDragging?(first, willDecelerate: true)
        try await settled(first)
        selection.select(1)
        var second: UIScrollView?
        try await host.eventually("the other entry") {
            second = host.find(UIScrollView.self)
            return second != nil && second !== first && tops(host).first?.number == 1
        }
        let scroll = try XCTUnwrap(second)
        try await scrollDown(host, scroll, to: 16)
        let before = try XCTUnwrap(tops(host).first)
        try await replace(store, host, scroll, with: ["", ""] + blocks)
        let after = try XCTUnwrap(tops(host).first)
        XCTAssertEqual(after.number, before.number)
        XCTAssertEqual(after.y, before.y, accuracy: 0.5)
    }

    @Observable final class Path { var ids: [Int] = [] }

    private struct Stack<Page: View>: View {
        @Bindable var path: Path
        let page: Page
        var body: some View {
            NavigationStack(path: $path.ids) {
                page.navigationDestination(for: Int.self) { _ in Text("Another article") }
            }
        }
    }

    /// The reader follows a link and comes back, before or after the new
    /// copy is in.
    func testTheParagraphStaysWhereAnotherArticleWasOpenedOverIt() async throws {
        for isReplacedWhileCovered in [true, false] {
            let store = try await library(), path = Path(), old = paragraphs(1...120)
            let (host, scroll) = try await reading(store, old, at: 16, path: path)
            let before = try XCTUnwrap(tops(host).first), offset = scroll.contentOffset.y
            path.ids = [1]
            try await host.eventually("the other article") { host.says("Another article") && tops(host).isEmpty }
            if isReplacedWhileCovered {
                try await bringBySync(store, edition(isBare: true, blocks: ["", ""] + old))
                PictureEditionDownload.announce()
            }
            let read = reads
            path.ids = []
            try await host.eventually("the article again") { !tops(host).isEmpty && !host.says("Another article") }
            if isReplacedWhileCovered { try await host.eventually("the new copy") { reads > read } }
            try await settled(scroll)
            if !isReplacedWhileCovered { try await replace(store, host, scroll, with: ["", ""] + old) }
            let after = try XCTUnwrap(tops(host).first)
            XCTAssertEqual(after.number, before.number, "\(isReplacedWhileCovered)")
            XCTAssertEqual(after.y, before.y, accuracy: 0.5, "\(isReplacedWhileCovered)")
            XCTAssertGreaterThan(scroll.contentOffset.y, offset + 100)
            host.close()
        }
    }

    /// A link's place, which has a landing of its own.
    func testAPlaceLandedOnStaysWhenTheArticleIsReadAgain() async throws {
        let store = try await library()
        var blocks = paragraphs(1...120)
        blocks[29] = #"{"type":"paragraph","id":"here","content":{"text":"\#(blocks[29])"}}"#
        let (host, scroll) = try await reading(store, blocks, anchor: "here")
        try await host.eventually("the landing") { self.tops(host).first?.number == 30 }
        try await settled(scroll)
        let before = try XCTUnwrap(tops(host).first)
        XCTAssertEqual(before.number, 30)
        try await replace(store, host, scroll, with: ["", ""] + blocks)
        let after = try XCTUnwrap(tops(host).first)
        XCTAssertEqual(after.number, 30)
        XCTAssertEqual(after.y, before.y, accuracy: 0.5)
    }

    /// So every screen that lists or shows dictionaries reads them again.
    func testTheNoticeNamesDictionaries() async throws {
        let told = expectation(forNotification: .libraryModulesDidChange, object: nil) {
            LibraryModulesChange.types(in: $0) == [.dictionary] && DictionariesView.shouldRefresh(for: $0)
        }
        PictureEditionDownload.announce()
        await fulfillment(of: [told], timeout: 5)
    }
}

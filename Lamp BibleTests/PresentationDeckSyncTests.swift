//
//  PresentationDeckSyncTests.swift
//  Lamp BibleTests
//
//  iOS authors no decks. They arrive as files in the library's deck folder on
//  either provider; these cover that mirror, its images and deletions, the
//  deletions made here, and the local import that keeps a device's own decks
//  apart.
//

import LampCore
import LampModuleKit
import XCTest
@testable import Lamp_Bible

final class PresentationDeckSyncTests: XCTestCase {
    private var root: URL!
    private var decks: PresentationDeckStorage!
    private var defaults: UserDefaults!
    private var defaultsSuite: String!

    override func setUpWithError() throws {
        try super.setUpWithError()
        root = FileManager.default.temporaryDirectory
            .appendingPathComponent("deck-sync-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defaultsSuite = "deck-sync-\(UUID().uuidString)"
        defaults = UserDefaults(suiteName: defaultsSuite)
        decks = PresentationDeckStorage(documentsURL: root, defaults: defaults)
    }

    override func tearDownWithError() throws {
        if let root { try? FileManager.default.removeItem(at: root) }
        if let defaultsSuite { defaults?.removePersistentDomain(forName: defaultsSuite) }
        try super.tearDownWithError()
    }

    // MARK: - Helpers

    private func deck(id: String, title: String) -> LampPresentationDeck {
        var deck = LampPresentationDeck.starter(title: title)
        deck.id = id
        return deck
    }

    private func encoded(_ deck: LampPresentationDeck) throws -> Data {
        try LampPresentationDeckStore(rootURL: root).encoded(deck)
    }

    private func deckEntry(
        _ deck: LampPresentationDeck,
        modifiedAt: Date
    ) throws -> LampSyncArchive.Entry {
        LampSyncArchive.Entry(
            path: "\(LampPresentationDeckPortableLayout.directoryPath)/\(deck.id).lampdeck",
            data: try encoded(deck),
            modifiedAt: modifiedAt
        )
    }

    private func ledgerEntry(
        _ ledger: LampPresentationDeckDeletionLedger,
        modifiedAt: Date
    ) throws -> LampSyncArchive.Entry {
        LampSyncArchive.Entry(
            path: LampPresentationDeckPortableLayout.deletionsPath,
            data: try ledger.encoded(),
            modifiedAt: modifiedAt
        )
    }

    private func writeDeckFile(
        _ deck: LampPresentationDeck,
        modifiedAt: Date
    ) throws {
        let directory = root
            .appendingPathComponent(LampPresentationDeckPortableLayout.directoryPath)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let url = directory.appendingPathComponent("\(deck.id).lampdeck")
        try encoded(deck).write(to: url)
        try FileManager.default.setAttributes(
            [.modificationDate: modifiedAt],
            ofItemAtPath: url.path
        )
    }

    // MARK: - Published decks

    /// A Mac keeps a deck whose writing has gone, and a starter nobody wrote
    /// in, until someone deletes it. The list leaves them out, and they
    /// stay stored, so a pull neither brings them back nor counts them as new.
    func testTheListLeavesOutDecksWithNothingBehindThem() throws {
        var linked = LampPresentationDeck.starter(title: "Linked", source: .init(kind: .devotional, id: "abc-1"))
        linked.id = "linked"
        var orphaned = LampPresentationDeck.starter(title: "Orphaned", source: .init(kind: .devotional, id: "gone"))
        orphaned.id = "orphaned"
        var starter = LampPresentationDeck.starter()
        starter.id = "starter"
        var written = LampPresentationDeck.starter()
        written.id = "written"
        written.slides[1].blocks[1].text = "A thought of my own."
        var named = LampPresentationDeck.starter(title: "Easter")
        named.id = "named"
        for deck in [linked, orphaned, starter, written, named] {
            try decks.syncedStore.save(deck)
        }
        var imported = LampPresentationDeck.starter(title: "Opened here", source: .init(kind: .devotional, id: "gone"))
        imported.id = "imported"
        try decks.importedStore.save(imported)

        XCTAssertEqual(
            Set(decks.listedEntries { $0.uppercased() == "ABC-1" }.map(\.id)),
            ["linked", "written", "named", "imported"]
        )
        XCTAssertEqual(decks.entries().count, 6, "nothing is removed")
    }

    func testEveryWritingHeldIsReadInCapitals() throws {
        let database = ModuleDatabase.shared
        let moduleID = "deck-writings-\(UUID().uuidString)"
        try database.saveModule(Module(
            id: moduleID, type: .devotional, name: "Writings", filePath: "writings.lamp"
        ))
        defer {
            try? database.deleteAllEntriesForModule(moduleId: moduleID)
            try? database.deleteModule(id: moduleID)
        }
        let writingID = UUID().uuidString.lowercased()
        try database.saveDevotionalEntry(DevotionalEntry(
            from: Devotional(
                meta: DevotionalMeta(id: writingID, title: "Held"),
                content: .blocks([.paragraph("Body")])
            ),
            moduleId: moduleID
        ))
        XCTAssertTrue(try ModuleDatabase.shared.getAllWritingIDs().contains(writingID.uppercased()))
    }

    func testArchivePullStoresPublishedDecks() async throws {
        let archive = LampSyncArchive(entries: [
            try deckEntry(deck(id: "a", title: "Living Hope"), modifiedAt: .init(timeIntervalSince1970: 100)),
            try deckEntry(deck(id: "b", title: "Advent"), modifiedAt: .init(timeIntervalSince1970: 200)),
        ])

        let pulled1 = try await PresentationDeckSync.pull(from: archive, into: decks)
        XCTAssertTrue(pulled1)

        let entries = decks.entries()
        XCTAssertEqual(entries.map(\.deck.title), ["Advent", "Living Hope"])
        XCTAssertTrue(entries.allSatisfy { $0.origin == .synced })
    }

    func testArchivePullPreservesThePublishedModificationDate() async throws {
        let published = Date(timeIntervalSince1970: 1_234_567)
        let archive = LampSyncArchive(entries: [
            try deckEntry(deck(id: "a", title: "Living Hope"), modifiedAt: published),
        ])

        try await PresentationDeckSync.pull(from: archive, into: decks)

        // Without this the next pull would compare a local "now" against the
        // publisher's timestamp and keep replacing an unchanged deck.
        XCTAssertEqual(decks.entries().first?.modifiedAt, published)
    }

    func testArchivePullIsIdempotent() async throws {
        let archive = LampSyncArchive(entries: [
            try deckEntry(deck(id: "a", title: "Living Hope"), modifiedAt: .init(timeIntervalSince1970: 100)),
        ])

        let pulled2 = try await PresentationDeckSync.pull(from: archive, into: decks)
        XCTAssertTrue(pulled2)
        let pulled3 = try await PresentationDeckSync.pull(from: archive, into: decks)
        XCTAssertFalse(pulled3)
    }

    func testArchivePullAppliesDeletions() async throws {
        let archive = LampSyncArchive(entries: [
            try deckEntry(deck(id: "a", title: "Living Hope"), modifiedAt: .init(timeIntervalSince1970: 100)),
        ])
        try await PresentationDeckSync.pull(from: archive, into: decks)
        XCTAssertEqual(decks.entries().count, 1)

        var ledger = LampPresentationDeckDeletionLedger()
        ledger.record("a", at: Date(timeIntervalSince1970: 500))
        let afterDeletion = LampSyncArchive(entries: [
            try ledgerEntry(ledger, modifiedAt: .init(timeIntervalSince1970: 500)),
        ])

        let pulled4 = try await PresentationDeckSync.pull(from: afterDeletion, into: decks)
        XCTAssertTrue(pulled4)
        XCTAssertTrue(decks.entries().isEmpty)
    }

    func testArchivePullSkipsAnUnreadableDeck() async throws {
        let archive = LampSyncArchive(entries: [
            try deckEntry(deck(id: "a", title: "Living Hope"), modifiedAt: .init(timeIntervalSince1970: 100)),
            LampSyncArchive.Entry(
                path: "\(LampPresentationDeckPortableLayout.directoryPath)/broken.lampdeck",
                data: Data("not a deck".utf8),
                modifiedAt: Date(timeIntervalSince1970: 300)
            ),
        ])

        try await PresentationDeckSync.pull(from: archive, into: decks)
        XCTAssertEqual(decks.entries().map(\.deck.title), ["Living Hope"])
    }

    // MARK: - Loose file pull (iCloud Documents)

    func testLooseFilePullReadsTheSamePathsAsTheArchive() async throws {
        try writeDeckFile(deck(id: "a", title: "Living Hope"), modifiedAt: .init(timeIntervalSince1970: 100))
        try writeDeckFile(deck(id: "b", title: "Advent"), modifiedAt: .init(timeIntervalSince1970: 200))

        let storage = FolderBackedStorage(root: root)
        let changed = try await PresentationDeckSync.pull(from: storage, into: decks).changed
        XCTAssertTrue(changed)
        XCTAssertEqual(decks.entries().map(\.deck.title), ["Advent", "Living Hope"])
    }

    func testLooseFilePullAppliesDeletions() async throws {
        try writeDeckFile(deck(id: "a", title: "Living Hope"), modifiedAt: .init(timeIntervalSince1970: 100))
        let storage = FolderBackedStorage(root: root)
        try await PresentationDeckSync.pull(from: storage, into: decks)
        XCTAssertEqual(decks.entries().count, 1)

        var ledger = LampPresentationDeckDeletionLedger()
        ledger.record("a", at: Date(timeIntervalSince1970: 500))
        let directory = root
            .appendingPathComponent(LampPresentationDeckPortableLayout.directoryPath)
        try ledger.encoded().write(
            to: directory.appendingPathComponent(
                LampPresentationDeckPortableLayout.deletionsFilename
            )
        )
        try FileManager.default.removeItem(at: directory.appendingPathComponent("a.lampdeck"))

        let changed = try await PresentationDeckSync.pull(from: storage, into: decks).changed
        XCTAssertTrue(changed)
        XCTAssertTrue(decks.entries().isEmpty)
    }

    func testLooseFilePullIgnoresNonDeckFiles() async throws {
        let directory = root
            .appendingPathComponent(LampPresentationDeckPortableLayout.directoryPath)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        try Data("notes".utf8).write(to: directory.appendingPathComponent("readme.txt"))

        let storage = FolderBackedStorage(root: root)
        let changed = try await PresentationDeckSync.pull(from: storage, into: decks).changed
        XCTAssertFalse(changed)
        XCTAssertTrue(decks.entries().isEmpty)
    }

    func testLooseFilePullWithNoDirectoryIsNotAnError() async throws {
        let storage = FolderBackedStorage(root: root)
        let changed = try await PresentationDeckSync.pull(from: storage, into: decks).changed
        XCTAssertFalse(changed)
    }

    // MARK: - Assets

    private func imageDeck(id: String, assetName: String?) -> LampPresentationDeck {
        var deck = self.deck(id: id, title: "Pictures")
        if let assetName {
            deck.slides.append(
                LampPresentationSlide(
                    layout: .image,
                    blocks: [
                        LampPresentationBlock(
                            kind: .image,
                            assetPath: "\(LampPresentationDeckStore.assetsDirectoryName)/\(assetName)",
                            altText: "A picture"
                        ),
                    ]
                )
            )
        }
        return deck
    }

    private func assetEntry(
        _ name: String,
        _ contents: String,
        modifiedAt: Date
    ) -> LampSyncArchive.Entry {
        LampSyncArchive.Entry(
            path: "\(LampPresentationDeckPortableLayout.assetsDirectoryPath)/\(name)",
            data: Data(contents.utf8),
            modifiedAt: modifiedAt
        )
    }

    private func storedAsset(_ name: String) -> String? {
        let url = decks.syncedStore.assetsDirectoryURL.appendingPathComponent(name)
        return (try? Data(contentsOf: url)).map { String(decoding: $0, as: UTF8.self) }
    }

    func testArchivePullStoresImagesBesideTheirDecks() async throws {
        let archive = LampSyncArchive(entries: [
            try deckEntry(imageDeck(id: "a", assetName: "photo.jpg"), modifiedAt: .init(timeIntervalSince1970: 100)),
            assetEntry("photo.jpg", "image bytes", modifiedAt: .init(timeIntervalSince1970: 100)),
        ])

        let pulled5 = try await PresentationDeckSync.pull(from: archive, into: decks)
        XCTAssertTrue(pulled5)
        XCTAssertEqual(storedAsset("photo.jpg"), "image bytes")

        let block = decks.entries().first?.deck.slides.last?.blocks.first
        XCTAssertNotNil(block)
        XCTAssertNotNil(decks.syncedStore.assetURL(for: block!))
    }

    func testTiedImageEditsUseTheSharedMergeRule() async throws {
        let date = Date(timeIntervalSince1970: 100)
        let original = LampSyncArchive(entries: [
            try deckEntry(imageDeck(id: "a", assetName: "photo.jpg"), modifiedAt: date),
            assetEntry("photo.jpg", "alpha", modifiedAt: date),
        ])
        try await PresentationDeckSync.pull(from: original, into: decks)
        let revised = LampSyncArchive(entries: [
            assetEntry("photo.jpg", "zeta", modifiedAt: date),
        ])
        try await PresentationDeckSync.pull(from: revised, into: decks)
        XCTAssertEqual(storedAsset("photo.jpg"), "zeta")
        try await PresentationDeckSync.pull(from: original, into: decks)
        XCTAssertEqual(storedAsset("photo.jpg"), "zeta")
    }

    func testImagesNoDeckReferencesAreRemoved() async throws {
        let withImage = LampSyncArchive(entries: [
            try deckEntry(imageDeck(id: "a", assetName: "photo.jpg"), modifiedAt: .init(timeIntervalSince1970: 100)),
            assetEntry("photo.jpg", "image bytes", modifiedAt: .init(timeIntervalSince1970: 100)),
        ])
        try await PresentationDeckSync.pull(from: withImage, into: decks)
        XCTAssertEqual(storedAsset("photo.jpg"), "image bytes")

        // The deck is revised to drop its picture.
        let withoutImage = LampSyncArchive(entries: [
            try deckEntry(imageDeck(id: "a", assetName: nil), modifiedAt: .init(timeIntervalSince1970: 900)),
        ])
        try await PresentationDeckSync.pull(from: withoutImage, into: decks)

        XCTAssertNil(storedAsset("photo.jpg"))
    }

    func testAnImageSharedByTwoDecksSurvivesOneBeingDeleted() async throws {
        var second = imageDeck(id: "b", assetName: "photo.jpg")
        second.title = "Also Pictures"
        let archive = LampSyncArchive(entries: [
            try deckEntry(imageDeck(id: "a", assetName: "photo.jpg"), modifiedAt: .init(timeIntervalSince1970: 100)),
            try deckEntry(second, modifiedAt: .init(timeIntervalSince1970: 100)),
            assetEntry("photo.jpg", "image bytes", modifiedAt: .init(timeIntervalSince1970: 100)),
        ])
        try await PresentationDeckSync.pull(from: archive, into: decks)

        var ledger = LampPresentationDeckDeletionLedger()
        ledger.record("a", at: Date(timeIntervalSince1970: 500))
        try await PresentationDeckSync.pull(
            from: LampSyncArchive(entries: [try ledgerEntry(ledger, modifiedAt: .init(timeIntervalSince1970: 500))]),
            into: decks
        )

        XCTAssertEqual(decks.entries().count, 1)
        XCTAssertEqual(storedAsset("photo.jpg"), "image bytes")
    }

    func testANewerPublishedImageReplacesTheStoredOne() async throws {
        try await PresentationDeckSync.pull(
            from: LampSyncArchive(entries: [
                try deckEntry(imageDeck(id: "a", assetName: "photo.jpg"), modifiedAt: .init(timeIntervalSince1970: 100)),
                assetEntry("photo.jpg", "first", modifiedAt: .init(timeIntervalSince1970: 100)),
            ]),
            into: decks
        )

        try await PresentationDeckSync.pull(
            from: LampSyncArchive(entries: [
                try deckEntry(imageDeck(id: "a", assetName: "photo.jpg"), modifiedAt: .init(timeIntervalSince1970: 100)),
                assetEntry("photo.jpg", "second", modifiedAt: .init(timeIntervalSince1970: 900)),
            ]),
            into: decks
        )

        XCTAssertEqual(storedAsset("photo.jpg"), "second")
    }

    func testLooseFilePullCarriesImages() async throws {
        try writeDeckFile(imageDeck(id: "a", assetName: "photo.jpg"), modifiedAt: .init(timeIntervalSince1970: 100))
        let assetsDirectory = root
            .appendingPathComponent(LampPresentationDeckPortableLayout.assetsDirectoryPath)
        try FileManager.default.createDirectory(at: assetsDirectory, withIntermediateDirectories: true)
        try Data("image bytes".utf8).write(to: assetsDirectory.appendingPathComponent("photo.jpg"))

        let storage = FolderBackedStorage(root: root)
        let changed = try await PresentationDeckSync.pull(from: storage, into: decks).changed
        XCTAssertTrue(changed)
        XCTAssertEqual(storedAsset("photo.jpg"), "image bytes")
    }

    // MARK: - Large files

    /// A deck with a picture whose video is `video`, and a clip from `clip`.
    private func videoDeck(id: String, video: String, clip: String) -> LampPresentationDeck {
        var deck = self.deck(id: id, title: "Moving Pictures")
        let folder = LampPresentationDeckStore.assetsDirectoryName
        var picture = LampPresentationBlock(kind: .image, assetPath: "\(folder)/still.jpg", altText: "A still")
        picture.video = "\(folder)/\(video)"
        var played = LampPresentationBlock(kind: .image, assetPath: "\(folder)/poster.jpg", altText: "A poster")
        played.clip = LampPresentationClip(source: "\(folder)/\(clip)")
        deck.slides.append(LampPresentationSlide(layout: .image, blocks: [picture]))
        deck.slides.append(LampPresentationSlide(layout: .image, blocks: [played]))
        return deck
    }

    private func videoArchive(deckAt: TimeInterval = 100) throws -> LampSyncArchive {
        LampSyncArchive(entries: [
            try deckEntry(videoDeck(id: "a", video: "drift.mov", clip: "talk.mp4"), modifiedAt: .init(timeIntervalSince1970: deckAt)),
            assetEntry("still.jpg", "still", modifiedAt: .init(timeIntervalSince1970: 100)),
            assetEntry("poster.jpg", "poster", modifiedAt: .init(timeIntervalSince1970: 100)),
            assetEntry("drift.mov", "video", modifiedAt: .init(timeIntervalSince1970: 100)),
            assetEntry("talk.mp4", "clip", modifiedAt: .init(timeIntervalSince1970: 100)),
        ])
    }

    @MainActor
    func testFixturePassUsesItsOwnVideoSettingWithoutNotifyingTheApp() async throws {
        let database = try ModuleDatabase(at: root.appendingPathComponent("usermodules.db"))
        let server = LibraryServer()
        await server.seed(LampSyncSettingsStore.path, try LampSyncSettingsBundle().encoded())
        try claimCollections(database)
        try await database.phone.load()
        let suite = TemporaryDefaults()
        try await attemptRecordsMove(database, source: UserModulesFixture.source, suite: suite)
        XCTAssertTrue(database.isSyncClaimed)
        for entry in try videoArchive().entries { await server.seed(entry.path, entry.data) }
        let storage = LibraryServerStorage(server: server, listingDate: Date(timeIntervalSince1970: 100))
        let pass = LibrarySyncPass(
            storage: storage, source: UserModulesFixture.source, database: database, defaults: defaults
        )
        let observer = NotificationCenter.default.addObserver(
            forName: .presentationDecksDidChange, object: nil, queue: nil
        ) { _ in XCTFail("Fixture deck changes reached the app") }
        defer { NotificationCenter.default.removeObserver(observer) }

        defaults.set(false, forKey: PresentationDeckStorage.downloadsLargeFilesKey)
        _ = try await pass.run()
        XCTAssertEqual(storedAsset("still.jpg"), "still")
        XCTAssertNil(storedAsset("drift.mov"))
        defaults.set(true, forKey: PresentationDeckStorage.downloadsLargeFilesKey)
        _ = try await pass.run()
        XCTAssertEqual(storedAsset("drift.mov"), "video")
    }

    func testVideosAndClipsStayOnTheServerByDefault() async throws {
        try await PresentationDeckSync.pull(from: try videoArchive(), into: decks)

        XCTAssertEqual(storedAsset("still.jpg"), "still")
        XCTAssertEqual(storedAsset("poster.jpg"), "poster")
        XCTAssertNil(storedAsset("drift.mov"))
        XCTAssertNil(storedAsset("talk.mp4"))
    }

    func testTheSettingDownloadsEveryDecksVideos() async throws {
        defaults.set(true, forKey: PresentationDeckStorage.downloadsLargeFilesKey)
        try await PresentationDeckSync.pull(from: try videoArchive(), into: decks)

        XCTAssertEqual(storedAsset("drift.mov"), "video")
        XCTAssertEqual(storedAsset("talk.mp4"), "clip")
    }

    func testOneDeckCanDownloadItsOwnVideos() async throws {
        decks.setDownloadsLargeFiles(true, forDeck: "a")
        try await PresentationDeckSync.pull(from: try videoArchive(), into: decks)

        XCTAssertEqual(storedAsset("drift.mov"), "video")
        XCTAssertEqual(storedAsset("talk.mp4"), "clip")
    }

    func testRemovingADecksVideosKeepsItsPicturesAndStopsTheDownload() async throws {
        decks.setDownloadsLargeFiles(true, forDeck: "a")
        try await PresentationDeckSync.pull(from: try videoArchive(), into: decks)
        let entry = try XCTUnwrap(decks.entries().first)
        XCTAssertEqual(decks.heldLargeFiles(of: entry).map(\.name), ["drift.mov", "talk.mp4"])

        try decks.removeDownloadedLargeFiles(forDeck: "a")

        XCTAssertFalse(decks.downloadsLargeFiles(forDeck: "a"))
        XCTAssertNil(storedAsset("drift.mov"))
        XCTAssertNil(storedAsset("talk.mp4"))
        XCTAssertEqual(storedAsset("still.jpg"), "still")
        XCTAssertTrue(decks.heldLargeFiles(of: entry).isEmpty)

        // The next pull leaves them on the server.
        try await PresentationDeckSync.pull(from: try videoArchive(deckAt: 200), into: decks)
        XCTAssertNil(storedAsset("drift.mov"))
    }

    func testTurningTheSettingOffDropsVideosOnTheNextPull() async throws {
        defaults.set(true, forKey: PresentationDeckStorage.downloadsLargeFilesKey)
        try await PresentationDeckSync.pull(from: try videoArchive(), into: decks)
        XCTAssertEqual(storedAsset("drift.mov"), "video")

        defaults.set(false, forKey: PresentationDeckStorage.downloadsLargeFilesKey)
        try await PresentationDeckSync.pull(from: try videoArchive(), into: decks)

        XCTAssertNil(storedAsset("drift.mov"))
        XCTAssertEqual(storedAsset("still.jpg"), "still")
    }

    // MARK: - Dates from iCloud

    func testANewerDeckStillInICloudReplacesTheHeldOne() async throws {
        let icloud = try StagedICloud()
        let path = "\(LampPresentationDeckPortableLayout.directoryPath)/a.lampdeck"
        try icloud.place(path, try encoded(deck(id: "a", title: "First")), date: Date(timeIntervalSince1970: 100))
        try await PresentationDeckSync.pull(from: icloud.storage, into: decks)
        XCTAssertEqual(decks.entries().first?.deck.title, "First")

        // Another device's newer copy, not yet downloaded here: the listing
        // has no date for it.
        try icloud.evict(path, try encoded(deck(id: "a", title: "Second")), date: Date(timeIntervalSince1970: 200))
        let outcome = try await PresentationDeckSync.pull(from: icloud.storage, into: decks)

        XCTAssertTrue(outcome.changed)
        XCTAssertTrue(outcome.unfetched.isEmpty)
        XCTAssertEqual(decks.entries().first?.deck.title, "Second")
        XCTAssertEqual(decks.entries().first?.modifiedAt, Date(timeIntervalSince1970: 200))
    }

    func testADeckInICloudSavedAfterItsDeletionIsKept() async throws {
        let icloud = try StagedICloud()
        let directory = LampPresentationDeckPortableLayout.directoryPath
        var ledger = LampPresentationDeckDeletionLedger()
        ledger.record("again", at: Date(timeIntervalSince1970: 150))
        ledger.record("gone", at: Date(timeIntervalSince1970: 150))
        try icloud.evict("\(directory)/again.lampdeck", try encoded(deck(id: "again", title: "Made Again")), date: Date(timeIntervalSince1970: 200))
        try icloud.evict("\(directory)/gone.lampdeck", try encoded(deck(id: "gone", title: "Deleted")), date: Date(timeIntervalSince1970: 100))

        try await PresentationDeckSync.pull(from: icloud.storage, deletions: try ledger.encoded(), into: decks)

        XCTAssertEqual(decks.entries().map(\.deck.title), ["Made Again"])
    }

    /// The iCloud read dates its bytes by core's coordinated copy, which
    /// has to keep its source's date.
    func testCoresICloudReadKeepsTheFilesDate() async throws {
        let icloud = try StagedICloud()
        try icloud.place("Some/file.txt", Data("bytes".utf8), date: Date(timeIntervalSince1970: 1_234))
        let copy = root.appendingPathComponent("copy.txt")
        let file = try await icloud.storage.store.read(path: "Some/file.txt", into: copy)
        XCTAssertEqual(
            try XCTUnwrap(file).url.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate,
            Date(timeIntervalSince1970: 1_234)
        )
    }

    func testAnUndatedReadLeavesTheHeldDeckAlone() async throws {
        try writeDeckFile(deck(id: "a", title: "Held"), modifiedAt: .init(timeIntervalSince1970: 100))
        let storage = FolderBackedStorage(root: root)
        try await PresentationDeckSync.pull(from: storage, into: decks)
        try writeDeckFile(deck(id: "a", title: "Undated"), modifiedAt: .init(timeIntervalSince1970: 900))

        storage.listsUndated = true
        let outcome = try await PresentationDeckSync.pull(from: storage, into: decks)

        XCTAssertEqual(decks.entries().first?.deck.title, "Held")
        XCTAssertEqual(outcome.unfetched, [], "trying again wouldn't date it")
    }

    /// As a server that sends no dates: what isn't held here is still taken.
    func testAnUndatedDeckNothingHoldsIsTaken() async throws {
        try writeDeckFile(deck(id: "a", title: "Undated"), modifiedAt: .init(timeIntervalSince1970: 900))
        let storage = FolderBackedStorage(root: root)
        storage.listsUndated = true

        let outcome = try await PresentationDeckSync.pull(from: storage, into: decks)

        XCTAssertEqual(decks.entries().map(\.deck.title), ["Undated"])
        XCTAssertEqual(outcome.unfetched, [])
    }

    // MARK: - What a pull couldn't fetch

    /// Publishes `videoDeck` and its files as loose files, as iCloud has them.
    private func publishVideoDeck() throws -> FolderBackedStorage {
        try writeDeckFile(videoDeck(id: "a", video: "drift.mov", clip: "talk.mp4"), modifiedAt: .init(timeIntervalSince1970: 100))
        let assets = root.appendingPathComponent(LampPresentationDeckPortableLayout.assetsDirectoryPath)
        try FileManager.default.createDirectory(at: assets, withIntermediateDirectories: true)
        for (name, contents) in [("still.jpg", "still"), ("poster.jpg", "poster"), ("drift.mov", "video"), ("talk.mp4", "clip")] {
            let url = assets.appendingPathComponent(name)
            try Data(contents.utf8).write(to: url)
            try FileManager.default.setAttributes([.modificationDate: Date(timeIntervalSince1970: 100)], ofItemAtPath: url.path)
        }
        return FolderBackedStorage(root: root)
    }

    private var clipPath: String { "\(LampPresentationDeckPortableLayout.assetsDirectoryPath)/talk.mp4" }

    func testAWantedClipThatCantBeReadIsLeftForTheNextPull() async throws {
        defaults.set(true, forKey: PresentationDeckStorage.downloadsLargeFilesKey)
        let storage = try publishVideoDeck()
        storage.failingReads = [clipPath]

        let outcome = try await PresentationDeckSync.pull(from: storage, into: decks)

        XCTAssertEqual(outcome.unfetched, [clipPath])
        XCTAssertEqual(decks.entries().count, 1)
        XCTAssertEqual(storedAsset("drift.mov"), "video")
        XCTAssertNil(storedAsset("talk.mp4"))

        storage.failingReads = []
        let retried = try await PresentationDeckSync.pull(from: storage, into: decks)
        XCTAssertTrue(retried.unfetched.isEmpty)
        XCTAssertEqual(storedAsset("talk.mp4"), "clip")
    }

    func testAFileNoOneEverHadIsNotWaitedFor() async throws {
        defaults.set(true, forKey: PresentationDeckStorage.downloadsLargeFilesKey)
        let storage = try publishVideoDeck()
        try FileManager.default.removeItem(at: root.appendingPathComponent(clipPath))

        let outcome = try await PresentationDeckSync.pull(from: storage, libraryHas: { _ in false }, into: decks)

        XCTAssertTrue(outcome.unfetched.isEmpty)
    }

    func testAFileTheLibraryRecordsButDoesNotListYetIsWaitedFor() async throws {
        defaults.set(true, forKey: PresentationDeckStorage.downloadsLargeFilesKey)
        let storage = try publishVideoDeck()
        try FileManager.default.removeItem(at: root.appendingPathComponent(clipPath))
        let clipPath = self.clipPath

        let outcome = try await PresentationDeckSync.pull(from: storage, libraryHas: { $0 == clipPath }, into: decks)

        XCTAssertEqual(outcome.unfetched, [clipPath])
    }

    func testAnAssetListingThatFailsIsReportedNotTakenAsEmpty() async throws {
        let storage = try publishVideoDeck()
        storage.failingLists = [LampPresentationDeckPortableLayout.assetsDirectoryPath]

        let outcome = try await PresentationDeckSync.pull(from: storage, into: decks)

        XCTAssertEqual(outcome.unfetched, [LampPresentationDeckPortableLayout.assetsDirectoryPath])
        XCTAssertEqual(decks.entries().count, 1)
    }

    func testADeckThatCantBeReadIsLeftForLaterButOneThatWontDecodeIsNot() async throws {
        try writeDeckFile(deck(id: "a", title: "Unreadable"), modifiedAt: .init(timeIntervalSince1970: 100))
        let directory = root.appendingPathComponent(LampPresentationDeckPortableLayout.directoryPath)
        try Data("not a deck".utf8).write(to: directory.appendingPathComponent("broken.lampdeck"))
        let storage = FolderBackedStorage(root: root)
        storage.failingReads = ["\(LampPresentationDeckPortableLayout.directoryPath)/a.lampdeck"]

        let outcome = try await PresentationDeckSync.pull(from: storage, into: decks)

        XCTAssertEqual(outcome.unfetched, ["\(LampPresentationDeckPortableLayout.directoryPath)/a.lampdeck"])
    }

    func testRetriesWaitLongerEachTimeThenStop() {
        let start = Date(timeIntervalSince1970: 1_000)
        var retry = PresentationDeckSync.Retry()
        XCTAssertFalse(retry.claim(now: start))

        retry.record(["x"], now: start)
        XCTAssertFalse(retry.claim(now: start.addingTimeInterval(59)))
        XCTAssertTrue(retry.claim(now: start.addingTimeInterval(60)))
        // Claimed, the next delay runs from the claim, whether or not a pull
        // follows; the same set recorded again leaves it.
        retry.record(["x"], now: start.addingTimeInterval(61))
        XCTAssertFalse(retry.claim(now: start.addingTimeInterval(60 + 299)))
        XCTAssertTrue(retry.claim(now: start.addingTimeInterval(60 + 300)))
        XCTAssertFalse(retry.claim(now: start.addingTimeInterval(360 + 899)))
        XCTAssertTrue(retry.claim(now: start.addingTimeInterval(360 + 900)))
        XCTAssertFalse(retry.claim(now: start.addingTimeInterval(100_000)))
    }

    func testRetriesStartAgainForSomethingNewOrOnAReset() {
        let start = Date(timeIntervalSince1970: 1_000)
        var retry = PresentationDeckSync.Retry()
        retry.record(["x"], now: start)
        XCTAssertTrue(retry.claim(now: start.addingTimeInterval(60)))

        retry.record(["x", "y"], now: start.addingTimeInterval(100))
        XCTAssertFalse(retry.claim(now: start.addingTimeInterval(159)))
        XCTAssertTrue(retry.claim(now: start.addingTimeInterval(160)))

        retry.reset(now: start.addingTimeInterval(200))
        XCTAssertTrue(retry.claim(now: start.addingTimeInterval(260)))

        retry.record([], now: start.addingTimeInterval(300))
        XCTAssertFalse(retry.claim(now: start.addingTimeInterval(100_000)))
    }

    func testADeckNamingAFileOutsideTheLibraryIsRejected() async throws {
        var deck = self.deck(id: "evil", title: "Nasty")
        deck.slides.append(
            LampPresentationSlide(
                layout: .image,
                blocks: [
                    LampPresentationBlock(
                        kind: .image,
                        assetPath: "../../../../../../etc/passwd",
                        altText: "Nothing good"
                    ),
                ]
            )
        )
        let data = try JSONEncoder().encode(deck)
        let archive = LampSyncArchive(entries: [
            LampSyncArchive.Entry(
                path: "\(LampPresentationDeckPortableLayout.directoryPath)/evil.lampdeck",
                data: data,
                modifiedAt: Date(timeIntervalSince1970: 100)
            ),
        ])

        let pulled6 = try await PresentationDeckSync.pull(from: archive, into: decks)
        XCTAssertFalse(pulled6)
        XCTAssertTrue(decks.entries().isEmpty)
    }

    // MARK: - Local import

    func testImportKeepsADeckOnThisDevice() async throws {
        let source = root.appendingPathComponent("shared.lampdeck")
        try encoded(deck(id: "a", title: "Borrowed")).write(to: source)

        try decks.importDeck(from: source)

        let entries = decks.entries()
        XCTAssertEqual(entries.map(\.deck.title), ["Borrowed"])
        XCTAssertEqual(entries.first?.origin, .imported)
    }

    func testImportRejectsAnInvalidDeck() async throws {
        let source = root.appendingPathComponent("broken.lampdeck")
        try Data("{}".utf8).write(to: source)

        XCTAssertThrowsError(try decks.importDeck(from: source))
        XCTAssertTrue(decks.entries().isEmpty)
    }

    func testAPublishedDeckWinsOverAnImportedCopyOfIt() async throws {
        let source = root.appendingPathComponent("shared.lampdeck")
        try encoded(deck(id: "a", title: "Imported Copy")).write(to: source)
        try decks.importDeck(from: source)

        let archive = LampSyncArchive(entries: [
            try deckEntry(deck(id: "a", title: "Published Copy"), modifiedAt: .init(timeIntervalSince1970: 100)),
        ])
        try await PresentationDeckSync.pull(from: archive, into: decks)

        let entries = decks.entries()
        XCTAssertEqual(entries.count, 1)
        XCTAssertEqual(entries.first?.deck.title, "Published Copy")
        XCTAssertEqual(entries.first?.origin, .synced)
    }

    func testSyncDoesNotRemoveAnImportedDeck() async throws {
        let source = root.appendingPathComponent("local.lampdeck")
        try encoded(deck(id: "local", title: "Mine")).write(to: source)
        try decks.importDeck(from: source)

        var ledger = LampPresentationDeckDeletionLedger()
        ledger.record("local", at: Date(timeIntervalSince1970: 9_000))
        let archive = LampSyncArchive(entries: [
            try ledgerEntry(ledger, modifiedAt: .init(timeIntervalSince1970: 9_000)),
        ])

        try await PresentationDeckSync.pull(from: archive, into: decks)
        XCTAssertEqual(decks.entries().map(\.deck.title), ["Mine"])
    }

    func testRemovingAnImportedDeck() async throws {
        let source = root.appendingPathComponent("local.lampdeck")
        try encoded(deck(id: "local", title: "Mine")).write(to: source)
        try decks.importDeck(from: source)

        try decks.removeImportedDeck(id: "local")
        XCTAssertTrue(decks.entries().isEmpty)
    }

    // MARK: - Deleting a synced deck

    private let source = "https://decks.example/dav|reader"

    /// Decks as a server holds them, in a folder of their own.
    private func library(_ held: [(deck: LampPresentationDeck, at: TimeInterval)]) throws -> (storage: FolderBackedStorage, root: URL) {
        let folder = root.appendingPathComponent("server-\(UUID().uuidString)", isDirectory: true)
        let directory = folder.appendingPathComponent(LampPresentationDeckPortableLayout.directoryPath)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        for (deck, at) in held {
            let url = directory.appendingPathComponent(decks.syncedStore.deckFileURL(for: deck.id).lastPathComponent)
            try encoded(deck).write(to: url)
            try FileManager.default.setAttributes([.modificationDate: Date(timeIntervalSince1970: at)], ofItemAtPath: url.path)
        }
        return (FolderBackedStorage(root: folder), folder)
    }

    private func serve(_ name: String, in root: URL) throws {
        let assets = root.appendingPathComponent(LampPresentationDeckPortableLayout.assetsDirectoryPath)
        try FileManager.default.createDirectory(at: assets, withIntermediateDirectories: true)
        try Data(name.utf8).write(to: assets.appendingPathComponent(name))
    }

    private func delete(_ id: String, source: String?, at now: Date = Date()) throws {
        try decks.deleteSyncedDeck(id: id, savedAt: savedDate(id), source: source, at: now) { _ in }
    }

    /// When the synced copy here was saved, as a list just read shows it.
    private func savedDate(_ id: String) -> Date? {
        try? FileManager.default.attributesOfItem(
            atPath: decks.syncedStore.deckFileURL(for: id).path
        )[.modificationDate] as? Date
    }

    private func setLocked(_ locked: Bool, _ id: String, in store: LampPresentationDeckStore) throws {
        try FileManager.default.setAttributes([.immutable: locked], ofItemAtPath: store.deckFileURL(for: id).path)
    }

    private func deletion(of entry: PresentationDeckEntry, source: String?) -> DeckDeletion {
        DeckDeletion(deckID: entry.id, title: entry.title, savedAt: entry.modifiedAt, source: source, wording: .init(
            deck: entry.title, isFromWriting: false, writing: nil, isSynced: source != nil, device: "iPhone"
        ))
    }

    private func recorded(_ source: String) throws -> [String] {
        try LampPresentationDeckSync.deletions(in: root, mirroring: source).deletedAt.keys.sorted()
    }

    @MainActor private func deckPass() async throws -> (pass: LibrarySyncPass, server: LibraryServer) {
        let database = try ModuleDatabase(at: root.appendingPathComponent("usermodules.db"))
        let server = LibraryServer()
        await server.seed(LampSyncSettingsStore.path, try LampSyncSettingsBundle().encoded())
        try claimCollections(database)
        try await database.phone.load()
        let suite = TemporaryDefaults()
        try await attemptRecordsMove(database, source: UserModulesFixture.source, suite: suite)
        let storage = LibraryServerStorage(server: server, listingDate: Date(timeIntervalSince1970: 100))
        return (LibrarySyncPass(storage: storage, source: UserModulesFixture.source, database: database, defaults: defaults), server)
    }

    private func published(_ server: LibraryServer) async throws -> [String] {
        let file = await server.file(LampSyncSettingsStore.path)
        let bundle = try LampSyncSettingsBundle.decode(XCTUnwrap(file).data)
        return bundle.deckDeletions.map { LampPresentationDeckDeletionLedger.decoded(from: $0).deletedAt.keys.sorted() } ?? []
    }

    @MainActor
    func testADeckDeletedHereIsPublishedByTheNextPass() async throws {
        let (pass, server) = try await deckPass()
        let path = "\(LampPresentationDeckPortableLayout.directoryPath)/a.lampdeck"
        await server.seed(path, try encoded(deck(id: "a", title: "Living Hope")))
        _ = try await pass.run()
        XCTAssertEqual(decks.entries().map(\.id), ["a"])

        try delete("a", source: UserModulesFixture.source)
        // Made at a server this pass isn't for, so it stays home.
        try decks.syncedStore.save(deck(id: "elsewhere", title: "Elsewhere"))
        XCTAssertTrue(try LampPresentationDeckSync.deleteDeck("elsewhere", in: root, mirroring: "another server"))
        XCTAssertEqual(decks.entries().map(\.id), [])
        _ = try await pass.run()

        let deletions = try await published(server)
        XCTAssertEqual(deletions, ["a"])
        XCTAssertEqual(decks.entries().map(\.id), [])
        let held = await server.file(path)
        XCTAssertNotNil(held, "A Mac takes the file away")
    }

    @MainActor
    func testAnOfflineDeletionCountsAsLocalWork() async throws {
        let (pass, server) = try await deckPass()
        await server.seed("\(LampPresentationDeckPortableLayout.directoryPath)/a.lampdeck", try encoded(deck(id: "a", title: "Living Hope")))
        for _ in 0..<2 { _ = try await pass.run() }
        let before = await pass.hasLocalWork()
        XCTAssertFalse(before)

        try delete("a", source: UserModulesFixture.source)
        let waiting = await pass.hasLocalWork()
        XCTAssertTrue(waiting)
        _ = try await pass.run()
        let after = await pass.hasLocalWork()
        XCTAssertFalse(after)
    }

    func testADeckDeletedHereStaysGoneWhenThePullHasOnlyTheServersCopy() async throws {
        let (storage, _) = try library([(deck(id: "a", title: "Living Hope"), 100), (deck(id: "b", title: "Advent"), 100)])
        try await PresentationDeckSync.pull(from: storage, source: source, into: decks)
        try delete("a", source: source)

        let outcome = try await PresentationDeckSync.pull(from: storage, source: source, into: decks)

        XCTAssertEqual(decks.entries().map(\.id), ["b"])
        XCTAssertFalse(outcome.changed)
        // The record is this server's alone.
        try await PresentationDeckSync.pull(from: storage, source: "another server", into: decks)
        XCTAssertEqual(decks.entries().map(\.id), ["b", "a"])
    }

    func testADeckDeletedWhileAPullFetchesIsNotWrittenBack() async throws {
        let (storage, folder) = try library([(imageDeck(id: "a", assetName: "photo.jpg"), 100)])
        try serve("photo.jpg", in: folder)
        try await PresentationDeckSync.pull(from: storage, source: source, into: decks)
        // A newer copy, so this pull means to write the deck.
        let newer = try library([(imageDeck(id: "a", assetName: "new.jpg"), 200)])
        try serve("new.jpg", in: newer.root)
        newer.storage.whileReading["\(LampPresentationDeckPortableLayout.assetsDirectoryPath)/new.jpg"] = {
            do { try self.delete("a", source: self.source) } catch { XCTFail("\(error)") }
        }

        try await PresentationDeckSync.pull(from: newer.storage, source: source, into: decks)

        XCTAssertTrue(newer.storage.whileReading.isEmpty)
        XCTAssertEqual(decks.entries().map(\.id), [])
        XCTAssertNil(storedAsset("new.jpg"), "fetched for a deck that went")
    }

    func testADeckEditedAfterItsDeletionHereComesBack() async throws {
        let (storage, _) = try library([(deck(id: "a", title: "First"), 100)])
        try await PresentationDeckSync.pull(from: storage, source: source, into: decks)
        try delete("a", source: source, at: Date(timeIntervalSince1970: 500))
        let edited = try library([(deck(id: "a", title: "Edited"), 501)])

        try await PresentationDeckSync.pull(from: edited.storage, source: source, into: decks)

        XCTAssertEqual(decks.entries().map(\.title), ["Edited"])
    }

    func testDeletingADeckClearsItsVideoChoiceItsVideosAndTheCopyOpenedHere() async throws {
        let writing = Data("The writing".utf8)
        try writing.write(to: root.appendingPathComponent("writing.md"))
        var gone = videoDeck(id: "gone", video: "drift.mov", clip: "talk.mp4")
        gone.source = .init(kind: .writing, id: "w")
        // Another deck keeps the clip and one picture.
        var kept = videoDeck(id: "kept", video: "own.mov", clip: "talk.mp4")
        kept.slides.removeAll { $0.blocks.contains { $0.assetPath?.hasSuffix("still.jpg") == true } }
        let (storage, folder) = try library([(gone, 100), (kept, 100)])
        for name in ["still.jpg", "poster.jpg", "drift.mov", "talk.mp4"] { try serve(name, in: folder) }
        for id in ["gone", "kept"] { decks.setDownloadsLargeFiles(true, forDeck: id) }
        try await PresentationDeckSync.pull(from: storage, source: source, into: decks)
        XCTAssertEqual(decks.syncedAssetCount(), 4)
        try decks.importedStore.save(gone)

        let told = expectation(forNotification: .presentationDecksDidChange, object: nil)
        told.assertForOverFulfill = false
        var evicted: Set<String> = []
        try decks.deleteSyncedDeck(id: "gone", savedAt: savedDate("gone"), source: source) { evicted = $0 }

        XCTAssertEqual(decks.entries().map(\.id), ["kept"], "the copy opened here goes too")
        XCTAssertEqual(decks.decksDownloadingLarge, ["kept"])
        XCTAssertEqual(evicted, ["drift.mov"], "iCloud's copy of a file another deck wants stays")
        XCTAssertNil(storedAsset("drift.mov"))
        XCTAssertNil(storedAsset("still.jpg"))
        XCTAssertEqual(storedAsset("talk.mp4"), "talk.mp4")
        XCTAssertEqual(storedAsset("poster.jpg"), "poster.jpg")
        XCTAssertEqual(try Data(contentsOf: root.appendingPathComponent("writing.md")), writing)
        XCTAssertEqual(try recorded(source), ["gone"])
        await fulfillment(of: [told], timeout: 5)
    }

    func testWithSyncOffADeckIsRemovedHereAndNothingIsRecorded() async throws {
        let (storage, _) = try library([(deck(id: "a", title: "Living Hope"), 100)])
        try await PresentationDeckSync.pull(from: storage, source: source, into: decks)
        try decks.importedStore.save(deck(id: "a", title: "Opened here"))
        let before = try FileManager.default.contentsOfDirectory(atPath: decks.syncedStore.decksDirectoryURL.path)
        XCTAssertEqual(before, ["a.lampdeck"])

        try delete("a", source: nil)

        XCTAssertEqual(decks.entries().map(\.id), [])
        let after = try FileManager.default.contentsOfDirectory(atPath: decks.syncedStore.decksDirectoryURL.path)
        XCTAssertEqual(after, [])
        // Sync on again: the server's copy comes back.
        try await PresentationDeckSync.pull(from: storage, source: source, into: decks)
        XCTAssertEqual(decks.entries().map(\.title), ["Living Hope"])
    }

    /// Recorded, and stopped before the deck went. The server can't be
    /// reached, so nothing but the finish can take it away.
    func testAStoppedDeletionIsFinishedAtTheNextPull() async throws {
        let (storage, _) = try library([(deck(id: "a", title: "Living Hope"), 100)])
        try await PresentationDeckSync.pull(from: storage, source: source, into: decks)
        try decks.importedStore.save(deck(id: "a", title: "Opened here"))
        let copy = decks.syncedStore.deckFileURL(for: "a")
        let bytes = try Data(contentsOf: copy)
        try LampPresentationDeckSync.deleteDeck("a", in: root, mirroring: source)
        try bytes.write(to: copy)
        try FileManager.default.setAttributes([.modificationDate: Date(timeIntervalSince1970: 100)], ofItemAtPath: copy.path)
        XCTAssertEqual(decks.entries().map(\.origin), [.synced])
        storage.failingLists = [LampPresentationDeckPortableLayout.directoryPath]

        do {
            try await PresentationDeckSync.pull(from: storage, source: source, into: decks)
            XCTFail("The server couldn't be reached")
        } catch { }
        XCTAssertEqual(decks.entries().map(\.id), [])

        // The same again, with a copy opened here since the deletion.
        try bytes.write(to: copy)
        try FileManager.default.setAttributes([.modificationDate: Date(timeIntervalSince1970: 100)], ofItemAtPath: copy.path)
        try decks.importedStore.save(deck(id: "a", title: "Opened since"))
        XCTAssertTrue(decks.finishDeletions(mirroring: source))
        XCTAssertEqual(decks.entries().map(\.title), ["Opened since"])
    }

    /// A deletion that can't be recorded leaves all of it undone.
    func testADeletionThatCantBeRecordedChangesNothing() async throws {
        let (storage, folder) = try library([(videoDeck(id: "a", video: "drift.mov", clip: "talk.mp4"), 100)])
        for name in ["drift.mov", "talk.mp4"] { try serve(name, in: folder) }
        decks.setDownloadsLargeFiles(true, forDeck: "a")
        try await PresentationDeckSync.pull(from: storage, source: source, into: decks)
        try decks.importedStore.save(deck(id: "a", title: "Opened here"))
        let folderPath = decks.syncedStore.decksDirectoryURL.path
        try FileManager.default.setAttributes([.posixPermissions: 0o555], ofItemAtPath: folderPath)
        defer { try? FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: folderPath) }

        XCTAssertThrowsError(try decks.deleteSyncedDeck(id: "a", savedAt: savedDate("a"), source: source) { _ in XCTFail("evicted") })

        XCTAssertEqual(decks.entries().map(\.origin), [.synced])
        XCTAssertNotNil(try decks.importedStore.deck(id: "a"))
        XCTAssertEqual(decks.decksDownloadingLarge, ["a"])
        XCTAssertEqual(storedAsset("drift.mov"), "drift.mov")
    }

    /// Each reason core won't delete a deck leaves it, all that goes with it
    /// and the record of deletions as they were.
    func testEachRefusalKeepsTheDeckAndSaysWhy() async throws {
        typealias Refusal = LampPresentationDeckSync.MirrorDeletionRefusal
        let (storage, folder) = try library([
            (videoDeck(id: "a", video: "drift.mov", clip: "talk.mp4"), 100), (deck(id: "b", title: "Gone"), 100),
        ])
        for name in ["drift.mov", "talk.mp4"] { try serve(name, in: folder) }
        decks.setDownloadsLargeFiles(true, forDeck: "a")
        try await PresentationDeckSync.pull(from: storage, source: source, into: decks)
        try decks.importedStore.save(deck(id: "a", title: "Opened here"))
        try delete("b", source: source)
        let copy = decks.syncedStore.deckFileURL(for: "a"), bytes = try Data(contentsOf: copy)
        let record = try XCTUnwrap(FileManager.default.contentsOfDirectory(
            at: decks.syncedStore.decksDirectoryURL, includingPropertiesForKeys: nil
        ).first { $0.lastPathComponent.hasPrefix("deleted-decks-") })
        let kept = try Data(contentsOf: record), now = Date()

        for (stored, saved, deletions, refusal, sentence) in [
            (try encoded(deck(id: "other", title: "Another")), 100, kept, Refusal.unconfirmedFile,
             "Lamp couldn’t confirm which presentation is stored here, so nothing was deleted."),
            (bytes, now.timeIntervalSince1970 + 60, kept, .datedAhead,
             "This presentation was saved with a date later than this device’s clock, so it can’t be deleted yet."),
            (bytes, 100, Data("not a record".utf8), .unreadableRecord,
             "Lamp couldn’t read its list of deleted presentations, so nothing was deleted."),
            (bytes, 100, Data(#"{"schemaVersion": 99}"#.utf8), .unreadableRecord,
             "Lamp couldn’t read its list of deleted presentations, so nothing was deleted."),
        ] {
            try stored.write(to: copy)
            try FileManager.default.setAttributes([.modificationDate: Date(timeIntervalSince1970: saved)], ofItemAtPath: copy.path)
            try deletions.write(to: record)

            XCTAssertThrowsError(try decks.deleteSyncedDeck(id: "a", savedAt: savedDate("a"), source: source, at: now) { _ in XCTFail("evicted") }) {
                XCTAssertEqual($0 as? Refusal, refusal)
                XCTAssertEqual(DeckProblem.notDeleted("Advent", $0), DeckProblem(title: "Couldn’t Delete “Advent”", message: sentence))
            }

            XCTAssertEqual(try Data(contentsOf: copy), stored, sentence)
            XCTAssertEqual(try Data(contentsOf: record), deletions, sentence)
            XCTAssertNotNil(try decks.importedStore.deck(id: "a"), sentence)
            XCTAssertEqual(decks.decksDownloadingLarge, ["a"], sentence)
            XCTAssertEqual(storedAsset("drift.mov"), "drift.mov", sentence)
        }
    }

    /// Another deck's file can have the name each of these would.
    func testADeckThatCantBeDeletedHereIsRefusedWithSyncOnOrOff() throws {
        let sentence = "This presentation can’t be deleted on this device."
        for id in ["a/b", "a_b", "deck", "café", String(repeating: "a", count: 96)] {
            for store in [decks.syncedStore, decks.importedStore] { try store.save(deck(id: id, title: "Advent")) }
            decks.setDownloadsLargeFiles(true, forDeck: id)
            let before = try [decks.syncedStore, decks.importedStore].map { try Data(contentsOf: $0.deckFileURL(for: id)) }

            XCTAssertEqual(
                DeckProblem.refusal(toDelete: id, titled: "Advent"),
                DeckProblem(title: "Couldn’t Delete “Advent”", message: sentence), "said in place of the question"
            )
            for source in [source, nil] {
                XCTAssertThrowsError(try delete(id, source: source), id) {
                    XCTAssertEqual(DeckProblem.notDeleted("Advent", $0).message, sentence)
                }
            }

            let after = try [decks.syncedStore, decks.importedStore].map { try Data(contentsOf: $0.deckFileURL(for: id)) }
            XCTAssertEqual(after, before, id)
            XCTAssertEqual(decks.decksDownloadingLarge, [id])
            let files = try FileManager.default.contentsOfDirectory(atPath: decks.syncedStore.decksDirectoryURL.path)
            XCTAssertEqual(files, [decks.syncedStore.deckFileURL(for: id).lastPathComponent], "nothing recorded")
            for store in [decks.syncedStore, decks.importedStore] { try FileManager.default.removeItem(at: store.deckFileURL(for: id)) }
            decks.setDownloadsLargeFiles(false, forDeck: id)
        }
        XCTAssertNil(DeckProblem.refusal(toDelete: "0FAF4E83-a", titled: "Advent"))
    }

    /// Another device's deletion, or anything else, took it while it was
    /// still listed.
    func testDeletingADeckThatHasGoneRecordsNothingAndClearsWhatWasKeptForIt() async throws {
        let (storage, _) = try library([(deck(id: "a", title: "Living Hope"), 100)])
        try await PresentationDeckSync.pull(from: storage, source: source, into: decks)
        try decks.importedStore.save(deck(id: "a", title: "Opened here"))
        decks.setDownloadsLargeFiles(true, forDeck: "a")
        try FileManager.default.removeItem(at: decks.syncedStore.deckFileURL(for: "a"))

        let ended = try decks.deleteSyncedDeck(id: "a", savedAt: savedDate("a"), source: source) { _ in }

        XCTAssertNil(DeckProblem.unfinished("Advent", ended, device: "iPhone"))
        XCTAssertEqual(try recorded(source), [])
        XCTAssertEqual(decks.entries().map(\.id), [])
        XCTAssertEqual(decks.decksDownloadingLarge, [])
    }

    /// Recorded, so it's sent and it goes: the person isn't told it was kept.
    func testADeckWhoseFileCantBeRemovedYetIsSaidToGoLater() async throws {
        let (storage, _) = try library([(deck(id: "a", title: "Living Hope"), 100)])
        try await PresentationDeckSync.pull(from: storage, source: source, into: decks)
        try decks.importedStore.save(deck(id: "a", title: "Opened here"))
        decks.setDownloadsLargeFiles(true, forDeck: "a")
        let copy = decks.syncedStore.deckFileURL(for: "a").path
        try FileManager.default.setAttributes([.immutable: true], ofItemAtPath: copy)
        defer { try? FileManager.default.setAttributes([.immutable: false], ofItemAtPath: copy) }

        let ended = try decks.deleteSyncedDeck(id: "a", savedAt: savedDate("a"), source: source) { _ in }

        XCTAssertEqual(DeckProblem.unfinished("Advent", ended, device: "iPhone"), DeckProblem(
            title: "“Advent” Will Be Removed Later",
            message: "Your other devices delete it when they sync. Lamp couldn’t remove it from this iPhone yet, and will try again."
        ))
        XCTAssertEqual(try recorded(source), ["a"])
        XCTAssertEqual(decks.entries().map(\.origin), [.synced])

        try FileManager.default.setAttributes([.immutable: false], ofItemAtPath: copy)
        XCTAssertTrue(decks.finishDeletions(mirroring: source))
        XCTAssertEqual(decks.entries().map(\.id), [])
        XCTAssertEqual(decks.decksDownloadingLarge, [])
    }

    func testACopyOpenedHereThatCantBeRemovedIsSaidToStay() async throws {
        let (storage, _) = try library([(deck(id: "a", title: "Living Hope"), 100)])
        for source in [source, nil] {
            try await PresentationDeckSync.pull(from: storage, source: "another server", into: decks)
            try decks.importedStore.save(deck(id: "a", title: "Opened here"))
            let copy = decks.importedStore.deckFileURL(for: "a").path
            try FileManager.default.setAttributes([.immutable: true], ofItemAtPath: copy)
            defer { try? FileManager.default.setAttributes([.immutable: false], ofItemAtPath: copy) }

            let ended = try decks.deleteSyncedDeck(id: "a", savedAt: savedDate("a"), source: source) { _ in }

            let said = DeckProblem.unfinished("Advent", ended, device: "iPhone")
            XCTAssertEqual(said?.title, "“Advent” Is Still on This iPhone")
            XCTAssertEqual(said?.message.hasPrefix("The synced deck was removed, but not the copy opened on this iPhone. "), true)
            XCTAssertEqual(decks.entries().map(\.origin), [.imported])
        }
    }

    /// The copy asked about is the one shown, not one a pull brought since.
    func testADeckChangedSinceItWasShownIsKept() async throws {
        for source in [source, nil] {
            let (storage, _) = try library([(deck(id: "a", title: "Draft"), 100.123)])
            try await PresentationDeckSync.pull(from: storage, source: "another server", into: decks)
            let shown = try XCTUnwrap(decks.entries().first)
            try decks.importedStore.save(deck(id: "a", title: "Opened here"))
            decks.setDownloadsLargeFiles(true, forDeck: "a")
            let newer = try library([(deck(id: "a", title: "Easter"), 200)])
            try await PresentationDeckSync.pull(from: newer.storage, source: "another server", into: decks)

            XCTAssertThrowsError(try decks.deleteSyncedDeck(id: "a", savedAt: shown.modifiedAt, source: source) { _ in }) {
                XCTAssertEqual(DeckProblem.notDeleted("Draft", $0), DeckProblem(
                    title: "Couldn’t Delete “Draft”",
                    message: "“Draft” was changed while you were deciding. Look at it again before you delete it."
                ))
            }

            XCTAssertEqual(decks.entries().map(\.title), ["Easter"])
            XCTAssertEqual(try recorded(self.source), [])
            XCTAssertNotNil(try decks.importedStore.deck(id: "a"))
            XCTAssertEqual(decks.decksDownloadingLarge, ["a"])

            let now = try XCTUnwrap(decks.entries().first)
            XCTAssertEqual(try decks.deleteSyncedDeck(id: "a", savedAt: now.modifiedAt, source: source) { _ in }, .done)
            XCTAssertEqual(decks.entries().map(\.id), [])
            try? FileManager.default.removeItem(at: decks.syncedStore.decksDirectoryURL)
        }
    }

    func testAQuestionIsDroppedOnceItsDeckHasChangedOrGone() async throws {
        let (storage, _) = try library([(deck(id: "a", title: "Draft"), 100)])
        try await PresentationDeckSync.pull(from: storage, source: source, into: decks)
        let asked = deletion(of: try XCTUnwrap(decks.entries().first), source: source)
        XCTAssertTrue(asked.isAboutOne(of: decks.entries()))
        let newer = try library([(deck(id: "a", title: "Easter"), 200)])
        try await PresentationDeckSync.pull(from: newer.storage, source: source, into: decks)
        XCTAssertFalse(asked.isAboutOne(of: decks.entries()), "changed")

        try FileManager.default.removeItem(at: decks.syncedStore.deckFileURL(for: "a"))
        XCTAssertFalse(asked.isAboutOne(of: decks.entries()), "gone")
        // Only a copy opened here is left, saved when the synced one was.
        try decks.importedStore.save(deck(id: "a", title: "Opened here"))
        try FileManager.default.setAttributes(
            [.modificationDate: Date(timeIntervalSince1970: 100)], ofItemAtPath: decks.importedStore.deckFileURL(for: "a").path
        )
        XCTAssertFalse(asked.isAboutOne(of: decks.entries()), "opened here")
    }

    /// A copy made in Files holds the same ID, and can be listed after the
    /// deck's own file.
    func testACopyMadeInFilesIsNeverTheDeckAskedAbout() async throws {
        let (storage, _) = try library([(deck(id: "a", title: "Sunday"), 100)])
        try await PresentationDeckSync.pull(from: storage, source: source, into: decks)
        let own = decks.syncedStore.deckFileURL(for: "a")
        let copy = own.deletingLastPathComponent().appendingPathComponent("a 2.lampdeck")
        try FileManager.default.copyItem(at: own, to: copy)
        let asked = deletion(of: try XCTUnwrap(decks.entries().first), source: source)
        let newer = try library([(deck(id: "a", title: "Advent"), 200)])
        try await PresentationDeckSync.pull(from: newer.storage, source: source, into: decks)

        XCTAssertEqual(decks.entries().map(\.title), ["Advent"])
        XCTAssertFalse(asked.isAboutOne(of: decks.entries()))

        // Where its own file can't be read, what's listed has no date, so
        // nothing is deleted.
        try Data(#"{"id":"a"}"#.utf8).write(to: own)
        let left = try XCTUnwrap(decks.entries().first)
        XCTAssertEqual(left.title, "Sunday")
        XCTAssertNil(left.modifiedAt)
        XCTAssertThrowsError(try decks.deleteSyncedDeck(id: "a", savedAt: left.modifiedAt, source: source)) {
            XCTAssertEqual($0 as? DeckDeletionStopped, .deckChanged)
        }
        XCTAssertEqual(try recorded(source), [])
    }

    /// Whatever order the folder is read in, so a copy on either side.
    func testACopyMadeInFilesNeverHoldsOffANewerDeck() async throws {
        let (storage, _) = try library([(deck(id: "m", title: "Sunday"), 100)])
        try await PresentationDeckSync.pull(from: storage, source: source, into: decks)
        let own = decks.syncedStore.deckFileURL(for: "m")
        for name in ["a", "m 2", "z"] {
            let copy = own.deletingLastPathComponent().appendingPathComponent("\(name).lampdeck")
            try FileManager.default.copyItem(at: own, to: copy)
            try FileManager.default.setAttributes(
                [.modificationDate: Date(timeIntervalSince1970: 300)], ofItemAtPath: copy.path
            )
        }
        let newer = try library([(deck(id: "m", title: "Advent"), 200)])
        try await PresentationDeckSync.pull(from: newer.storage, source: source, into: decks)
        XCTAssertEqual(decks.entries().map(\.title), ["Advent"])

        // Nor stands in for the deck's own file, as where it was renamed.
        try FileManager.default.removeItem(at: own)
        try await PresentationDeckSync.pull(from: newer.storage, source: source, into: decks)
        XCTAssertEqual(decks.entries().map(\.title), ["Advent"])
        XCTAssertEqual(savedDate("m"), Date(timeIntervalSince1970: 200))
        // Its pictures are still wanted while it's here.
        XCTAssertEqual(decks.revisions(in: decks.syncedStore).count, 4)
    }

    func testACopyOpenedAfterTheDeletionStays() async throws {
        for source in [source, nil] {
            let (storage, _) = try library([(deck(id: "a", title: "Living Hope"), 100)])
            try await PresentationDeckSync.pull(from: storage, into: decks)
            try decks.importedStore.save(deck(id: "a", title: "Opened since"))
            try decks.deleteSyncedDeck(
                id: "a", savedAt: savedDate("a"), source: source, at: Date().addingTimeInterval(-60)
            )
            XCTAssertEqual(decks.entries().map(\.title), ["Opened since"], "\(source ?? "sync off")")
        }
    }

    func testOpeningADeckWaitsForADeletionToFinish() throws {
        let file = root.appendingPathComponent("shared.lampdeck")
        try encoded(deck(id: "a", title: "Borrowed")).write(to: file)
        let decks = try XCTUnwrap(decks), done = expectation(description: "opened")
        PresentationDeckSync.withDecksToItself {
            Thread.detachNewThread {
                _ = try? decks.importDeck(from: file)
                done.fulfill()
            }
            Thread.sleep(forTimeInterval: 0.3)
            XCTAssertTrue(decks.entries().isEmpty, "Written beside the deletion")
        }
        wait(for: [done], timeout: 5)
        XCTAssertEqual(decks.entries().map(\.title), ["Borrowed"])
    }

    @MainActor
    func testADeletionStopsWhereTheServerIsNoLongerTheOneAskedAbout() async throws {
        let (storage, _) = try library([(deck(id: "a", title: "Living Hope"), 100)])
        try await PresentationDeckSync.pull(from: storage, source: source, into: decks)
        let entry = try XCTUnwrap(decks.entries().first)

        for (asked, chosen) in [(source, "another server"), (source, nil), (nil, source)] as [(String?, String?)] {
            let result = await deletion(of: entry, source: asked).carryOut(in: decks) { chosen }
            guard case .failure(let error) = result else { return XCTFail("Deleted") }
            XCTAssertEqual(
                DeckProblem.notDeleted("Advent", error).message,
                "Your sync settings changed while you were deciding, so nothing was deleted. Try again."
            )
        }
        let unknown = await deletion(of: entry, source: source).carryOut(in: decks) { throw SyncError.notConfigured }
        guard case .failure(SyncError.notConfigured) = unknown else { return XCTFail("Deleted") }
        XCTAssertEqual(decks.entries().map(\.id), ["a"])
        XCTAssertEqual(try recorded(source), [])

        let source = source
        let done = await deletion(of: entry, source: source).carryOut(in: decks) { source }
        guard case .success(.done) = done else { return XCTFail("Kept") }
        XCTAssertEqual(try recorded(source), ["a"])
    }

    /// One goes, and the next stops core before it answers which went.
    func testADeckFinishedBeforeAnotherCantBeIsClearedUpAfter() async throws {
        let (storage, _) = try library([(deck(id: "a", title: "A"), 100), (deck(id: "b", title: "B"), 100)])
        try await PresentationDeckSync.pull(from: storage, source: source, into: decks)
        for id in ["a", "b"] {
            try decks.importedStore.save(deck(id: id, title: "Opened \(id)"))
            decks.setDownloadsLargeFiles(true, forDeck: id)
            try setLocked(true, id, in: decks.syncedStore)
            XCTAssertEqual(try decks.deleteSyncedDeck(id: id, savedAt: savedDate(id), source: source) { _ in }, .removalPending)
        }
        try setLocked(false, "a", in: decks.syncedStore)
        defer { try? setLocked(false, "b", in: decks.syncedStore) }

        XCTAssertTrue(decks.finishDeletions(mirroring: source))

        XCTAssertEqual(decks.entries().map(\.id), ["b"])
        XCTAssertEqual(decks.decksDownloadingLarge, ["b"])
        XCTAssertNotNil(try decks.importedStore.deck(id: "b"), "its synced copy is still here")
        XCTAssertFalse(decks.finishDeletions(mirroring: source), "nothing more went")
    }

    /// Its file can't go when it's deleted, and can by the end of the pull.
    func testADeckAPullsOwnPlanRemovesIsClearedUpAfter() async throws {
        let (storage, folder) = try library([(imageDeck(id: "a", assetName: "photo.jpg"), 100)])
        try serve("photo.jpg", in: folder)
        try await PresentationDeckSync.pull(from: storage, source: source, into: decks)
        try decks.importedStore.save(deck(id: "a", title: "Opened here"))
        decks.setDownloadsLargeFiles(true, forDeck: "a")
        let newer = try library([(imageDeck(id: "a", assetName: "new.jpg"), 200)])
        try serve("new.jpg", in: newer.root)
        newer.storage.whileReading["\(LampPresentationDeckPortableLayout.assetsDirectoryPath)/new.jpg"] = {
            do {
                try self.setLocked(true, "a", in: self.decks.syncedStore)
                try self.delete("a", source: self.source)
                XCTAssertEqual(self.decks.entries().map(\.origin), [.synced])
                try self.setLocked(false, "a", in: self.decks.syncedStore)
            } catch { XCTFail("\(error)") }
        }

        try await PresentationDeckSync.pull(from: newer.storage, source: source, into: decks)

        XCTAssertTrue(newer.storage.whileReading.isEmpty)
        XCTAssertEqual(decks.entries().map(\.id), [])
        XCTAssertEqual(decks.decksDownloadingLarge, [])
    }

    /// The app closed with the deck gone and what goes with it still here.
    func testADeckAlreadyGoneIsClearedUpAfterButNotACopyOpenedSince() async throws {
        let ids = ["a", "b"], day: TimeInterval = 86_400, now = Date()
        let (storage, _) = try library(ids.map { (deck(id: $0, title: $0), 100) })
        try await PresentationDeckSync.pull(from: storage, source: source, into: decks)
        for (id, age) in zip(ids, [2 * day, 0]) {
            try decks.importedStore.save(deck(id: id, title: "Opened \(id)"))
            try FileManager.default.setAttributes(
                [.modificationDate: now.addingTimeInterval(-age)], ofItemAtPath: decks.importedStore.deckFileURL(for: id).path
            )
            decks.setDownloadsLargeFiles(true, forDeck: id)
            try LampPresentationDeckSync.deleteDeck(id, in: root, mirroring: source, at: now.addingTimeInterval(-day))
        }

        XCTAssertTrue(decks.finishDeletions(mirroring: source))

        XCTAssertEqual(decks.entries().map(\.title), ["Opened b"])
        XCTAssertEqual(decks.decksDownloadingLarge, [])
        XCTAssertFalse(decks.finishDeletions(mirroring: source), "nothing more went")
    }

    func testFinishingADeletionPrunesItsFilesAndTellsOtherScreens() async throws {
        let (storage, folder) = try library([(videoDeck(id: "a", video: "drift.mov", clip: "talk.mp4"), 100)])
        for name in ["drift.mov", "talk.mp4"] { try serve(name, in: folder) }
        decks.setDownloadsLargeFiles(true, forDeck: "a")
        try await PresentationDeckSync.pull(from: storage, source: source, into: decks)
        try setLocked(true, "a", in: decks.syncedStore)
        try delete("a", source: source)
        XCTAssertNotNil(storedAsset("drift.mov"))
        try setLocked(false, "a", in: decks.syncedStore)
        // Whatever the pull told has been heard by now.
        await MainActor.run {}
        let told = expectation(forNotification: .presentationDecksDidChange, object: nil)
        told.assertForOverFulfill = false

        XCTAssertTrue(decks.finishDeletions(mirroring: source))

        XCTAssertEqual(decks.syncedAssetCount(), 0)
        await fulfillment(of: [told], timeout: 5)
    }

    /// Sync off records nothing, so the file has to be this deck's for sure.
    func testWithSyncOffAFileThatCantBeConfirmedIsKept() throws {
        let copy = decks.syncedStore.deckFileURL(for: "a")
        for bytes in [Data("not a deck".utf8), try encoded(deck(id: "other", title: "Another"))] {
            try decks.syncedStore.save(deck(id: "a", title: "Living Hope"))
            try decks.importedStore.save(deck(id: "a", title: "Opened here"))
            decks.setDownloadsLargeFiles(true, forDeck: "a")
            try bytes.write(to: copy)

            XCTAssertThrowsError(try delete("a", source: nil)) {
                XCTAssertEqual($0 as? LampPresentationDeckSync.MirrorDeletionRefusal, .unconfirmedFile)
            }

            XCTAssertEqual(try Data(contentsOf: copy), bytes)
            XCTAssertNotNil(try decks.importedStore.deck(id: "a"))
            XCTAssertEqual(decks.decksDownloadingLarge, ["a"])
        }
    }

    func testAnOpenedCopyThatCantBeReadIsSaidToStay() throws {
        for source in [source, nil] {
            for store in [decks.syncedStore, decks.importedStore] { try store.save(deck(id: "a", title: "Living Hope")) }
            let opened = decks.importedStore.deckFileURL(for: "a"), bytes = Data("not a deck".utf8)
            try bytes.write(to: opened)

            let ended = try decks.deleteSyncedDeck(id: "a", savedAt: savedDate("a"), source: source) { _ in }

            XCTAssertEqual(DeckProblem.unfinished("Advent", ended, device: "iPhone"), DeckProblem(
                title: "“Advent” Is Still on This iPhone",
                message: "The synced deck was removed, but not the copy opened on this iPhone. Lamp couldn’t read that copy."
            ))
            XCTAssertNil(savedDate("a"))
            XCTAssertEqual(try Data(contentsOf: opened), bytes)
        }
    }

    /// Neither goes, and neither makes each pass look like a change.
    func testAPullRemovesOnlyAFileThatSaysItIsTheDeletedDeck() async throws {
        try decks.syncedStore.save(deck(id: "a", title: "Living Hope"))
        let unreadable = decks.syncedStore.deckFileURL(for: "a")
        try Data("not a deck".utf8).write(to: unreadable)
        let plan = LampPresentationDeckPortablePull.Plan(decksToSave: [], deckIDsToDelete: ["a"])
        XCTAssertFalse(try decks.applySyncPlan(plan))
        XCTAssertTrue(FileManager.default.fileExists(atPath: unreadable.path))

        // Listed by the ID it holds, under another deck's filename.
        try encoded(deck(id: "moved", title: "Moved")).write(to: decks.syncedStore.deckFileURL(for: "b"))
        var ledger = LampPresentationDeckDeletionLedger()
        for id in ["a", "moved"] { ledger.record(id, at: .distantFuture) }
        let (storage, _) = try library([(deck(id: "c", title: "Kept"), 100)])
        let first = try await PresentationDeckSync.pull(from: storage, source: source, deletions: ledger.encoded(), into: decks)
        XCTAssertTrue(first.changed)
        let second = try await PresentationDeckSync.pull(from: storage, source: source, deletions: ledger.encoded(), into: decks)
        XCTAssertFalse(second.changed)
        XCTAssertTrue(FileManager.default.fileExists(atPath: unreadable.path))
        XCTAssertEqual(Set(decks.entries().map(\.id)), ["moved", "c"])
    }

    func testAPullKeepsADeckSavedOverADeletedOnesFile() async throws {
        let first = try library([(deck(id: "a/b", title: "Slash"), 100)])
        try await PresentationDeckSync.pull(from: first.storage, source: source, into: decks)
        var ledger = LampPresentationDeckDeletionLedger()
        ledger.record("a/b", at: Date(timeIntervalSince1970: 500))
        let second = try library([(deck(id: "a_b", title: "Underscore"), 200)])

        try await PresentationDeckSync.pull(from: second.storage, source: source, deletions: ledger.encoded(), into: decks)

        XCTAssertEqual(decks.entries().map(\.id), ["a_b"])
    }

    func testTheConfirmationNamesTheWritingThatIsKept() {
        func asked(_ fromWriting: Bool, _ writing: String?) -> DeckDeletionWording {
            DeckDeletionWording(deck: "Advent", isFromWriting: fromWriting, writing: writing, isSynced: true, device: "iPhone")
        }
        let all = "It’s deleted on your other devices too. This can’t be undone."
        XCTAssertEqual(asked(false, nil).title, "Delete “Advent”?")
        XCTAssertEqual(asked(false, nil).button, "Delete Deck")
        XCTAssertEqual(asked(false, nil).message, all)
        XCTAssertEqual(asked(true, "Hope").message, all + " The writing it was made from, “Hope”, is kept.")
        for unreadable in [nil, " "] {
            XCTAssertEqual(asked(true, unreadable).message, all + " The writing it was made from is kept.")
        }
    }

    func testWithSyncOffTheConfirmationSaysOnlyThisDevice() {
        let asked = DeckDeletionWording(deck: "Advent", isFromWriting: true, writing: "Hope", isSynced: false, device: "iPad")
        XCTAssertEqual(asked.title, "Remove “Advent”?")
        XCTAssertEqual(asked.button, "Remove It")
        XCTAssertEqual(
            asked.message,
            "Sync is off, so it’s only removed from this iPad. It comes back if sync is turned on again."
        )
    }

    // MARK: - Decks made from a writing

    private func publish(_ decks: [LampPresentationDeck]) async throws {
        let archive = LampSyncArchive(entries: try decks.map {
            try deckEntry($0, modifiedAt: .init(timeIntervalSince1970: 100))
        })
        try await PresentationDeckSync.pull(from: archive, into: self.decks)
    }

    func testAWritingFindsTheDecksMadeFromIt() async throws {
        var sermon = deck(id: "a", title: "Sermon")
        sermon.source = LampPresentationSource(kind: .devotional, id: "9ADB692A-FE3C-4291-A012-074FFDB3AC53")
        var other = deck(id: "b", title: "Another Writing")
        other.source = LampPresentationSource(kind: .devotional, id: "D71AF007-C2C5-443D-87B1-6C6CABA13525")
        let loose = deck(id: "c", title: "Untitled Presentation")
        try await publish([sermon, other, loose])

        XCTAssertEqual(
            decks.entries(forWriting: "9ADB692A-FE3C-4291-A012-074FFDB3AC53").map(\.title),
            ["Sermon"]
        )
        XCTAssertEqual(
            decks.linkedWritingIDs(),
            ["9ADB692A-FE3C-4291-A012-074FFDB3AC53", "D71AF007-C2C5-443D-87B1-6C6CABA13525"]
        )
    }

    func testAWritingIDMatchesWhicheverCaseItIsSpelledIn() async throws {
        var sermon = deck(id: "a", title: "Sermon")
        sermon.source = LampPresentationSource(kind: .writing, id: "9adb692a-fe3c-4291-a012-074fdb3ac53")
        try await publish([sermon])

        XCTAssertEqual(decks.entries(forWriting: "9ADB692A-FE3C-4291-A012-074FDB3AC53").count, 1)
    }

    func testADeckMadeFromScriptureBelongsToNoWriting() async throws {
        var passage = deck(id: "a", title: "Psalm 23")
        passage.source = LampPresentationSource(kind: .scripture, id: "19023001")
        try await publish([passage])

        XCTAssertTrue(decks.entries(forWriting: "19023001").isEmpty)
        XCTAssertTrue(decks.linkedWritingIDs().isEmpty)
    }
}

// MARK: - Published files

extension PresentationDeckSync {
    /// What the Mac published, as files in a library folder of their own,
    /// pulled the way the library pass mirrors decks.
    @discardableResult
    static func pull(
        from published: LampSyncArchive,
        into decks: PresentationDeckStorage
    ) async throws -> Bool {
        let library = FileManager.default.temporaryDirectory
            .appendingPathComponent("deck-library-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: library) }
        for entry in published.entries {
            let url = library.appendingPathComponent(entry.path)
            try FileManager.default.createDirectory(
                at: url.deletingLastPathComponent(), withIntermediateDirectories: true
            )
            try entry.data.write(to: url)
            try FileManager.default.setAttributes(
                [.modificationDate: entry.modifiedAt], ofItemAtPath: url.path
            )
        }
        return try await pull(from: FolderBackedStorage(root: library), into: decks).changed
    }
}

// MARK: - Test storage

/// A `ModuleStorage` backed by a plain directory, standing in for iCloud
/// Documents. Only the path-based reads the deck pull uses are implemented.
private final class FolderBackedStorage: ModuleStorage {
    private let root: URL
    /// Paths whose read fails, as a timed-out download or a 503 would.
    var failingReads: Set<String> = []
    /// Folders whose listing fails.
    var failingLists: Set<String> = []
    /// Lists without dates, as a listing that can't date its files.
    var listsUndated = false
    /// What the person does while a file is read, once.
    var whileReading: [String: () -> Void] = [:]

    init(root: URL) {
        self.root = root
    }

    func listFiles(path: String) async throws -> [StoredFileListing] {
        if failingLists.contains(path) { throw ModuleStorageError.fileCoordinationFailed }
        let directory = root.appendingPathComponent(path)
        var isDirectory: ObjCBool = false
        guard FileManager.default.fileExists(
            atPath: directory.path,
            isDirectory: &isDirectory
        ), isDirectory.boolValue else { return [] }

        return try FileManager.default.contentsOfDirectory(
            at: directory,
            includingPropertiesForKeys: [.contentModificationDateKey, .fileSizeKey],
            options: [.skipsHiddenFiles]
        ).map { url in
            let values = try? url.resourceValues(forKeys: [.contentModificationDateKey, .fileSizeKey])
            return StoredFileListing(
                name: url.lastPathComponent,
                modificationDate: listsUndated ? nil : values?.contentModificationDate,
                size: values?.fileSize.map(Int64.init)
            )
        }
    }

    func readFile(path: String) async throws -> Data {
        if failingReads.contains(path) { throw ModuleStorageError.fileCoordinationFailed }
        whileReading.removeValue(forKey: path)?()
        return try Data(contentsOf: root.appendingPathComponent(path))
    }

    // MARK: Unused by the deck pull

    func isAvailable() async -> Bool { true }

    func listModuleFiles(type: ModuleType) async throws -> [ModuleFileInfo] { [] }

    func readModuleFile(type: ModuleType, fileName: String) async throws -> Data {
        throw ModuleStorageError.notAvailable
    }

    func readModuleSnapshot(
        type: ModuleType,
        fileName: String
    ) async throws -> LampSyncRemoteFile {
        throw ModuleStorageError.notAvailable
    }

    func writeModuleFile(type: ModuleType, fileName: String, data: Data) async throws {
        throw ModuleStorageError.notAvailable
    }

    func deleteModuleFile(type: ModuleType, fileName: String) async throws {
        throw ModuleStorageError.notAvailable
    }

    func getFileHash(type: ModuleType, fileName: String) async throws -> String? { nil }

    func getModificationDate(type: ModuleType, fileName: String) async throws -> Date? { nil }

    func ensureDirectoryExists(type: ModuleType) async throws {}

    func directoryURL(for type: ModuleType) -> URL? { nil }

    func getSyncStatus(type: ModuleType, fileName: String) async -> ModuleSyncStatus {
        .notAvailable
    }

    func writeFile(path: String, data: Data) async throws {
        throw ModuleStorageError.notAvailable
    }
}

// MARK: - iCloud, staged

/// The real iCloud store over a temporary folder. An evicted file sits as
/// iCloud's `.name.icloud` placeholder until it's read, which downloads it
/// with the bytes and date staged for it.
private final class StagedICloud: @unchecked Sendable {
    let root: URL
    private let lock = NSLock()
    private var staged: [String: (data: Data, date: Date)] = [:]

    init() throws {
        root = FileManager.default.temporaryDirectory
            .appendingPathComponent("staged-icloud-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    }

    deinit { try? FileManager.default.removeItem(at: root) }

    var storage: ICloudLibraryStorage {
        ICloudLibraryStorage(store: LampSyncDirectoryStore(
            root: root,
            downloadTimeout: .milliseconds(300),
            conflictVersions: .init(unresolved: { _ in [] }, resolve: { _, _ in }),
            startDownloading: { [self] url in try download(url) }
        ))
    }

    /// A file that is here.
    func place(_ path: String, _ data: Data, date: Date) throws {
        let url = root.appendingPathComponent(path)
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try data.write(to: url)
        try FileManager.default.setAttributes([.modificationDate: date], ofItemAtPath: url.path)
    }

    /// A file iCloud has but this device hasn't downloaded.
    func evict(_ path: String, _ data: Data, date: Date) throws {
        let url = root.appendingPathComponent(path)
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try? FileManager.default.removeItem(at: url)
        try Data().write(to: placeholder(for: url))
        lock.withLock { staged[url.lastPathComponent] = (data, date) }
    }

    private func placeholder(for url: URL) -> URL {
        url.deletingLastPathComponent().appendingPathComponent(".\(url.lastPathComponent).icloud")
    }

    private func download(_ url: URL) throws {
        guard let file = lock.withLock({ staged.removeValue(forKey: url.lastPathComponent) }) else { return }
        try place(String(url.path.dropFirst(root.path.count + 1)), file.data, date: file.date)
        try FileManager.default.removeItem(at: placeholder(for: url))
    }
}

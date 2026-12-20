import GRDB
import LampCore
import LampModuleKit
import XCTest
@testable import Lamp_Bible

final class LibraryNavigationTests: XCTestCase {
    private func upgradedDatabase(at root: URL) throws -> UserDatabase {
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let queue = try DatabaseQueue(path: root.appendingPathComponent("user.db").path)
        try UserDatabase.migrator.migrate(queue, upTo: "v13_backend_transition")
        try queue.write { db in
            try db.execute(sql: "UPDATE user_settings SET reader_font_size = 24, updated_at = ? WHERE id = 1",
                           arguments: [Date(timeIntervalSince1970: 300)])
        }
        try queue.close()
        return UserDatabase(directory: root)
    }

    @MainActor
    func testUpgradeKeepsTheOtherPhonesChoiceAfterAnOlderBuildEditedTheFont() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let db = try upgradedDatabase(at: root)
        let local = try db.syncSnapshot()
        XCTAssertTrue(local.keepsAreSeeded)
        // A kept only Books. B's older build exported a later font edit
        // without the column, and saved that row as its base.
        var old = local.settings
        old.continueKeeps = nil
        var a = old
        a.continueKeeps = "books"
        a.updatedAt = old.updatedAt.addingTimeInterval(-60)
        let result = try UserSettingsSyncManager.shared.mergeRemoteRows(
            a, readings: [], base: .init(source: "test", token: nil, readingIDs: [], settings: old), into: db
        )
        let saved = try db.syncSnapshot()
        XCTAssertEqual(saved.settings.continueKeeps, "books")
        XCTAssertEqual(saved.settings.readerFontSize, 24)
        XCTAssertFalse(saved.keepsAreSeeded)
        XCTAssertFalse(result.needsPublish)
    }

    @MainActor
    func testSeedWaitsForANonNilRemoteEvenWhenItsValueMatches() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let db = try upgradedDatabase(at: root)
        let seed = try db.syncSnapshot().settings
        for keeps in [nil, seed.continueKeeps] {
            var remote = seed
            remote.continueKeeps = keeps
            remote.readerFontSize += 2
            _ = try UserSettingsSyncManager.shared.mergeRemoteRows(
                remote, readings: [], base: .init(source: "test", token: nil, readingIDs: [], settings: seed), into: db
            )
            XCTAssertEqual(try db.syncSnapshot().keepsAreSeeded, keeps == nil)
        }
    }

    func testOnlyALocalKeepEditRetiresTheSeedAcrossLaunches() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let db = try upgradedDatabase(at: root)
        try db.updateSettings { $0.readerFontSize += 1 }
        db.closeDatabase()
        let reopened = UserDatabase(directory: root)
        XCTAssertTrue(try reopened.syncSnapshot().keepsAreSeeded)
        try reopened.updateSettings { $0.setKept(false, id: "writing") }
        XCTAssertFalse(try reopened.syncSnapshot().keepsAreSeeded)
    }

    func testOnlyAnExistingRowGetsTheThreeKeepsOnce() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let old = root.appendingPathComponent("old")
        try FileManager.default.createDirectory(at: old, withIntermediateDirectories: true)
        do {
            let queue = try DatabaseQueue(path: old.appendingPathComponent("user.db").path)
            try UserDatabase.migrator.migrate(queue, upTo: "v13_backend_transition")
            let oldRow = try queue.read { try UserSettings.fetchOne($0, key: 1) }
            XCTAssertNil(try XCTUnwrap(oldRow).continueKeeps)
        }
        let upgraded = UserDatabase(directory: old)
        var row = try upgraded.syncSnapshot().settings
        XCTAssertEqual(row.keptIDs, ["books", "writing", "decks"])
        row.continueKeeps = ""
        try upgraded.mergeSettings(from: row, force: true)
        upgraded.closeDatabase()
        let reopened = UserDatabase(directory: old)
        XCTAssertEqual(try reopened.syncSnapshot().settings.continueKeeps, "")

        let fresh = UserDatabase(directory: root.appendingPathComponent("new"))
        XCTAssertNil(try fresh.syncSnapshot().settings.continueKeeps)
        XCTAssertNil(try fresh.factorySettings().continueKeeps)
    }

    @MainActor
    func testKeepsMergeWithOtherEditsAndAnOlderBuildCannotEraseThem() throws {
        var base = UserSettings()
        base.updatedAt = Date(timeIntervalSince1970: 100)
        let id = ContinueTarget.writing("a,b").id
        var local = base
        local.setKept(true, id: id)
        local.updatedAt = Date(timeIntervalSince1970: 200)
        var remote = base
        remote.planReaderCount = 3
        remote.updatedAt = Date(timeIntervalSince1970: 300)
        func merge(_ here: UserSettings, _ there: UserSettings, since previous: UserSettings) throws
            -> UserSettingsSyncManager.SettingsMergePlan {
            try UserSettingsSyncManager.shared.planSettingsMerge(
                localSettings: here, localReadings: [], remoteSettings: there, remoteReadings: [],
                base: .init(source: "test", token: nil, readingIDs: [], settings: previous)
            )
        }
        let plan = try merge(local, remote, since: base)
        let both = try XCTUnwrap(plan.settings)
        XCTAssertEqual(both.keptIDs, [id])
        XCTAssertEqual(both.planReaderCount, 3)
        XCTAssertTrue(plan.needsPublish)

        // Only the older build's row changed, losing a previously agreed field.
        let lost = try merge(both, remote, since: both)
        XCTAssertEqual((lost.settings ?? both).keptIDs, [id])
        XCTAssertTrue(lost.needsPublish)
        let restored = try merge(remote, both, since: both)
        XCTAssertEqual(restored.settings?.keptIDs, [id])
        XCTAssertFalse(restored.needsPublish)

        var removed = both
        removed.setKept(false, id: id)
        XCTAssertEqual(removed.continueKeeps, "")
        let cleared = try merge(both, removed, since: both)
        XCTAssertEqual(cleared.settings?.continueKeeps, "")
        remote.continueKeeps = "books"
        base.continueKeeps = "books"
        let changed = try merge(local, remote, since: base)
        XCTAssertEqual(changed.settings?.keptIDs, [id])
    }

    func testDatabaseTakesAnExplicitChoiceAndPreservesItWhenAbsent() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let db = UserDatabase(directory: root)
        var row = try db.syncSnapshot().settings
        row.continueKeeps = "writing"
        try db.mergeSettings(from: row, force: true)
        row.continueKeeps = nil
        row.planReaderCount = 4
        try db.mergeSettings(from: row, force: true)
        let saved = try db.syncSnapshot().settings
        XCTAssertEqual(saved.continueKeeps, "writing")
        XCTAssertEqual(saved.planReaderCount, 4)
        row.continueKeeps = ""
        try db.mergeSettings(from: row, force: true)
        XCTAssertEqual(try db.syncSnapshot().settings.continueKeeps, "")
    }

    func testReadingThenKeptThenRecentWithoutDuplicates() {
        let reading = ReadingMetaData(id: "p", index: 0, readingTime: 1, description: "John 11",
                                      genre: "", sv: 43_011_001, ev: 43_011_057, chapterVerseCounts: [57])
        let today = ContinueCard(target: .reading(reading, planID: "plan"), title: reading.description)
        let kept = ContinueCard(target: .book("café"), title: "A")
        let recent = ContinueCard(target: .book("cafe\u{301}"), title: "B")
        let writing = ContinueCard(target: .writing("café"), title: "C")
        let cards = ContinueCard.ordered(
            today: today, keeps: ["writing", kept.id, "writing", "missing", today.id],
            recent: [recent, kept, writing, recent, today], aiEnabled: true
        )
        XCTAssertEqual(cards.map(\.title), ["John 11", "Writing", "A", "B", "C"])
    }

    @MainActor
    func testLibraryClosesBeforeOpeningAnItem() {
        let navigator = AppNavigator()
        navigator.showingLibrary = true
        navigator.libraryDidAppear()
        navigator.present(.importedDecks)
        XCTAssertFalse(navigator.showingLibrary)
        XCTAssertTrue(navigator.libraryIsUp)
        XCTAssertNil(navigator.sheet())
        navigator.libraryDidDismiss()
        XCTAssertFalse(navigator.libraryIsUp)
        XCTAssertNotNil(navigator.sheet())
    }

    @MainActor
    func testCancelledLibraryRequestDoesNotWaitForDismissal() {
        let navigator = AppNavigator()
        navigator.showingLibrary = true
        XCTAssertTrue(navigator.showingLibrary)
        XCTAssertTrue(navigator.libraryIsUp)
        navigator.present(.importedDecks)
        XCTAssertFalse(navigator.libraryIsUp)
        XCTAssertNotNil(navigator.sheet())
        navigator.pop()
        navigator.showingLibrary = true
        navigator.showingLibrary = false
        navigator.libraryDidAppear()
        XCTAssertFalse(navigator.libraryIsUp)
        navigator.openCover(.book("book"))
        XCTAssertNotNil(navigator.visibleCover)
    }

    @MainActor
    func testModuleActionWaitsForLoadAndLibraryDismissalInEitherOrder() {
        for action in [ModuleManagerView.Action.importModule, .createModule] {
            for loadsFirst in [true, false] {
                var opening = ModuleManagerView.InitialAction()
                XCTAssertNil(opening.take(action, isLoading: !loadsFirst, libraryIsUp: loadsFirst))
                XCTAssertEqual(opening.take(action, isLoading: false, libraryIsUp: false), action)
                XCTAssertNil(opening.take(action, isLoading: false, libraryIsUp: false))
            }
        }
    }

    func testContinueUsesEachPlacesName() {
        for place in LampLibraryPlace.allCases {
            XCTAssertEqual(ContinueTarget.place(place).kind, place.displayName)
        }
    }

    func testContinueReusesDecksUntilEitherFolderChangesButRechecksWritings() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let storage = PresentationDeckStorage(documentsURL: root)
        let listing = ContinueDeckListing(storage: storage)
        let linked = LampPresentationDeck.starter(title: "Linked", source: .init(kind: .devotional, id: "w"))
        try storage.syncedStore.save(linked)
        let hidden = await listing.cards(titles: .legacy([:]), keeps: [])
        XCTAssertTrue(hidden.isEmpty)
        let titles = WritingStore.Titles.legacy(["W": "Writing"])
        let shown = await listing.cards(titles: titles, keeps: [])
        XCTAssertEqual(shown.map(\.title), ["Linked"])
        let cached = await listing.cards(titles: titles, keeps: []) { _ in
            XCTFail("An unchanged deck folder was read again")
            return []
        }
        XCTAssertEqual(cached.map(\.title), ["Linked"])

        try storage.importedStore.save(.starter(title: "Imported"))
        let both = await listing.cards(titles: titles, keeps: [])
        XCTAssertEqual(Set(both.map(\.title)), ["Imported", "Linked"])
        try storage.syncedStore.delete(id: linked.id)
        // Force a distinct revision even on a coarse file system.
        try FileManager.default.setAttributes([.modificationDate: Date(timeIntervalSince1970: 1)],
                                              ofItemAtPath: storage.syncedStore.decksDirectoryURL.path)
        let remaining = await listing.cards(titles: titles, keeps: [])
        XCTAssertEqual(remaining.map(\.title), ["Imported"])
    }

    @MainActor
    func testSheetOffersExactlyTheLandedPlacesAndOpensThem() {
        let landed: Set<LampLibraryPlace> = [.today, .reader, .search, .books, .plans, .writing, .decks, .modules]
        for ai in [false, true] {
            XCTAssertEqual(PhoneLibraryPlaces.groups(aiEnabled: ai), LampLibraryPlaces.groups(available: landed, aiEnabled: ai))
        }
        let navigator = AppNavigator()
        PhoneLibraryPlaces.open(.reader, in: navigator)
        guard case .passage = navigator.path.first else { return XCTFail("Reader did not open") }
        let reader = navigator.path
        let screens: [(LampLibraryPlace, AppNavigator.Screen)] = [
            (.books, .books), (.plans, .plans), (.search, .search), (.writing, .writings),
            (.decks, .decks), (.modules, .modules(nil))
        ]
        for (place, screen) in screens {
            PhoneLibraryPlaces.open(place, in: navigator)
            XCTAssertEqual(navigator.path, reader + [screen])
        }
        PhoneLibraryPlaces.open(.reader, in: navigator)
        XCTAssertEqual(navigator.path, reader)
        PhoneLibraryPlaces.open(.today, in: navigator)
        XCTAssertTrue(navigator.path.isEmpty)
    }
}

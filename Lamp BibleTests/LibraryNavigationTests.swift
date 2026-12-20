import GRDB
import LampCore
import LampModuleKit
import XCTest
@testable import Lamp_Bible

final class LibraryNavigationTests: XCTestCase {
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
        navigator.present(.importedDecks)
        XCTAssertFalse(navigator.showingLibrary)
        XCTAssertTrue(navigator.libraryIsUp)
        XCTAssertNil(navigator.presentation(fullScreen: false).wrappedValue)
        navigator.libraryDidDismiss()
        XCTAssertFalse(navigator.libraryIsUp)
        XCTAssertNotNil(navigator.presentation(fullScreen: false).wrappedValue)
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

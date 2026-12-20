import GRDB
import LampCore
import LampModuleKit
import XCTest
@testable import Lamp_Bible

final class LibraryNavigationTests: XCTestCase {
    private func oldSettings(at root: URL) throws -> UserSettings {
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let queue = try DatabaseQueue(path: root.appendingPathComponent("user.db").path)
        try UserDatabase.migrator.migrate(queue, upTo: "v13_backend_transition")
        try queue.write { db in
            try db.execute(sql: "UPDATE user_settings SET reader_font_size = 24, updated_at = ? WHERE id = 1",
                           arguments: [Date(timeIntervalSince1970: 300)])
        }
        let old = try queue.read { try UserSettings.fetchOne($0, key: 1) }
        try queue.close()
        return try XCTUnwrap(old)
    }

    private func hasUpgradeFlag(_ database: UserDatabase) throws -> Bool {
        let queue = try DatabaseQueue(path: database.databaseURL.path)
        return try queue.read { db in
            try Bool.fetchOne(db, sql: "SELECT EXISTS(SELECT 1 FROM local_flags WHERE name = 'continue_upgraded')") == true
        }
    }

    @MainActor
    func testUpgradingAgainstOwnOldFileNeverPublishesDefaultsOverAnotherPhonesChoice() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let a = UserDatabase(directory: root.appendingPathComponent("a"))
        try a.setKept(true, id: "books")
        let agreed = try a.syncSnapshot().settings
        XCTAssertEqual(agreed.continueKeeps, "books")

        // B's old build published a font edit without the column and
        // recorded that same file as its base. Then B upgraded.
        let directory = root.appendingPathComponent("b")
        let old = try oldSettings(at: directory)
        let b = UserDatabase(directory: directory)
        XCTAssertEqual(b.settingsForToday().keptIDs, ["books", "writing", "decks"])
        let sync = UserSettingsSyncManager.shared
        let base = UserSettingsSyncManager.SettingsSyncBase(source: "test", token: nil, readingIDs: [], settings: old)
        let first = try sync.mergeRemoteRows(old, readings: [], base: base, into: b)
        XCTAssertFalse(first.needsPublish)
        XCTAssertNil(try b.syncSnapshot().settings.continueKeeps)
        XCTAssertTrue(try hasUpgradeFlag(b))

        // Force a real publication of B's row for an unrelated change.
        try b.updateSettings { $0.planReaderCount = 3 }
        XCTAssertTrue(try sync.mergeRemoteRows(old, readings: [], base: base, into: b).needsPublish)
        let published = try b.syncSnapshot().settings
        XCTAssertNil(published.continueKeeps)
        let result = try sync.mergeRemoteRows(
            published, readings: [], base: .init(source: "test", token: nil, readingIDs: [], settings: agreed), into: a
        )
        let saved = try a.syncSnapshot().settings
        XCTAssertEqual(saved.continueKeeps, "books")
        XCTAssertEqual(saved.planReaderCount, 3)
        XCTAssertTrue(result.needsPublish)
    }

    @MainActor
    func testRemoteChoiceReplacesUpgradeDefaultsEvenAfterALaterFontEdit() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        for (index, choice) in ["books", "", "books,writing,decks"].enumerated() {
            let directory = root.appendingPathComponent(String(index))
            let old = try oldSettings(at: directory)
            let db = UserDatabase(directory: directory)
            var remote = old
            remote.continueKeeps = choice
            remote.updatedAt = old.updatedAt.addingTimeInterval(-60)
            let result = try UserSettingsSyncManager.shared.mergeRemoteRows(
                remote, readings: [], base: .init(source: "test", token: nil, readingIDs: [], settings: old), into: db
            )
            let saved = try db.syncSnapshot().settings
            XCTAssertEqual(saved.continueKeeps, choice)
            XCTAssertEqual(saved.readerFontSize, 24)
            XCTAssertEqual(db.settingsForToday().keptIDs, choice.split(separator: ",").map(String.init))
            XCTAssertFalse(try hasUpgradeFlag(db))
            XCTAssertFalse(result.needsPublish)
        }
    }

    func testFirstKeepEditUsesUpgradeDefaultsAndClearsFlagAcrossLaunches() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        _ = try oldSettings(at: root)
        let db = UserDatabase(directory: root)
        try db.updateSettings { $0.readerFontSize += 1 }
        db.closeDatabase()
        let reopened = UserDatabase(directory: root)
        XCTAssertTrue(try hasUpgradeFlag(reopened))
        XCTAssertNil(try reopened.syncSnapshot().settings.continueKeeps)
        try reopened.setKept(false, id: "writing")
        reopened.closeDatabase()
        let edited = UserDatabase(directory: root)
        XCTAssertEqual(try edited.syncSnapshot().settings.continueKeeps, "books,decks")
        XCTAssertEqual(edited.settingsForToday().keptIDs, ["books", "decks"])
        XCTAssertFalse(try hasUpgradeFlag(edited))
    }

    func testV14LeavesTheExistingRowUnchangedAndShowsLocalDefaults() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let old = try oldSettings(at: root)
        XCTAssertNil(old.continueKeeps)
        let db = UserDatabase(directory: root)
        XCTAssertTrue(try hasUpgradeFlag(db))
        XCTAssertEqual(db.settingsForToday().keptIDs, ["books", "writing", "decks"])
        XCTAssertEqual(try db.syncSnapshot().settings, old)
    }

    func testFreshInstallHasNoKeepsUntilTheFirstEdit() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let db = UserDatabase(directory: root)
        XCTAssertFalse(try hasUpgradeFlag(db))
        XCTAssertNil(try db.factorySettings().continueKeeps)
        XCTAssertNil(try db.syncSnapshot().settings.continueKeeps)
        XCTAssertEqual(db.settingsForToday().keptIDs, [])
        let id = ContinueTarget.writing("a,b").id
        try db.setKept(true, id: id)
        XCTAssertEqual(db.settingsForToday().keptIDs, [id])
        try db.setKept(false, id: id)
        XCTAssertEqual(try db.syncSnapshot().settings.continueKeeps, "")
    }

    @MainActor
    func testKeepsMergeWithOtherEditsAndAnOlderBuildCannotEraseThem() throws {
        var base = UserSettings()
        base.updatedAt = Date(timeIntervalSince1970: 100)
        let id = ContinueTarget.writing("a,b").id
        var local = base
        local.continueKeeps = id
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
        XCTAssertEqual(both.continueKeeps, id)
        XCTAssertEqual(both.planReaderCount, 3)
        XCTAssertTrue(plan.needsPublish)

        // Only the older build's row changed, losing a previously agreed field.
        let lost = try merge(both, remote, since: both)
        XCTAssertEqual((lost.settings ?? both).continueKeeps, id)
        XCTAssertTrue(lost.needsPublish)
        let restored = try merge(remote, both, since: both)
        XCTAssertEqual(restored.settings?.continueKeeps, id)
        XCTAssertFalse(restored.needsPublish)

        var removed = both
        removed.continueKeeps = ""
        let cleared = try merge(both, removed, since: both)
        XCTAssertEqual(cleared.settings?.continueKeeps, "")
        remote.continueKeeps = "books"
        base.continueKeeps = "books"
        let changed = try merge(local, remote, since: base)
        XCTAssertEqual(changed.settings?.continueKeeps, id)
    }

    @MainActor
    func testReadingChangedBetweenMergeAndExportMustBePublished() {
        let settings = UserSettings()
        let sync = UserSettingsSyncManager.shared
        let merge = UserSettingsSyncManager.MergeResult(
            remoteSettings: settings, needsPublish: false, readingIDs: ["a", "b"]
        )
        XCTAssertFalse(sync.shouldPublish(settings, readingIDs: ["b", "a"], after: merge))
        XCTAssertTrue(sync.shouldPublish(settings, readingIDs: ["a", "b", "c"], after: merge))
        XCTAssertTrue(sync.shouldPublish(settings, readingIDs: ["b"], after: merge))
        XCTAssertTrue(sync.shouldPublish(settings, readingIDs: ["a", "c"], after: merge))
    }

    @MainActor
    func testKeepEditBetweenMergeAndExportMustBePublished() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let old = try oldSettings(at: root)
        let db = UserDatabase(directory: root)
        var remote = old
        remote.continueKeeps = "books"
        remote.updatedAt = old.updatedAt.addingTimeInterval(-60)
        let sync = UserSettingsSyncManager.shared
        let merge = try sync.mergeRemoteRows(
            remote, readings: [], base: .init(source: "test", token: nil, readingIDs: [], settings: old), into: db
        )
        XCTAssertFalse(sync.shouldPublish(try db.syncSnapshot().settings, readingIDs: [], after: merge))
        try db.setKept(true, id: "decks")
        let outgoing = try db.syncSnapshot().settings
        XCTAssertEqual(outgoing.continueKeeps, "books,decks")
        XCTAssertTrue(sync.shouldPublish(outgoing, readingIDs: [], after: merge))
    }

    @MainActor
    func testFailedReadingWriteRollsBackTheChoiceAndUpgradeFlagTogether() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let old = try oldSettings(at: root)
        let db = UserDatabase(directory: root)
        let queue = try DatabaseQueue(path: db.databaseURL.path)
        try queue.write { db in
            try db.execute(sql: """
                CREATE TRIGGER reject_reading BEFORE INSERT ON completed_readings
                BEGIN SELECT RAISE(ABORT, 'reading rejected'); END
                """)
        }
        try queue.close()
        var remote = old
        remote.continueKeeps = "books"
        let reading = CompletedReading(id: "p_1_r0_2026", completedAt: Date(timeIntervalSince1970: 400))
        XCTAssertThrowsError(try UserSettingsSyncManager.shared.mergeRemoteRows(
            remote, readings: [reading], base: .init(source: "test", token: nil, readingIDs: [], settings: old), into: db
        )) { error in
            XCTAssertEqual((error as? GRDB.DatabaseError)?.message, "reading rejected")
        }
        XCTAssertNil(try db.syncSnapshot().settings.continueKeeps)
        XCTAssertTrue(try hasUpgradeFlag(db))
    }

    func testDatabaseTakesAnExplicitChoiceAndPreservesItWhenAbsent() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let db = UserDatabase(directory: root)
        func apply(_ row: UserSettings) throws {
            try db.mergeSettings { _, _ in
                .init(settings: row, readings: [], needsPublish: false)
            }
        }
        var row = try db.syncSnapshot().settings
        row.continueKeeps = "writing"
        try apply(row)
        row.continueKeeps = nil
        row.planReaderCount = 4
        try apply(row)
        let saved = try db.syncSnapshot().settings
        XCTAssertEqual(saved.continueKeeps, "writing")
        XCTAssertEqual(saved.planReaderCount, 4)
        row.continueKeeps = ""
        try apply(row)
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
    func testLinkBeforeLibraryAppearsWaitsThroughDismissal() throws {
        let navigator = AppNavigator()
        navigator.libraryTapped()
        navigator.present(.importedDecks)
        let link = try XCTUnwrap(navigator.presented)
        XCTAssertTrue(navigator.libraryIsUp)
        XCTAssertNil(navigator.sheet())
        XCTAssertFalse(navigator.isPresented(link.id).wrappedValue)
        navigator.libraryDidAppear()
        XCTAssertFalse(navigator.showingLibrary)
        XCTAssertTrue(navigator.libraryIsUp)
        XCTAssertNil(navigator.sheet())
        navigator.libraryDidDismiss()
        XCTAssertEqual(navigator.sheet()?.id, link.id)
    }

    @MainActor
    func testTodayTapRetiresOnlyAPendingLibraryRequest() {
        let nav = AppNavigator()
        nav.libraryTapped()
        let refused = nav.libraryPresenter
        let old = nav.libraryBinding(for: refused)
        XCTAssertTrue(old.wrappedValue)
        nav.resetPendingLibrary()
        XCTAssertFalse(nav.libraryIsUp)
        XCTAssertNotEqual(nav.libraryPresenter, refused)
        nav.libraryTapped()
        XCTAssertFalse(old.wrappedValue)
        old.wrappedValue = false
        XCTAssertTrue(nav.showingLibrary)
        nav.libraryDidAppear()
        nav.resetPendingLibrary()
        XCTAssertTrue(nav.showingLibrary)
    }

    @MainActor
    func testSecondLibraryTapResetsARefusedRequest() {
        let navigator = AppNavigator()
        navigator.libraryTapped()
        XCTAssertTrue(navigator.showingLibrary)
        navigator.libraryTapped()
        XCTAssertFalse(navigator.libraryIsUp)
        navigator.libraryTapped()
        XCTAssertTrue(navigator.showingLibrary)
        navigator.libraryDidAppear()
        let deck = PresentationDeckEntry(deck: .starter(), origin: .imported, modifiedAt: nil)
        navigator.openCover(.deck(deck))
        XCTAssertNil(navigator.visibleCover)
        navigator.libraryDidDismiss()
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
        let landed: Set<LampLibraryPlace> = [.today, .reader, .search, .books, .dictionaries, .plans, .quizzes, .writing, .decks, .modules]
        for ai in [false, true] {
            XCTAssertEqual(PhoneLibraryPlaces.groups(aiEnabled: ai), LampLibraryPlaces.groups(available: landed, aiEnabled: ai))
        }
        let navigator = AppNavigator()
        PhoneLibraryPlaces.open(.reader, in: navigator)
        guard case .passage = navigator.path.first else { return XCTFail("Reader did not open") }
        let reader = navigator.path
        let screens: [(LampLibraryPlace, AppNavigator.Screen)] = [
            (.books, .books), (.dictionaries, .dictionaries), (.plans, .plans), (.search, .search), (.writing, .writings),
            (.quizzes, .quizzes), (.decks, .decks), (.modules, .modules(nil))
        ]
        for (place, screen) in screens {
            PhoneLibraryPlaces.open(place, in: navigator)
            XCTAssertEqual(navigator.path, reader + [screen])
            XCTAssertEqual(navigator.currentPlace, place)
        }
        PhoneLibraryPlaces.open(.reader, in: navigator)
        XCTAssertEqual(navigator.path, reader)
        PhoneLibraryPlaces.open(.today, in: navigator)
        XCTAssertTrue(navigator.path.isEmpty)
    }
}

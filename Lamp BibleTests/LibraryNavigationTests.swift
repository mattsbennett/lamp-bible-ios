import GRDB
import LampCore
import LampModuleKit
import SwiftUI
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
                .init(settings: row, joining: false, readings: [], needsPublish: false)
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

    @MainActor
    func testPlanChoicesMergeAndSettleRegardlessOfWhichRowIsLater() throws {
        // Both phones start with a,b. Include equal rows and each side
        // unchanged so the planner also takes whole rows in both directions.
        for (here, there, expected) in [
            ("a,b,x", "a,b,y", "a,b,y,x"),
            ("a,b,x", "a", "a,x"),
            ("a", "a,b,y", "a,y"),
            ("a", "a", "a"),
            ("a", "a,b", "a"),
            ("a,b", "a", "a"),
            ("a,b,x", "a,b", "a,b,x"),
            ("a,b", "a,b,y", "a,b,y")
        ] {
            for offset in [-60.0, 60.0] {
                let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
                defer { try? FileManager.default.removeItem(at: root) }
                let a = UserDatabase(directory: root.appendingPathComponent("a"))
                let b = UserDatabase(directory: root.appendingPathComponent("b"))
                var seed = LampSyncPlanProgress()
                for id in ["a", "b"] { seed.recordSelection(id, at: 1) }
                for phone in [a, b] { try phone.applyPlanProgress(joining: [seed]) }
                let agreed = try a.syncSnapshot().settings
                try a.updateSettings { $0.selectedPlanIds = here }
                try b.updateSettings { $0.selectedPlanIds = there }
                var remote = try b.syncSnapshot().settings
                remote.updatedAt = try a.syncSnapshot().settings.updatedAt.addingTimeInterval(offset)

                func receive(_ row: UserSettings, since base: UserSettings, on phone: UserDatabase) throws -> Bool {
                    try UserSettingsSyncManager.shared.mergeRemoteRows(
                        row, readings: [], base: .init(source: "test", token: nil, readingIDs: [], settings: base),
                        into: phone
                    ).needsPublish
                }
                let context = "local \(here), remote \(there), offset \(offset)"
                XCTAssertEqual(try receive(remote, since: agreed, on: a), expected != there, context)
                let published = try a.syncSnapshot().settings
                XCTAssertEqual(published.selectedPlanIds, expected, context)
                let choices = Set(published.planIds)
                XCTAssertEqual(try a.planProgress()?.selectedPlanIDs, choices, context)
                XCTAssertFalse(try a.applyPlanProgress(joining: [XCTUnwrap(b.planProgress())]), context)

                // B already published its own row. It takes A's result without echoing it.
                XCTAssertFalse(try receive(published, since: remote, on: b), context)
                XCTAssertFalse(try b.applyPlanProgress(joining: [XCTUnwrap(a.planProgress())]), context)
                for (phone, peer) in [(a, b), (b, a)] {
                    let before = try phone.syncSnapshot().settings
                    XCTAssertEqual(before.selectedPlanIds, expected, context)
                    XCTAssertFalse(try receive(published, since: published, on: phone), context)
                    XCTAssertFalse(try phone.applyPlanProgress(joining: [XCTUnwrap(peer.planProgress())]), context)
                    XCTAssertEqual(try phone.syncSnapshot().settings, before, context)
                    XCTAssertEqual(try phone.planProgress(), try peer.planProgress(), context)
                }
            }
        }
    }

    /// A phone syncing its plans through a bundle held in the test.
    @MainActor
    private final class PlanPhone {
        let database: UserDatabase
        private let suite = TemporaryDefaults()
        private let part: PhoneSettingsPart
        private static var revision = 0

        init(_ name: String, in root: URL) {
            database = UserDatabase(directory: root.appendingPathComponent(name))
            part = PhoneSettingsPart(source: "plans-\(name)", defaults: suite.defaults, database: database,
                                     reading: BookReadingState.store(defaults: suite.defaults))
        }

        var plans: [String] { get throws { try database.syncSnapshot().settings.planIds } }
        var readings: [String] { get throws { try database.syncSnapshot().readings.map(\.id) } }

        func sync(_ bundle: inout LampSyncSettingsBundle) async throws {
            Self.revision += 1
            try await part.receive(.init(bundle: bundle, revision: "read-\(Self.revision)"))
            try part.contribute(&bundle)
            try part.committed(.init(bundle: bundle, revision: "written-\(Self.revision)"))
            try await part.finish()
        }

        /// Chosen or dropped, later than anything done before it.
        func follow(_ plan: String, _ follows: Bool) async throws {
            try await Task.sleep(for: .milliseconds(5))
            try database.updateSettings { if follows { $0.addPlan(plan) } else { $0.removePlan(plan) } }
            try await Task.sleep(for: .milliseconds(5))
        }

        /// Ticked or unticked, later than anything done before it.
        func finish(_ reading: String, _ ticks: Bool) async throws {
            try await Task.sleep(for: .milliseconds(5))
            if ticks { try database.addCompletedReading(reading) } else { try database.removeCompletedReading(reading) }
            try await Task.sleep(for: .milliseconds(5))
        }
    }

    /// The phones named, all following a and p and agreed on it.
    @MainActor
    private func planPhones(_ names: [String]) async throws -> ([PlanPhone], LampSyncSettingsBundle) {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        addTeardownBlock { try? FileManager.default.removeItem(at: root) }
        let phones = names.map { PlanPhone($0, in: root) }
        var bundle = LampSyncSettingsBundle()
        for plan in ["a", "p"] { try await phones[0].follow(plan, true) }
        for phone in phones + phones { try await phone.sync(&bundle) }
        for phone in phones { XCTAssertEqual(try phone.plans, ["a", "p"]) }
        return (phones, bundle)
    }

    /// Reads or changes the settings database the bundle carries.
    @discardableResult
    private func row<T>(in bundle: inout LampSyncSettingsBundle, _ body: (Database) throws -> T) throws -> T {
        let file = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString + ".db")
        defer { try? FileManager.default.removeItem(at: file) }
        try XCTUnwrap(bundle.userSettings).write(to: file)
        let queue = try DatabaseQueue(path: file.path)
        let (result, changed) = try queue.write { db in
            let before = db.totalChangesCount
            return (try body(db), db.totalChangesCount != before)
        }
        try queue.close()
        if changed { bundle.userSettings = try Data(contentsOf: file) }
        return result
    }

    private func rowPlans(in bundle: inout LampSyncSettingsBundle) throws -> [String] {
        try row(in: &bundle) { try XCTUnwrap(UserSettings.fetchOne($0, key: 1)).planIds }
    }

    private func rowReadings(in bundle: inout LampSyncSettingsBundle) throws -> [String] {
        try row(in: &bundle) { try CompletedReading.fetchAll($0).map(\.id) }
    }

    /// A row that came without a ledger, as from a migrated archive.
    private func rowAlone(_ follows: Bool, _ plan: String, in bundle: inout LampSyncSettingsBundle) throws {
        try row(in: &bundle) { db in
            var row = try XCTUnwrap(UserSettings.fetchOne(db, key: 1))
            if follows { row.addPlan(plan) } else { row.removePlan(plan) }
            row.updatedAt = Date()
            try row.update(db)
        }
        bundle.planProgress = nil
    }

    /// The Mac's choice, which goes in the ledger and leaves the row alone.
    private func macChooses(_ plan: String, _ follows: Bool, in bundle: inout LampSyncSettingsBundle) throws {
        try macRecords(in: &bundle) {
            if follows { $0.recordSelection(plan, at: $1) } else { $0.recordDeselection(plan, at: $1) }
        }
    }

    private func macRecords(
        in bundle: inout LampSyncSettingsBundle, _ change: (inout LampSyncPlanProgress, Int64) -> Void
    ) throws {
        var ledger = try XCTUnwrap(LampSyncBundleLedgers.planProgress(in: bundle))
        change(&ledger, UserDatabase.milliseconds(Date()))
        bundle.planProgress = try ledger.encoded()
    }

    @MainActor
    func testAPlanFlippedTwiceHereAndOnceThereEndsAsTheLastFlipLeftIt() async throws {
        // Dropped there between a drop and a choice here, then the reverse.
        for keeps in [true, false] {
            var (phones, bundle) = try await planPhones(["one", "two"])
            let one = phones[0], two = phones[1]
            if !keeps {
                try await one.follow("p", false)
                for phone in [one, two, one] { try await phone.sync(&bundle) }
            }
            try await one.follow("p", !keeps)
            try await two.follow("p", !keeps)
            try await one.follow("p", keeps)
            for phone in [two, one, two, one] { try await phone.sync(&bundle) }
            for phone in phones {
                XCTAssertEqual(try phone.plans.contains("p"), keeps)
                XCTAssertTrue(try phone.plans.contains("a"))
            }
        }
    }

    @MainActor
    func testAThirdPhonePassingAPlanOnDoesNotDateItAnew() async throws {
        var (phones, bundle) = try await planPhones(["one", "two", "three"])
        let one = phones[0], two = phones[1], three = phones[2]
        try await one.follow("p", false)
        try await two.follow("p", false)
        try await one.follow("p", true)
        // The third takes the second's drop before the first has synced.
        for phone in [two, three] { try await phone.sync(&bundle) }
        XCTAssertEqual(try three.plans, ["a"])
        XCTAssertEqual(try three.database.planProgress()?.selections["p"],
                       try two.database.planProgress()?.selections["p"])
        for phone in [one, two, three, one] { try await phone.sync(&bundle) }
        for phone in phones { XCTAssertEqual(Set(try phone.plans), ["a", "p"]) }
    }

    @MainActor
    func testADropInARowWithNoLedgerForThePlanIsRecorded() async throws {
        // No ledger at all, and one from a device that never heard of the plan.
        var stranger = LampSyncPlanProgress()
        stranger.recordSelection("a", at: 1)
        for ledger in ["none", "stranger"] {
            var (phones, bundle) = try await planPhones(["one", "two"])
            try rowAlone(false, "p", in: &bundle)
            if ledger == "stranger" { bundle.planProgress = try stranger.encoded() }
            for phone in phones + phones { try await phone.sync(&bundle) }
            for phone in phones {
                XCTAssertEqual(try phone.plans, ["a"], ledger)
                XCTAssertNotNil(try phone.database.planProgress()?.selections["p"]?.deletedAt, ledger)
            }
            try await assertSettled(phones, bundle, ledger)
        }
    }

    /// Everyone syncs twice more, and nothing in the bundle changes.
    @MainActor
    private func assertSettled(_ phones: [PlanPhone], _ bundle: LampSyncSettingsBundle, _ what: String = "") async throws {
        var after = bundle
        for phone in phones + phones { try await phone.sync(&after) }
        XCTAssertEqual(after, bundle, what)
        let ledger = try XCTUnwrap(LampSyncBundleLedgers.planProgress(in: bundle))
        for phone in phones {
            XCTAssertEqual(try phone.database.planProgress(), ledger, what)
            XCTAssertEqual(Set(try phone.plans), ledger.selectedPlanIDs, what)
            XCTAssertEqual(Set(try phone.readings), Set(ledger.completedReadings.keys), what)
        }
    }

    @MainActor
    func testAReadingTheMacChangesBesideAnOlderRowStaysAsTheMacLeftIt() async throws {
        let reading = "p_1_r0_2026"
        for ticks in [true, false] {
            let what = ticks ? "the Mac ticks" : "the Mac unticks"
            var (phones, bundle) = try await planPhones(["one", "two"])
            let one = phones[0], two = phones[1]
            if ticks {
                try await one.finish(reading, true)
                for phone in phones + phones { try await phone.sync(&bundle) }
            }
            // One's change is in the row, and two hasn't taken it yet.
            try await one.finish(reading, !ticks)
            try await one.sync(&bundle)
            XCTAssertEqual(try rowReadings(in: &bundle), ticks ? [] : [reading], what)
            XCTAssertEqual(try two.readings, ticks ? [reading] : [], what)
            try macRecords(in: &bundle) {
                if ticks { $0.recordCompletion(reading, at: $1) } else { $0.recordUncompletion(reading, at: $1) }
            }
            let mark = try XCTUnwrap(LampSyncBundleLedgers.planProgress(in: bundle)?.readings[reading])

            let expected = ticks ? [reading] : []
            try await two.sync(&bundle)
            XCTAssertEqual(try two.readings, expected, what)
            XCTAssertEqual(try rowReadings(in: &bundle), expected, what)
            for phone in [one, two] { try await phone.sync(&bundle) }
            for phone in phones {
                XCTAssertEqual(try phone.readings, expected, what)
                XCTAssertEqual(try phone.database.planProgress()?.readings[reading], mark, what)
            }
            try await assertSettled(phones, bundle, what)
        }
    }

    @MainActor
    func testAnUntickInARowWithNoLedgerForTheReadingIsRecorded() async throws {
        // No ledger at all, and one from a device that never heard of the reading.
        let reading = "p_1_r0_2026"
        var stranger = LampSyncPlanProgress()
        stranger.recordCompletion("a_1_r0_2026", at: 1_000)
        for ledger in [nil, stranger] {
            let what = ledger == nil ? "none" : "stranger"
            var (phones, bundle) = try await planPhones(["one", "two"])
            try await phones[0].finish(reading, true)
            for phone in phones + phones { try await phone.sync(&bundle) }
            for phone in phones { XCTAssertEqual(try phone.readings, [reading], what) }
            try row(in: &bundle) { _ = try CompletedReading.deleteOne($0, key: reading) }
            bundle.planProgress = try ledger?.encoded()
            for phone in phones + phones { try await phone.sync(&bundle) }
            for phone in phones {
                XCTAssertFalse(try phone.readings.contains(reading), what)
                XCTAssertNotNil(try phone.database.planProgress()?.readings[reading]?.deletedAt, what)
            }
            try await assertSettled(phones, bundle, what)
        }
    }

    @MainActor
    func testAPlanTheMacFollowsLeavesOtherChoicesTheirOwnTimes() async throws {
        var (phones, bundle) = try await planPhones(["one", "two"])
        let one = phones[0], two = phones[1]
        try await one.follow("p", false)
        try await two.follow("p", false)
        try await two.follow("p", true)
        try await one.sync(&bundle)
        try macChooses("q", true, in: &bundle)
        for phone in [two, one, two, one] { try await phone.sync(&bundle) }
        for phone in phones { XCTAssertEqual(Set(try phone.plans), ["a", "p", "q"]) }
        try await assertSettled(phones, bundle)
    }

    @MainActor
    func testAPlanTheMacChangesBesideAnOlderRowStaysAsTheMacLeftIt() async throws {
        for follows in [false, true] {
            let what = follows ? "the Mac follows" : "the Mac drops"
            var (phones, bundle) = try await planPhones(["one", "two"])
            let one = phones[0], two = phones[1]
            if !follows {
                try await one.follow("p", false)
                for phone in phones + phones { try await phone.sync(&bundle) }
            }
            // One's change is in the row, and two hasn't taken it yet.
            try await one.follow("p", !follows)
            try await one.sync(&bundle)
            XCTAssertEqual(try rowPlans(in: &bundle).contains("p"), !follows, what)
            XCTAssertEqual(try two.plans.contains("p"), follows, what)
            try macChooses("p", follows, in: &bundle)
            let mark = try XCTUnwrap(LampSyncBundleLedgers.planProgress(in: bundle)?.selections["p"])

            let expected: Set = follows ? ["a", "p"] : ["a"]
            try await two.sync(&bundle)
            XCTAssertEqual(Set(try two.plans), expected, what)
            XCTAssertEqual(Set(try rowPlans(in: &bundle)), expected, what)
            for phone in [one, two] { try await phone.sync(&bundle) }
            for phone in phones {
                XCTAssertEqual(Set(try phone.plans), expected, what)
                XCTAssertEqual(try phone.database.planProgress()?.selections["p"], mark, what)
            }
            try await assertSettled(phones, bundle, what)
        }
    }

    @MainActor
    func testADropTheLedgerLacksIsDatedBesideAChoiceItHolds() async throws {
        // One row carries both: the ledger dates q, and has nothing for p.
        var (phones, bundle) = try await planPhones(["one", "two"])
        let one = phones[0], two = phones[1]
        try await one.follow("q", true)
        try await one.sync(&bundle)
        let first = try XCTUnwrap(LampSyncBundleLedgers.planProgress(in: bundle)?.selections["q"]?.presentSince)
        var ledger = LampSyncPlanProgress()
        ledger.recordSelection("q", at: first)
        try rowAlone(false, "p", in: &bundle)
        bundle.planProgress = try ledger.encoded()
        for phone in [two, one, two, one] { try await phone.sync(&bundle) }
        for phone in phones { XCTAssertEqual(Set(try phone.plans), ["a", "q"]) }
        XCTAssertEqual(try one.database.planProgress()?.selections["q"]?.presentSince, first)
        try await assertSettled(phones, bundle)
    }

    @MainActor
    func testAJoiningPhonesSeedDoesNotHideAChoiceInARowAlone() async throws {
        var (phones, bundle) = try await planPhones(["one", "two"])
        let one = phones[0]
        try await one.follow("p", false)
        for phone in phones + phones { try await phone.sync(&bundle) }
        XCTAssertEqual(try one.plans, ["a"])
        try rowAlone(true, "p", in: &bundle)
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        addTeardownBlock { try? FileManager.default.removeItem(at: root) }
        let fresh = PlanPhone("fresh", in: root)
        try await fresh.sync(&bundle)
        XCTAssertEqual(LampSyncBundleLedgers.planProgress(in: bundle)?.selections["p"]?.presentSince, 0)
        phones.append(fresh)
        for phone in phones + phones { try await phone.sync(&bundle) }
        for phone in phones { XCTAssertEqual(Set(try phone.plans), ["a", "p"]) }
        try await assertSettled(phones, bundle)
    }

    /// The device's calendar for as long as `body` runs.
    private func withDeviceCalendar(_ identifier: String, _ body: () throws -> Void) rethrows {
        let defaults = UserDefaults.standard
        let old = defaults.persistentDomain(forName: Bundle.main.bundleIdentifier!)?["AppleLocale"]
        func use(_ value: Any?) {
            defaults.set(value, forKey: "AppleLocale")
            // Has Foundation read the locale again, the calendar with it.
            NSTimeZone.resetSystemTimeZone()
        }
        use("en_US@calendar=" + identifier)
        defer { use(old) }
        try body()
    }

    func testPlanDaysAreGregorianWhateverTheDevicesCalendar() throws {
        let plan = Plan(id: "p", name: "Plan", duration: 366)
        try withDeviceCalendar("hebrew") {
            XCTAssertEqual(Calendar.current.identifier, .hebrew, "the test's own way of setting the calendar")
            for (year, month, day, expected, days) in [
                (2026, 12, 21, 355, 365), (2027, 1, 1, 1, 365), (2024, 12, 31, 366, 366), (2025, 3, 1, 60, 365)
            ] {
                let date = try XCTUnwrap(Calendar.iso8601.date(from: DateComponents(year: year, month: month, day: day, hour: 12)))
                let metadata = PlanMetaData(id: plan.id, plan: plan, date: date, userSettings: UserSettings()) { id, index in
                    PlanDay(planId: id, day: index, readingsJson: #"[{"sv":1001001,"ev":1001001}]"#)
                }
                XCTAssertEqual(metadata.displayDay, expected)
                XCTAssertEqual(metadata.yearPosition?.days, days)
                XCTAssertEqual(ContinueCard.reading(in: [metadata], completed: [])?.detail, "Day \(expected) · 1 to go")
                let progress = try XCTUnwrap(PlanPickerView.progress(of: plan, on: date))
                XCTAssertEqual(progress.day, expected)
                XCTAssertEqual(progress.total, days)
            }
        }
    }

    func testContinueShowsCalendarDayWhileReadingsKeepTheLeapDaySlot() throws {
        let plan = Plan(id: "p", name: "Plan", duration: 366)
        for (year, day) in [(2025, 60), (2024, 61)] {
            let date = try XCTUnwrap(Calendar.iso8601.date(from: DateComponents(year: year, month: 3, day: 1)))
            let metadata = PlanMetaData(id: plan.id, plan: plan, date: date, userSettings: UserSettings()) { id, index in
                XCTAssertEqual(index, 61)
                return PlanDay(planId: id, day: index, readingsJson: #"[{"sv":1001001,"ev":1001001}]"#)
            }
            let card = try XCTUnwrap(ContinueCard.reading(in: [metadata], completed: []))
            XCTAssertEqual(card.detail, "Day \(day) · 1 to go")
        }
        let short = PlanMetaData(id: "s", plan: Plan(id: "s", name: "Short", duration: 30), date: Date(),
                                 userSettings: UserSettings()) { id, index in
            PlanDay(planId: id, day: index, readingsJson: #"[{"sv":1001001,"ev":1001001}]"#)
        }
        XCTAssertEqual(ContinueCard.reading(in: [short], completed: [])?.detail, "1 to go")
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
        let landed: Set<LampLibraryPlace> = [.today, .reader, .search, .bibles, .commentaries, .books, .dictionaries, .plans, .quizzes, .notesAndHighlights, .chats, .writing, .decks, .modules]
        for ai in [false, true] {
            XCTAssertEqual(PhoneLibraryPlaces.groups(aiEnabled: ai), LampLibraryPlaces.groups(available: landed, aiEnabled: ai))
        }
        let navigator = AppNavigator(aiEnabled: { true })
        PhoneLibraryPlaces.open(.reader, in: navigator)
        guard case .passage = navigator.path.first else { return XCTFail("Reader did not open") }
        let reader = navigator.path
        let screens: [(LampLibraryPlace, AppNavigator.Screen)] = [
            (.bibles, .bibles), (.commentaries, .commentaries), (.books, .books), (.dictionaries, .dictionaries), (.plans, .plans), (.search, .search), (.writing, .writings),
            (.notesAndHighlights, .notesAndHighlights), (.chats, .chats), (.quizzes, .quizzes), (.decks, .decks), (.modules, .modules(nil))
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

@MainActor
final class NotesAndHighlightsTests: XCTestCase {
    private typealias Query = LampNotesAndHighlights

    // Both stores retain rows after a claim. The inactive copies deliberately
    // disagree so reading both tables from either store is observable.
    private func store(note: Int, mark: Int) throws -> DatabaseQueue {
        let queue = try DatabaseQueue()
        try queue.write { db in
            try db.execute(sql: """
                CREATE TABLE note_entries(id TEXT, module_id TEXT, verse_id INTEGER, content TEXT, last_modified INTEGER);
                CREATE TABLE highlight_sets(id TEXT, name TEXT, translation_id TEXT, last_modified INTEGER);
                CREATE TABLE highlights(id INTEGER, set_id TEXT, ref INTEGER, sc INTEGER, ec INTEGER, color TEXT);
                INSERT INTO highlight_sets VALUES ('set', 'Creation', 'KJV', 20);
                """)
            try db.execute(sql: "INSERT INTO note_entries VALUES ('row', 'study', ?, 'Garden', 30)", arguments: [note])
            try db.execute(sql: "INSERT INTO highlights VALUES (1, 'set', ?, 0, 3, NULL)", arguments: [mark])
        }
        return queue
    }

    private func read(_ queue: DatabaseQueue, _ query: Query = .init(), after: Query.Cursor? = nil,
                      limit: Int = 50) throws -> Query.Page {
        try queue.read { try query.page(in: $0, after: after, limit: limit) }
    }

    func testMixedStoresPageFromTheSameCursor() async throws {
        let library = try store(note: 1_001_004, mark: 1_001_002)
        let local = try store(note: 1_001_001, mark: 1_001_003)
        for notesClaimed in [true, false] {
            func page(_ cursor: Query.Cursor?) async throws -> Query.Page {
                try await PhoneNotesAndHighlights.page(.init(), after: cursor, limit: 1,
                    notesClaimed: notesClaimed, highlightsClaimed: !notesClaimed) { query, cursor, size in
                    try self.read(library, query, after: cursor, limit: size)
                } local: { query, cursor, size in
                    try self.read(local, query, after: cursor, limit: size)
                }
            }
            let first = try await page(nil)
            let second = try await page(XCTUnwrap(first.next))
            XCTAssertEqual(first.items.map(\.reference), [notesClaimed ? 1_001_003 : 1_001_001])
            XCTAssertEqual(second.items.map(\.reference), [notesClaimed ? 1_001_004 : 1_001_002])
            XCTAssertNil(second.next)
        }
    }

    func testMovedRowIsNotAppendedTwice() async throws {
        let db = try store(note: 1_001_001, mark: 1_001_002)
        let list = NotesAndHighlightsList(limit: 1)
        list.query.order = .dateChanged
        func load() async {
            await list.load { try self.read(db, $0, after: $1, limit: $2) }
        }
        await load()
        list.reachedEnd(at: try XCTUnwrap(list.next))
        try await db.write { try $0.execute(sql: "UPDATE note_entries SET last_modified = 10") }
        await load()
        list.reachedEnd(at: try XCTUnwrap(list.next))
        await load()
        XCTAssertEqual(list.items?.map(\.item.reference), [1_001_001, 1_001_002])
        XCTAssertNil(list.next)
    }

    private struct NotesProbe: View {
        @NotesSelection var selection
        let capture: (Binding<String>, @escaping (String) -> Void) -> Void

        var body: some View {
            let _ = capture($selection) { selection = $0 }
            Color.clear.frame(width: 1, height: 1)
        }
    }

    func testReaderNotesSelectionKeepsFallbackLocalUntilMenuChoice() throws {
        let suite = TemporaryDefaults()
        let key = "selectedNotesModuleId"
        suite.defaults.set("journal", forKey: key)
        var opening: String? = "study"
        var selection: Binding<String>?
        var choose: ((String) -> Void)?
        let probe = NotesProbe { binding, menu in
            selection = binding
            choose = menu
        }
        .environment(\.openingNotesModule, Binding(get: { opening }, set: { opening = $0 }))
        .defaultAppStorage(suite.defaults)
        let renderer = ImageRenderer(content: probe)
        XCTAssertNotNil(renderer.cgImage)
        let module = try XCTUnwrap(selection)
        XCTAssertEqual(module.wrappedValue, "study")
        let picker = NotesModulePicker(rows: [("notes", "My Notes"), ("journal", "Journal")])
        module.wrappedValue = try XCTUnwrap(picker.fallback(for: module.wrappedValue))
        XCTAssertEqual(opening, "notes")
        XCTAssertEqual(module.wrappedValue, "notes")
        XCTAssertEqual(suite.defaults.string(forKey: key), "journal")
        try XCTUnwrap(choose)("sermons")
        XCTAssertNil(opening)
        XCTAssertEqual(suite.defaults.string(forKey: key), "sermons")
        XCTAssertEqual(module.wrappedValue, "sermons")
    }

    func testNoteRevealsToolWithoutChangingPreference() async throws {
        let db = try store(note: 1_001_004, mark: 1_001_002)
        let suite = TemporaryDefaults()
        suite.defaults.set("journal", forKey: "selectedNotesModuleId")
        let pane = PhoneStudyPane(defaults: suite.defaults, aiEnabled: true)
        pane.showChat()
        suite.defaults.set(false, forKey: "notesPanelVisible")
        let navigator = AppNavigator()
        try await XCTUnwrap(read(db, .init(kind: .note)).items.first).open(in: navigator, pane: pane)
        guard case .passage(let passage) = navigator.path.last else { return XCTFail("Missing reader") }
        XCTAssertEqual(passage.verseID, 1_001_004)
        XCTAssertEqual(passage.notesModule?.string, "study")
        XCTAssertNil(passage.translationID)
        XCTAssertEqual(pane.mode, .notes)
        XCTAssertFalse(pane.study.isChatOpen)
        XCTAssertTrue(suite.defaults.bool(forKey: "notesPanelVisible"))
        XCTAssertEqual(suite.defaults.string(forKey: "selectedNotesModuleId"), "journal")
    }

    func testChapterNoteOpensAtChapterStart() async throws {
        let db = try store(note: 1_001_000, mark: 1_001_002)
        let suite = TemporaryDefaults()
        let pane = PhoneStudyPane(defaults: suite.defaults, aiEnabled: false)
        let navigator = AppNavigator()
        let note = try XCTUnwrap(read(db).items.first)
        XCTAssertEqual(note.referenceLabel, "Genesis 1")
        await note.open(in: navigator, pane: pane)
        guard case .passage(let passage) = navigator.path.last else { return XCTFail("Missing reader") }
        XCTAssertEqual(passage.verseID, 1_001_001)
    }

    func testHighlightOpensItsTranslation() async throws {
        let db = try store(note: 1_001_004, mark: 1_001_002)
        let suite = TemporaryDefaults()
        let pane = PhoneStudyPane(defaults: suite.defaults, aiEnabled: false)
        pane.mode = .verse
        let navigator = AppNavigator()
        let mark = try XCTUnwrap(read(db).items.first)
        await mark.open(in: navigator, pane: pane) { id in
            XCTAssertEqual(id, "KJV")
            return "KJVs"
        }
        guard case .passage(let passage) = navigator.path.last else { return XCTFail("Missing reader") }
        XCTAssertEqual(passage.verseID, 1_001_002)
        XCTAssertEqual(passage.translationID?.string, "KJVs")
        XCTAssertNil(passage.notesModule)
        XCTAssertEqual(pane.mode, .verse)
        await mark.open(in: navigator, pane: pane) { _ in nil }
        guard case .passage(let fallback) = navigator.path.last else { return XCTFail("Missing reader") }
        XCTAssertNil(fallback.translationID)
        XCTAssertEqual(fallback.verseID, 1_001_002)
    }

    func testRevisionReloadsOnlyForNotesAndHighlights() async throws {
        let db = try store(note: 1_001_001, mark: 1_001_002)
        var reads = 0
        let list = NotesAndHighlightsList()
        func load() async {
            await list.load { query, cursor, size in
                reads += 1
                return try self.read(db, query, after: cursor, limit: size)
            }
        }
        await load()
        list.changed([.quiz])
        await load()
        XCTAssertEqual(reads, 1)
        list.changed([.notes])
        await load()
        XCTAssertEqual(reads, 2)
        list.changed([.highlights])
        await load()
        XCTAssertEqual(reads, 3)
    }

    func testSearchWaitsAndKeepsRowsUntilSettled() async throws {
        let db = try store(note: 1_001_001, mark: 1_001_002)
        var delays = 0
        let list = NotesAndHighlightsList { delays += 1 }
        await list.load { query, _, _ in try self.read(db, query) }
        list.query.text = "g"
        list.query.text = "garden"
        await list.load { query, _, _ in
            XCTAssertEqual(delays, 1)
            XCTAssertEqual(list.items?.count, 2)
            return try self.read(db, query)
        }
        XCTAssertEqual(list.items?.map(\.item.reference), [1_001_001])
    }
}

@MainActor
final class ReaderChatListTests: XCTestCase {
    private let suite = TemporaryDefaults()
    private var first: LampAgentRemoteChatSummary {
        var chat = LampAgentRemoteChatSummary(
            id: "z", title: "Grâce", subtitle: "Romans 5:20", kind: LampAgentRemoteChatSummary.reader,
            provider: "claude", providerName: "Claude", acceptsMessages: true
        )
        chat.reading = .init(verse: 45_005_020, chapter: 45_005_000, translationID: "bsb")
        return chat
    }

    private func list(_ query: String = "", phase: AgentRemoteClient.Phase = .connected("Mac"),
                      current: Bool = true) -> ReaderChatList {
        var second = first
        second.id = "a"
        second.title = "A question"
        second.subtitle = nil
        second.updatedAt = Date(timeIntervalSince1970: 1)
        var draft = first
        draft.kind = LampAgentRemoteChatSummary.writing
        draft.id = "writing"
        var other = draft
        other.kind = "other"
        other.id = "unknown"
        return ReaderChatList(chats: [first, draft, other, second], phase: phase, paired: true,
                              current: current, search: query)
    }

    func testOnlyReadersInHostOrder() {
        XCTAssertEqual(list().rows.map(\.id), ["z", "a"])
    }

    func testSearchTitleAndPassage() {
        XCTAssertEqual(list("  grace ").rows.map(\.id), ["z"])
        XCTAssertEqual(list("ROMANS 5").rows.map(\.id), ["z"])
        XCTAssertEqual(list("question").rows.map(\.id), ["a"])
        XCTAssertTrue(list("Claude").rows.isEmpty)
    }

    func testDisconnectKeepsLastListUntilRefresh() {
        let stale = list(phase: .unavailable("Lost"), current: false)
        XCTAssertEqual(stale.status, .stale)
        XCTAssertEqual(stale.rows, list().rows)
        XCTAssertEqual(list("nothing", phase: .searching, current: false).status, .stale)
        XCTAssertEqual(list(current: false).status, .refreshing)
        XCTAssertEqual(list().status, .current)
        for paired in [false, true] {
            let empty = ReaderChatList(chats: [], phase: .searching, paired: paired, current: false, search: "")
            XCTAssertEqual(empty.status, paired ? .offline : .unpaired)
        }
    }

    func testOpeningChatKeepsConnection() async {
        let client = AgentRemoteClient(memory: AgentRemoteMemory(storage: AgentRemoteTests.InMemorySecrets()),
                                       addressBook: AgentRemoteAddressBook(defaults: suite.defaults))
        var stops = 0
        let observer = client.$phase.dropFirst().sink { phase in
            if case .stopped = phase { stops += 1 }
        }
        defer { observer.cancel() }
        let navigator = AppNavigator(aiEnabled: { true })
        let pane = PhoneStudyPane(defaults: suite.defaults, aiEnabled: true)
        navigator.open(.chats)
        client.panelAppeared { _ in }
        await ReaderChatList.open(first, in: navigator, pane: pane, resolve: { $0 }) { _ in true }
        XCTAssertEqual(navigator.currentPlace, .reader)
        XCTAssertTrue(pane.study.isChatOpen)
        client.chatsDisappeared()
        client.panelAppeared { _ in }
        await withCheckedContinuation { done in
            DispatchQueue.main.async { done.resume() }
        }
        XCTAssertEqual(stops, 0, "Stopped between Chats and Reader")
        client.panelDisappeared()
        XCTAssertEqual(stops, 1)
    }

    func testOpensReadingWithSelectedChatOverTool() async {
        let navigator = AppNavigator(aiEnabled: { true })
        navigator.open(.chats)
        let pane = PhoneStudyPane(defaults: suite.defaults, aiEnabled: true)
        pane.mode = .verse
        var selected: String?
        await ReaderChatList.open(first, in: navigator, pane: pane, resolve: { $0.uppercased() }) {
            selected = $0
            return true
        }
        guard case .passage(let passage) = navigator.path.last else { return XCTFail("Missing reader") }
        XCTAssertEqual(passage.verseID, 45_005_020)
        XCTAssertEqual(passage.translationID?.string, "BSB")
        XCTAssertEqual(selected, "z")
        XCTAssertTrue(pane.study.isChatOpen)
        XCTAssertEqual(pane.mode, .verse)
        XCTAssertTrue(suite.defaults.bool(forKey: "notesPanelVisible"))
    }

    func testChapterAndMissingReading() async {
        let navigator = AppNavigator(aiEnabled: { true })
        let pane = PhoneStudyPane(defaults: suite.defaults, aiEnabled: true)
        var chat = first
        chat.reading?.verse = nil
        await ReaderChatList.open(chat, in: navigator, pane: pane, resolve: { _ in nil }) { _ in true }
        guard case .passage(let chapter) = navigator.path.last else { return XCTFail("Missing reader") }
        XCTAssertEqual(chapter.verseID, 45_005_001)
        XCTAssertNil(chapter.translationID)
        navigator.open(.chats)
        chat.reading = nil
        await ReaderChatList.open(chat, in: navigator, pane: pane) { _ in true }
        XCTAssertEqual(navigator.path, [.passage(chapter)])
    }

    func testAIOffBlocksPushAndRemovesExistingRoute() async {
        let pane = PhoneStudyPane(defaults: suite.defaults, aiEnabled: true)
        let navigator = AppNavigator(aiEnabled: { pane.aiEnabled })
        navigator.open(.chats)
        XCTAssertEqual(navigator.currentPlace, .chats)
        pane.setAIEnabled(false)
        navigator.redirectDisabledChats()
        XCTAssertEqual(navigator.currentPlace, .today)
        navigator.stack = [.chats]
        XCTAssertTrue(navigator.path.isEmpty)
        await ReaderChatList.open(first, in: navigator, pane: pane, resolve: { _ in nil }) { _ in
            XCTFail("Selected a chat with AI off")
            return true
        }
        XCTAssertTrue(navigator.path.isEmpty)
        XCTAssertFalse(pane.study.isChatOpen)
        XCTAssertFalse(PhoneLibraryPlaces.groups(aiEnabled: false).flatMap(\.places).contains(.chats))
    }
}

@MainActor
final class PhoneCommentaryOpenTests: XCTestCase {
    private let suite = TemporaryDefaults()

    private func open(
        verse: Int, translation: String = "BSB", series: String? = "Origins",
        introduction: Bool = false, readerOpen: Bool = true, leftShelf: Bool = false
    ) async throws -> (AppNavigator, AppNavigator.Passage, String?) {
        let module = LampInstalledModule(id: "volume", kind: .commentary, name: "Volume",
                                         commentary: .init(books: [1, 2], series: series, frontMatterBooks: [2]))
        let shelf = LampCommentaryShelf([module])
        let row = try XCTUnwrap(shelf.sections.first?.rows.first)
        let navigator = AppNavigator()
        let reading = AppNavigator.Passage(verseID: verse - 1, planMode: true, planID: LampExactID("plan"))
        if readerOpen { navigator.open(.passage(reading)) }
        navigator.open(.commentaries)
        if leftShelf { navigator.pop() }
        let path = navigator.path
        suite.defaults.set("Previous", forKey: "selectedCommentarySeries")
        suite.defaults.set("old", forKey: "selectedCommentaryModuleID")
        let pane = PhoneStudyPane(defaults: suite.defaults, aiEnabled: true)
        let pin = LampPinnedItem(kind: .lexiconEntry, moduleID: "greek", key: "G26", title: "Love")
        pane.apply(.pin(pin))
        pane.showChat()
        suite.defaults.set(false, forKey: "notesPanelVisible")
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let user = UserDatabase(directory: directory)
        try user.updateSettings { $0.defaultCommentarySeries = "Previous" }
        try await PhoneCommentaries.Selection(row: row, in: shelf, introduction: introduction)
            .open(at: verse, translation: translation, in: navigator, pane: pane, user: user)
        XCTAssertEqual(pane.study.pinned?.id, pin.id)
        if introduction || leftShelf {
            XCTAssertEqual(navigator.path, path)
            XCTAssertTrue(pane.study.isChatOpen)
            XCTAssertFalse(suite.defaults.bool(forKey: "notesPanelVisible"))
            XCTAssertEqual(suite.defaults.string(forKey: "selectedCommentarySeries"), "Previous")
            XCTAssertEqual(pane.commentaryModuleID, LampExactID("old"))
        } else {
            XCTAssertEqual(navigator.path.count, 1)
            XCTAssertEqual(pane.study.showing, .tool(.commentary))
            XCTAssertFalse(pane.study.isChatOpen)
            XCTAssertTrue(suite.defaults.bool(forKey: "notesPanelVisible"))
            XCTAssertEqual(suite.defaults.string(forKey: "selectedCommentarySeries"), series ?? row.name)
            XCTAssertEqual(pane.commentaryModuleID, series == nil ? row.id : nil)
        }
        return (navigator, reading, user.getSettings().defaultCommentarySeries)
    }

    func testCommentaryKeepsPassageAndSetsDefault() async throws {
        let (navigator, reading, preferred) = try await open(verse: 2_003_004)
        XCTAssertEqual(navigator.path, [.passage(reading)])
        XCTAssertEqual(preferred, "Origins")
        XCTAssertNil(navigator.presented)
    }

    func testCommentaryOpensFromToday() async throws {
        let (navigator, _, _) = try await open(verse: 2_003_004, readerOpen: false)
        guard case .passage(let passage) = navigator.path.last else { return XCTFail("Missing reader") }
        XCTAssertEqual(passage.verseID, 2_003_004)
    }

    func testCommentaryStartsAtFirstCoveredBook() async throws {
        let (navigator, _, _) = try await open(verse: 43_003_016)
        guard case .passage(let passage) = navigator.path.last else { return XCTFail("Missing reader") }
        XCTAssertEqual(passage.verseID, 1_001_001)
        XCTAssertFalse(passage.planMode)
    }

    func testCommentaryReplacesReaderWhenTranslationLacksBook() async throws {
        let (navigator, _, _) = try await open(verse: 1_003_004, translation: "TAGNT")
        guard case .passage(let passage) = navigator.path.last else { return XCTFail("Missing reader") }
        XCTAssertEqual(passage.verseID, 1_003_004)
        XCTAssertNotNil(passage.translationID)
        XCTAssertNotEqual(passage.translationID, LampExactID("TAGNT"))
        XCTAssertFalse(passage.planMode)
    }

    func testLeavingCommentariesKeepsDefault() async throws {
        let (_, _, preferred) = try await open(verse: 1_003_004, leftShelf: true)
        XCTAssertEqual(preferred, "Previous")
    }

    func testSingleVolumeKeepsLabelAndDefault() async throws {
        let (_, _, preferred) = try await open(verse: 1_003_004, series: nil)
        XCTAssertEqual(preferred, "Previous")
        let restored = PhoneStudyPane(defaults: suite.defaults, aiEnabled: true)
        let label = try XCTUnwrap(suite.defaults.string(forKey: "selectedCommentarySeries"))
        let picker = ToolPanelView.SeriesList(names: ["Cross References", "Previous"], failed: false)
        let replacement = picker.replacement(for: label, preferred: preferred, lockedModule: restored.commentaryModuleID)
        XCTAssertEqual(replacement ?? label, "Volume")
    }

    func testIntroductionOpensFrontMatterWithoutChangingDefault() async throws {
        let (navigator, _, preferred) = try await open(verse: 1_003_004, introduction: true)
        XCTAssertEqual(preferred, "Previous")
        guard case .commentary(.frontMatter(let place)) = navigator.presented?.item else {
            return XCTFail("Missing front matter")
        }
        XCTAssertEqual(place, .init(moduleID: "volume", bookNumber: 2, sectionID: nil))
    }
}

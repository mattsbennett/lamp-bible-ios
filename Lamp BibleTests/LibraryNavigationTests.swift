import GRDB
import LampCore
import LampModuleKit
import Network
import SwiftUI
import XCTest
@testable import Lamp_Bible

extension UserSettingsSyncManager {
    /// Whether a pass sends `database` to the library after this merge.
    func sends(_ database: UserDatabase, after merge: MergeResult) throws -> Bool {
        let (settings, readings) = try database.syncSnapshot()
        return shouldPublish(settings, readings: readings, after: merge)
    }

    /// Whether a pass sends what `plan` makes of `local` to a library holding these rows.
    func sends(
        _ plan: SettingsMergePlan, for local: UserSettings, to library: UserSettings, readings: [CompletedReading] = []
    ) -> Bool {
        shouldPublish(plan.settings ?? local, readings: plan.readings,
                      after: .init(remoteSettings: library, remoteReadings: readings))
    }
}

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
        let first = try sync.mergeRemoteRows(old, readings: [], lastExport: .distantPast, base: base, into: b)
        XCTAssertFalse(try sync.sends(b, after: first))
        XCTAssertNil(try b.syncSnapshot().settings.continueKeeps)
        XCTAssertTrue(try hasUpgradeFlag(b))

        // Force a real publication of B's row for an unrelated change.
        try b.updateSettings { $0.planReaderCount = 3 }
        let second = try sync.mergeRemoteRows(old, readings: [], lastExport: .distantPast, base: base, into: b)
        XCTAssertTrue(try sync.sends(b, after: second))
        let published = try b.syncSnapshot().settings
        XCTAssertNil(published.continueKeeps)
        let result = try sync.mergeRemoteRows(
            published, readings: [], lastExport: .distantPast,
            base: .init(source: "test", token: nil, readingIDs: [], settings: agreed), into: a
        )
        let saved = try a.syncSnapshot().settings
        XCTAssertEqual(saved.continueKeeps, "books")
        XCTAssertEqual(saved.planReaderCount, 3)
        XCTAssertTrue(try sync.sends(a, after: result))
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
                remote, readings: [], lastExport: .distantPast,
                base: .init(source: "test", token: nil, readingIDs: [], settings: old), into: db
            )
            let saved = try db.syncSnapshot().settings
            XCTAssertEqual(saved.continueKeeps, choice)
            XCTAssertEqual(saved.readerFontSize, 24)
            XCTAssertEqual(db.settingsForToday().keptIDs, choice.split(separator: ",").map(String.init))
            XCTAssertFalse(try hasUpgradeFlag(db))
            XCTAssertFalse(try UserSettingsSyncManager.shared.sends(db, after: result))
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
        let sync = UserSettingsSyncManager.shared
        func merge(_ here: UserSettings, _ there: UserSettings, since previous: UserSettings) throws
            -> UserSettingsSyncManager.SettingsMergePlan {
            try sync.planSettingsMerge(
                localSettings: here, localReadings: [], remoteSettings: there, remoteReadings: [],
                lastExport: .distantPast, base: .init(source: "test", token: nil, readingIDs: [], settings: previous)
            )
        }
        let plan = try merge(local, remote, since: base)
        let both = try XCTUnwrap(plan.settings)
        XCTAssertEqual(both.continueKeeps, id)
        XCTAssertEqual(both.planReaderCount, 3)
        XCTAssertTrue(sync.sends(plan, for: local, to: remote))

        // Only the older build's row changed, losing a previously agreed field.
        let lost = try merge(both, remote, since: both)
        XCTAssertEqual((lost.settings ?? both).continueKeeps, id)
        XCTAssertTrue(sync.sends(lost, for: both, to: remote))
        let restored = try merge(remote, both, since: both)
        XCTAssertEqual(restored.settings?.continueKeeps, id)
        XCTAssertFalse(sync.sends(restored, for: remote, to: both))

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
        func readings(_ ids: [String], at time: Double = 100) -> [CompletedReading] {
            ids.map { CompletedReading(id: $0, completedAt: Date(timeIntervalSince1970: time)) }
        }
        let merge = UserSettingsSyncManager.MergeResult(remoteSettings: settings, remoteReadings: readings(["a", "b"]))
        XCTAssertFalse(sync.shouldPublish(settings, readings: readings(["b", "a"]), after: merge))
        XCTAssertTrue(sync.shouldPublish(settings, readings: readings(["a", "b", "c"]), after: merge))
        XCTAssertTrue(sync.shouldPublish(settings, readings: readings(["b"]), after: merge))
        XCTAssertTrue(sync.shouldPublish(settings, readings: readings(["a", "c"]), after: merge))
        XCTAssertTrue(sync.shouldPublish(settings, readings: readings(["a", "b"], at: 200), after: merge))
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
            remote, readings: [], lastExport: .distantPast,
            base: .init(source: "test", token: nil, readingIDs: [], settings: old), into: db
        )
        XCTAssertFalse(try sync.sends(db, after: merge))
        try db.setKept(true, id: "decks")
        let outgoing = try db.syncSnapshot().settings
        XCTAssertEqual(outgoing.continueKeeps, "books,decks")
        XCTAssertTrue(try sync.sends(db, after: merge))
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
            remote, readings: [reading], lastExport: .distantPast,
            base: .init(source: "test", token: nil, readingIDs: [], settings: old), into: db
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
                .init(settings: row, updatedAt: row.updatedAt, readings: [])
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

    func testAMergeThatMovesOnlyTheTimeIsReadAtOnce() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let db = UserDatabase(directory: root)
        let later = Date(timeIntervalSince1970: 4_000_000_000)
        XCTAssertLessThan(db.getSettings().updatedAt, later)
        try db.mergeSettings { _, _ in .init(settings: nil, updatedAt: later, readings: []) }
        XCTAssertEqual(db.getSettings().updatedAt, later)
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
                    let sync = UserSettingsSyncManager.shared
                    return try sync.sends(phone, after: sync.mergeRemoteRows(
                        row, readings: [], planLedger: (phone === a ? b : a).planProgress(),
                        lastExport: .distantPast,
                        base: .init(source: "test", token: nil, readingIDs: [], settings: base), into: phone
                    ))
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

    /// Also where the plan ledger has no mark for a plan, or can't be read.
    @MainActor
    func testAMergeKeepsThePlansOfBothRowsInTheLibrarysOrder() throws {
        func row(_ plans: String, at time: Double) -> UserSettings {
            var settings = UserSettings()
            settings.selectedPlanIds = plans
            settings.updatedAt = Date(timeIntervalSince1970: time)
            return settings
        }
        let sync = UserSettingsSyncManager.shared, library = row("y,a", at: 200)
        for base in [nil, row("a,b", at: 50), row("y,a", at: 50)] {
            for time in [100.0, 300.0] {
                let local = row("a,b,x", at: time)
                let plan = try sync.planSettingsMerge(
                    localSettings: local, localReadings: [], remoteSettings: library, remoteReadings: [],
                    lastExport: .distantPast,
                    base: base.map { .init(source: "test", token: nil, readingIDs: [], settings: $0) }
                )
                XCTAssertEqual(plan.settings?.selectedPlanIds, "y,a,b,x")
                XCTAssertTrue(sync.sends(plan, for: local, to: library))
            }
        }
    }

    /// A phone syncing its plans through a bundle held in the test.
    @MainActor
    private final class PlanPhone {
        let database: UserDatabase
        private let suite = TemporaryDefaults()
        private let name: String
        private static var revision = 0

        init(_ name: String, in root: URL) {
            self.name = name
            database = UserDatabase(directory: root.appendingPathComponent(name))
        }

        var settings: UserSettings { get throws { try database.syncSnapshot().settings } }
        var plans: [String] { get throws { try settings.planIds } }
        var readings: [String] { get throws { try database.syncSnapshot().readings.map(\.id) } }

        var hasUnsyncedChanges: Bool {
            get throws { UserDatabase.hasUnsyncedChanges(in: try settings, defaults: suite.defaults) }
        }

        /// `meanwhile` is what another device writes before this one does.
        func sync(_ bundle: inout LampSyncSettingsBundle, versions: [LampSyncSettingsBundle] = [],
                  at server: String = "plans",
                  meanwhile: (inout LampSyncSettingsBundle) throws -> Void = { _ in }) async throws {
            Self.revision += 1
            let part = PhoneSettingsPart(source: "\(server)-\(name)", defaults: suite.defaults, database: database,
                                         reading: BookReadingState.store(defaults: suite.defaults))
            try await part.receive(.init(bundle: bundle, revision: "read-\(Self.revision)", versions: versions.map {
                .init(bundle: $0, revision: "version-\(Self.revision)")
            }))
            try meanwhile(&bundle)
            try part.contribute(&bundle)
            try part.committed(.init(bundle: bundle, revision: "written-\(Self.revision)"))
            try await part.finish()
        }

        /// Reads a bundle and gets no further.
        func prepare(from bundle: LampSyncSettingsBundle) async throws {
            try await PhoneSettingsPart(
                source: "plans-\(name)", defaults: suite.defaults, database: database,
                reading: BookReadingState.store(defaults: suite.defaults)
            ).receive(.init(bundle: bundle, revision: "read"))
        }

        private var agreed: Data? { suite.defaults.data(forKey: "UserSettingsSync.readingsBase.v1") }
        var hasAgreed: Bool { agreed != nil }

        /// What the last finished pass agreed.
        func base() throws -> UserSettingsSyncManager.SettingsSyncBase {
            let data = try XCTUnwrap(agreed)
            return try JSONDecoder().decode(UserSettingsSyncManager.SettingsSyncBase.self, from: data)
        }

        /// Settings changed, later than anything done before.
        func choose(_ change: (inout UserSettings) -> Void) async throws {
            try await Task.sleep(for: .milliseconds(5))
            try database.updateSettings(change)
            try await Task.sleep(for: .milliseconds(5))
        }

        /// Chosen or dropped, later than anything done before it.
        func follow(_ plan: String, _ follows: Bool) async throws {
            try await choose { if follows { $0.addPlan(plan) } else { $0.removePlan(plan) } }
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
    func testAPlanMissingFromARowWithNoLedgerForItStays() async throws {
        // No ledger at all, and one from a device that never heard of the plan.
        var stranger = LampSyncPlanProgress()
        stranger.recordSelection("a", at: 1)
        for ledger in ["none", "stranger"] {
            var (phones, bundle) = try await planPhones(["one", "two"])
            try rowAlone(false, "p", in: &bundle)
            if ledger == "stranger" { bundle.planProgress = try stranger.encoded() }
            for phone in phones + phones { try await phone.sync(&bundle) }
            for phone in phones {
                XCTAssertEqual(Set(try phone.plans), ["a", "p"], ledger)
                XCTAssertNil(try phone.database.planProgress()?.selections["p"]?.deletedAt, ledger)
            }
            XCTAssertEqual(Set(try rowPlans(in: &bundle)), ["a", "p"], ledger)
            try await assertSettled(phones, bundle, ledger)
        }
    }

    /// Everyone syncs twice more, and none of them changes the bundle.
    @MainActor
    private func assertSettled(_ phones: [PlanPhone], _ bundle: LampSyncSettingsBundle, _ what: String = "") async throws {
        var after = bundle
        for (number, phone) in (phones + phones).enumerated() {
            try await phone.sync(&after)
            XCTAssertEqual(after, bundle, "pass \(number) \(what)")
        }
        let ledger = try XCTUnwrap(LampSyncBundleLedgers.planProgress(in: bundle))
        for phone in phones {
            XCTAssertEqual(try phone.database.planProgress(), ledger, what)
            XCTAssertEqual(Set(try phone.plans), ledger.selectedPlanIDs, what)
            XCTAssertEqual(Set(try phone.readings), Set(ledger.completedReadings.keys), what)
        }
    }

    /// Where a plan's readings open.
    private struct Opening: Equatable {
        var inApp = true
        var app: String?

        init(inApp: Bool = true, app: String? = nil) { (self.inApp, self.app) = (inApp, app) }
        init(_ settings: UserSettings) { self.init(inApp: settings.planInAppBible, app: settings.planExternalBible) }

        func write(to settings: inout UserSettings) {
            settings.planInAppBible = inApp
            settings.planExternalBible = app
        }
    }

    private func opening(of phone: PlanPhone) throws -> Opening {
        Opening(try phone.database.syncSnapshot().settings)
    }

    private func rowSettings(in bundle: inout LampSyncSettingsBundle) throws -> UserSettings {
        try row(in: &bundle) { try XCTUnwrap(UserSettings.fetchOne($0, key: 1)) }
    }

    /// An iPhone on 2.0.0 or earlier sends its own choice with the rest of its row.
    private func olderPhone(
        opens opening: Opening, in bundle: inout LampSyncSettingsBundle, _ change: (inout UserSettings) -> Void = { _ in }
    ) throws {
        try row(in: &bundle) { db in
            var row = try XCTUnwrap(UserSettings.fetchOne(db, key: 1))
            opening.write(to: &row)
            change(&row)
            // Later than anything done here, so its row wins a tie of edits.
            row.updatedAt = Date().addingTimeInterval(60)
            try row.update(db)
        }
    }

    @MainActor
    private func openingPhone(_ name: String, _ opening: Opening) throws -> PlanPhone {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        addTeardownBlock { try? FileManager.default.removeItem(at: root) }
        let phone = PlanPhone(name, in: root)
        // Left as installed, it is nobody's edit.
        if opening != Opening() { try phone.database.updateSettings { opening.write(to: &$0) } }
        return phone
    }

    @MainActor
    func testJoiningALibraryKeepsWhereThisPhoneOpensReadings() async throws {
        for (own, theirs) in [
            (Opening(), Opening(inApp: false)),
            (Opening(), Opening(inApp: false, app: "Logos")),
            (Opening(inApp: false, app: "Logos"), Opening()),
            (Opening(inApp: false, app: "Logos"), Opening(app: "Olive Tree"))
        ] {
            let what = "\(own) joins \(theirs)"
            var bundle = LampSyncSettingsBundle()
            try await openingPhone("first", Opening()).sync(&bundle)
            try olderPhone(opens: theirs, in: &bundle) { $0.planWpm = 220 }
            let library = bundle.userSettings

            let joining = try openingPhone("joining", own)
            try await joining.sync(&bundle)
            XCTAssertEqual(try opening(of: joining), own, what)
            XCTAssertEqual(try joining.database.syncSnapshot().settings.planWpm, 220, what)
            XCTAssertEqual(bundle.userSettings, library, "Nothing of its own to send: \(what)")

            // One with something to send leaves the library's two as they were.
            let sending = try openingPhone("sending", own)
            try sending.database.updateSettings { $0.planReaderCount = 3 }
            try await sending.sync(&bundle)
            XCTAssertEqual(try opening(of: sending), own, what)
            let sent = try rowSettings(in: &bundle)
            XCTAssertEqual(Opening(sent), theirs, what)
            XCTAssertEqual(sent.planReaderCount, 3, what)
            XCTAssertEqual(sent.planWpm, 220, what)
        }
    }

    @MainActor
    func testALaterSyncKeepsWhereThisPhoneOpensReadings() async throws {
        let logos = Opening(inApp: false, app: "Logos"), oliveTree = Opening(app: "Olive Tree")
        for own in [Opening(), Opening(inApp: false, app: "YouVersion")] {
            let phone = try openingPhone("phone", own)
            try await phone.follow("a", true)
            var bundle = LampSyncSettingsBundle()
            for _ in 0..<2 { try await phone.sync(&bundle) }

            // Only the older phone's choice, which is nothing to take or send.
            try olderPhone(opens: logos, in: &bundle)
            var library = bundle.userSettings
            try await phone.sync(&bundle)
            XCTAssertEqual(try opening(of: phone), own)
            XCTAssertEqual(bundle.userSettings, library)

            // With a setting this phone takes.
            try olderPhone(opens: oliveTree, in: &bundle) { $0.planWpm = 220 }
            library = bundle.userSettings
            try await phone.sync(&bundle)
            XCTAssertEqual(try opening(of: phone), own)
            XCTAssertEqual(try phone.database.syncSnapshot().settings.planWpm, 220)
            XCTAssertEqual(bundle.userSettings, library)

            // With edits on both sides, merged one by one.
            try phone.database.updateSettings { $0.planReaderCount = 3 }
            try olderPhone(opens: logos, in: &bundle) { $0.planWpm = 230 }
            try await phone.sync(&bundle)
            XCTAssertEqual(try opening(of: phone), own)
            let merged = try rowSettings(in: &bundle)
            XCTAssertEqual(Opening(merged), logos)
            for settings in [merged, try phone.database.syncSnapshot().settings] {
                XCTAssertEqual(settings.planWpm, 230)
                XCTAssertEqual(settings.planReaderCount, 3)
            }

            // With an edit here alone.
            try phone.database.updateSettings { $0.planWpm = 240 }
            try await phone.sync(&bundle)
            XCTAssertEqual(try opening(of: phone), own)
            let sent = try rowSettings(in: &bundle)
            XCTAssertEqual(Opening(sent), logos)
            XCTAssertEqual(sent.planWpm, 240)
            try await assertSettled([phone], bundle)
        }
    }

    @MainActor
    func testPhonesThatOpenReadingsDifferentlyComeToRest() async throws {
        let logos = Opening(inApp: false, app: "Logos")
        let one = try openingPhone("one", logos), two = try openingPhone("two", Opening())
        try await one.follow("a", true)
        var bundle = LampSyncSettingsBundle()
        for phone in [one, two] { try await phone.sync(&bundle) }
        XCTAssertEqual(Opening(try rowSettings(in: &bundle)), Opening(), "The first to publish sends no choice of its own")
        try await assertSettled([one, two], bundle)
        XCTAssertEqual(try opening(of: one), logos)
        XCTAssertEqual(try opening(of: two), Opening())

        // A new choice asks for a sync, which has nothing to send and settles it.
        try one.database.updateSettings { Opening().write(to: &$0) }
        try two.database.updateSettings { logos.write(to: &$0) }
        for phone in [one, two] {
            XCTAssertTrue(try phone.hasUnsyncedChanges)
            let library = bundle.userSettings
            try await phone.sync(&bundle)
            XCTAssertEqual(bundle.userSettings, library)
            XCTAssertFalse(try phone.hasUnsyncedChanges)
        }
        try await assertSettled([one, two], bundle)
        XCTAssertEqual(try opening(of: one), Opening())
        XCTAssertEqual(try opening(of: two), logos)
    }

    /// iCloud Drive can keep a second copy of the bundle beside the current one.
    @MainActor
    func testResolvingTwoCopiesOfALibraryKeepsWhereReadingsOpenInIt() async throws {
        let logos = Opening(inApp: false, app: "Logos"), own = Opening(app: "YouVersion")
        let phone = try openingPhone("phone", own)
        var current = LampSyncSettingsBundle()
        try await phone.sync(&current)
        var version = current
        try olderPhone(opens: logos, in: &version)
        try olderPhone(opens: Opening(app: "Olive Tree"), in: &current)
        try await phone.sync(&current, versions: [version])
        XCTAssertEqual(Opening(try rowSettings(in: &current)), Opening(app: "Olive Tree"))

        // A current copy with no row, as a Mac writes an empty library.
        current.userSettings = nil
        try await phone.sync(&current, versions: [version])
        XCTAssertEqual(Opening(try rowSettings(in: &current)), logos)
        XCTAssertEqual(try opening(of: phone), own)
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
    func testAReadingMissingFromARowWithNoLedgerForItStays() async throws {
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
                XCTAssertTrue(try phone.readings.contains(reading), what)
                XCTAssertNil(try phone.database.planProgress()?.readings[reading]?.deletedAt, what)
            }
            XCTAssertTrue(try rowReadings(in: &bundle).contains(reading), what)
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
    func testAPlanTheRowAndLedgerLackStaysBesideAChoiceTheyHold() async throws {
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
        for phone in phones { XCTAssertEqual(Set(try phone.plans), ["a", "p", "q"]) }
        XCTAssertEqual(try one.database.planProgress()?.selections["q"]?.presentSince, first)
        try await assertSettled(phones, bundle)
    }

    @MainActor
    func testAPlanInARowAloneIsNotFollowedAgainOnceDropped() async throws {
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
        XCTAssertEqual(try fresh.plans, ["a", "p"], "It can't know of the drop yet")
        phones.append(fresh)
        for phone in phones + phones { try await phone.sync(&bundle) }
        for phone in phones { XCTAssertEqual(try phone.plans, ["a"]) }
        try await assertSettled(phones, bundle)
    }

    /// Followed since before the phone kept times.
    private func holdSinceBefore(_ plan: String, on phone: PlanPhone) throws {
        try phone.database.importRealm(plans: [plan], readings: []) { _ in }
        XCTAssertEqual(try phone.database.planProgress()?.selections[plan], .init(presentSince: 1))
    }

    /// Makes `write` on the finished readings fail for as long as `body` runs.
    @MainActor
    private func refusing(_ write: String, on phone: PlanPhone, _ body: () async throws -> Void) async throws {
        let queue = try DatabaseQueue(path: phone.database.databaseURL.path)
        try await queue.write {
            try $0.execute(sql: """
                CREATE TRIGGER refuse_reading BEFORE \(write) ON completed_readings
                BEGIN SELECT RAISE(ABORT, 'refused'); END
                """)
        }
        try await body()
        try await queue.write { try $0.execute(sql: "DROP TRIGGER refuse_reading") }
        try queue.close()
    }

    /// As an iPhone on 2.0.0 or 2.0.1 syncs: a plan the row brings is a choice
    /// made now, unless the ledger beside it has a time above 0 for it. One
    /// joining the library leaves it at 0.
    @MainActor
    private func syncAsReleased(_ phone: PlanPhone, _ bundle: inout LampSyncSettingsBundle) async throws {
        let marks = LampSyncBundleLedgers.planProgress(in: bundle)?.selections ?? [:], held = try phone.plans
        let undated = try rowPlans(in: &bundle).filter {
            !held.contains($0) && max(marks[$0]?.presentSince ?? 0, marks[$0]?.deletedAt ?? 0) == 0
        }
        let joining = !phone.hasAgreed
        if !joining { for plan in undated { try await phone.follow(plan, true) } }
        try await phone.sync(&bundle)
        guard joining else { return }
        let queue = try DatabaseQueue(path: phone.database.databaseURL.path)
        for plan in undated {
            try putAtZero(plan, in: &bundle)
            let own = try atZero(plan, in: XCTUnwrap(phone.database.planProgress()))
            try await queue.write { try $0.execute(sql: "UPDATE plan_progress SET ledger = ?", arguments: [own]) }
        }
        try queue.close()
    }

    /// The bundle as an iPhone on 2.0.0 or 2.0.1, or a Mac, leaves a plan
    /// whose time nobody knows: at 0.
    private func putAtZero(_ plan: String, in bundle: inout LampSyncSettingsBundle) throws {
        bundle.planProgress = try atZero(plan, in: XCTUnwrap(LampSyncBundleLedgers.planProgress(in: bundle)))
    }

    private func atZero(_ plan: String, in ledger: LampSyncPlanProgress) throws -> Data {
        var file = try XCTUnwrap(JSONSerialization.jsonObject(with: ledger.encoded()) as? [String: Any])
        var marks = try XCTUnwrap(file["selections"] as? [String: [String: Any]])
        marks[plan] = ["presentSince": 0]
        file["selections"] = marks
        let data = try JSONSerialization.data(withJSONObject: file)
        XCTAssertEqual(try LampSyncPlanProgress.decode(data).selections[plan], .init(presentSince: 0))
        return data
    }

    /// A third device brings a plan from an old Lamp. A phone that has it drops
    /// it while offline, before a released one has heard of it.
    @MainActor
    func testAPlanFromAnOldLampStaysDroppedBesideAReleasedPhone() async throws {
        for (atZero, joins) in [(true, false), (false, false), (true, true)] {
            let what = "at 0: \(atZero), joins: \(joins)"
            var (phones, bundle) = try await planPhones(joins ? ["new", "third"] : ["new", "third", "released"])
            if joins {
                let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
                addTeardownBlock { try? FileManager.default.removeItem(at: root) }
                phones.append(PlanPhone("released", in: root))
            }
            let new = phones[0], third = phones[1], released = phones[2]
            try holdSinceBefore("old", on: third)
            try await third.sync(&bundle)
            if atZero { try putAtZero("old", in: &bundle) }
            try await new.sync(&bundle)
            XCTAssertEqual(try new.plans, ["a", "p", "old"], what)

            try await new.follow("old", false)
            try await syncAsReleased(released, &bundle)
            XCTAssertEqual(try released.plans, ["a", "p", "old"], what)
            try await new.sync(&bundle)
            try await syncAsReleased(released, &bundle)
            try await third.sync(&bundle)
            for phone in phones { XCTAssertEqual(try phone.plans, ["a", "p"], what) }
            try await assertSettled(phones, bundle, what)
        }
    }

    @MainActor
    func testAPlanAtZeroInTheLibraryIsRaisedOnce() async throws {
        var (phones, bundle) = try await planPhones(["new", "other"])
        try holdSinceBefore("old", on: phones[1])
        try await phones[1].sync(&bundle)
        try putAtZero("old", in: &bundle)
        let row = bundle.userSettings
        try await phones[0].sync(&bundle)
        XCTAssertEqual(LampSyncBundleLedgers.planProgress(in: bundle)?.selections["old"], .init(presentSince: 1))
        XCTAssertEqual(bundle.userSettings, row)
        try await assertSettled(phones, bundle)
    }

    /// As a Mac keeps one the library has lost. Only a plan still followed is
    /// raised, and in the first bundle a phone sends it in, or a released one
    /// could date it after a drop made here next.
    @MainActor
    func testAPlanAtZeroInTheLedgerAloneIsSentRaisedAndStaysDropped() async throws {
        let reading = "a_1_0_2026"
        for hasRow in [true, false] {
            let what = "a row: \(hasRow)"
            var (phones, bundle) = try await planPhones(["new", "released"])
            let new = phones[0], released = phones[1]
            try macRecords(in: &bundle) { ledger, _ in
                ledger.recordHeld(completed: [reading: 0], selected: ["old": 0, "gone": 0])
                ledger.recordDeselection("gone", at: 5)
            }
            if !hasRow { bundle.userSettings = nil }
            try await new.sync(&bundle)
            XCTAssertEqual(try new.plans, ["a", "p", "old"], what)
            XCTAssertEqual(try rowPlans(in: &bundle), ["a", "p", "old"], what)
            let sent = try XCTUnwrap(LampSyncBundleLedgers.planProgress(in: bundle))
            XCTAssertEqual(sent.selections["old"], .init(presentSince: 1), what)
            XCTAssertEqual(sent.selections["gone"], .init(presentSince: 0, deletedAt: 5), what)
            XCTAssertEqual(sent.readings[reading], .init(presentSince: 0), what)

            try await new.follow("old", false)
            try await syncAsReleased(released, &bundle)
            XCTAssertEqual(try released.plans, ["a", "p", "old"], what)
            try await new.sync(&bundle)
            try await syncAsReleased(released, &bundle)
            for phone in phones { XCTAssertEqual(try phone.plans, ["a", "p"], what) }
            try await assertSettled(phones, bundle, what)
        }
    }

    /// Such a phone can't date what is done on it, and keeps the ledger as it
    /// is, but takes what the others cleared rather than send it back.
    @MainActor
    func testAPhoneThatCannotReadItsLedgerStillTakesWhatOthersClear() async throws {
        let cleared = "p_1_0_2026", kept = "a_1_0_2026"
        var (phones, bundle) = try await planPhones(["damaged", "two"])
        let damaged = phones[0], two = phones[1]
        for reading in [cleared, kept] { try await damaged.finish(reading, true) }
        for phone in phones + phones { try await phone.sync(&bundle) }
        let bytes = Data("damaged".utf8), queue = try DatabaseQueue(path: damaged.database.databaseURL.path)
        defer { try? queue.close() }
        try await queue.write { try $0.execute(sql: "UPDATE plan_progress SET ledger = ?", arguments: [bytes]) }
        XCTAssertNil(try damaged.database.planProgress())

        try await two.finish(cleared, false)
        try await two.follow("p", false)
        try await two.sync(&bundle)
        let sent = bundle
        for phone in [damaged, two, damaged, two] {
            try await phone.sync(&bundle)
            XCTAssertEqual(bundle, sent)
            XCTAssertEqual(try phone.readings, [kept])
            XCTAssertEqual(try phone.plans, ["a"])
        }
        let ledger = try await queue.read { try Data.fetchOne($0, sql: "SELECT ledger FROM plan_progress") }
        XCTAssertEqual(ledger, bytes)
    }

    /// Its clock can be behind, or the answer an old one. The plan followed
    /// here since is still to be sent when the pass stops there.
    @MainActor
    func testAPlanStaysUnsentWhereAPassStopsAfterTakingAnOlderRow() async throws {
        var (phones, bundle) = try await planPhones(["one", "two"])
        let one = phones[0]
        try await one.follow("q", true)
        try row(in: &bundle) { db in
            var row = try XCTUnwrap(UserSettings.fetchOne(db, key: 1))
            row.planWpm = 220
            row.updatedAt.addTimeInterval(-3_600)
            try row.update(db)
        }
        try await one.prepare(from: bundle)
        XCTAssertEqual(try one.database.syncSnapshot().settings.planWpm, 220)
        XCTAssertEqual(try one.plans, ["a", "p", "q"])
        XCTAssertTrue(try one.hasUnsyncedChanges)
        for phone in phones + phones { try await phone.sync(&bundle) }
        XCTAssertFalse(try one.hasUnsyncedChanges)
        XCTAssertEqual(try phones[1].plans, ["a", "p", "q"])
        try await assertSettled(phones, bundle)
    }

    /// The older row has the plan as it is here, so only the marks and the
    /// time say that the choice here is still to be sent.
    @MainActor
    func testAPlanChoiceStaysUnsentBesideAnOlderRowThatListsTheSame() async throws {
        for follows in [true, false] {
            let what = follows ? "followed" : "dropped"
            var (phones, bundle) = try await planPhones(["one", "two"])
            let one = phones[0]
            if !follows { try await one.follow("p", false) }
            try await one.choose { $0.planWpm = 220 }
            try await one.sync(&bundle)
            var older = bundle
            try await one.follow("p", !follows)
            try await one.choose { $0.planWpm = 260 }
            try await one.sync(&bundle)
            XCTAssertFalse(try one.hasUnsyncedChanges, what)

            try await one.follow("p", follows)
            XCTAssertEqual(try rowPlans(in: &older), try one.plans, what)
            try await one.prepare(from: older)
            XCTAssertEqual(try one.settings.planWpm, 220, what)
            XCTAssertEqual(try one.plans.contains("p"), follows, what)
            XCTAssertTrue(try one.hasUnsyncedChanges, what)
            for phone in phones + phones { try await phone.sync(&bundle) }
            XCTAssertFalse(try one.hasUnsyncedChanges, what)
            for phone in phones { XCTAssertEqual(try phone.plans.contains("p"), follows, what) }
            try await assertSettled(phones, bundle, what)
        }
    }

    /// An iPhone on 2.0.1 or earlier reads a reading named in its base and
    /// missing from the library as unticked there.
    @MainActor
    func testAFinishedPassNamesNoReadingAsAgreed() async throws {
        var (phones, bundle) = try await planPhones(["one"])
        try await phones[0].finish("p_1_0_2026", true)
        for _ in 0..<2 {
            try await phones[0].sync(&bundle)
            XCTAssertEqual(try rowReadings(in: &bundle), ["p_1_0_2026"])
            XCTAssertEqual(try phones[0].base().readingIDs, [])
        }
    }

    @MainActor
    func testAnOlderBundleReadAfterAFinishedPassTakesNothingAway() async throws {
        let reading = "p_1_0_2026"
        var (phones, bundle) = try await planPhones(["one", "two"])
        let one = phones[0]
        var older = bundle
        try await one.finish(reading, true)
        try await one.follow("q", true)
        try await one.sync(&bundle)
        let ledger = try one.database.planProgress()

        try await one.sync(&older)
        XCTAssertEqual(try one.readings, [reading])
        XCTAssertEqual(try one.plans, ["a", "p", "q"])
        XCTAssertEqual(try one.database.planProgress(), ledger, "Nothing is recorded as cleared")
        for phone in phones + phones { try await phone.sync(&bundle) }
        for phone in phones {
            XCTAssertEqual(try phone.readings, [reading])
            XCTAssertEqual(try phone.plans, ["a", "p", "q"])
        }
        try await assertSettled(phones, bundle)
    }

    @MainActor
    func testAnOlderBundleLeavesAPlanFollowedSinceNobodyKnowsWhen() async throws {
        var (phones, bundle) = try await planPhones(["one", "two"])
        let one = phones[0]
        var older = bundle
        try holdSinceBefore("old", on: one)
        try await one.sync(&bundle)

        try await one.sync(&older)
        XCTAssertEqual(try one.plans, ["a", "p", "old"])
        XCTAssertEqual(try one.database.planProgress()?.selections["old"], .init(presentSince: 1))
        for phone in phones + phones { try await phone.sync(&bundle) }
        for phone in phones {
            XCTAssertEqual(try phone.plans, ["a", "p", "old"])
            XCTAssertEqual(try phone.database.planProgress()?.selections["old"], .init(presentSince: 1), "Passed on, not chosen")
        }
        try await assertSettled(phones, bundle)
    }

    @MainActor
    func testAnOlderBundleDoesNotBringBackADroppedPlan() async throws {
        var (phones, bundle) = try await planPhones(["one", "two"])
        let one = phones[0]
        try holdSinceBefore("old", on: one)
        try await one.sync(&bundle)
        var older = bundle
        try await one.follow("old", false)
        try await one.sync(&bundle)
        let mark = try XCTUnwrap(one.database.planProgress()?.selections["old"])

        try await one.sync(&older)
        XCTAssertEqual(try one.plans, ["a", "p"])
        XCTAssertEqual(try one.database.planProgress()?.selections["old"], mark, "No choice is dated")
        for phone in phones + phones { try await phone.sync(&bundle) }
        for phone in phones { XCTAssertEqual(try phone.plans, ["a", "p"]) }
        try await assertSettled(phones, bundle)
    }

    @MainActor
    func testALibraryRestoredFromABackupGetsItsProgressBack() async throws {
        let reading = "p_1_0_2026"
        var (phones, bundle) = try await planPhones(["one", "two"])
        let backup = bundle
        try await phones[0].finish(reading, true)
        try await phones[0].follow("q", true)
        for phone in phones + phones { try await phone.sync(&bundle) }

        bundle = backup
        try await phones[1].sync(&bundle)
        XCTAssertEqual(try rowReadings(in: &bundle), [reading])
        XCTAssertEqual(try rowPlans(in: &bundle), ["a", "p", "q"])
        try await assertSettled(phones, bundle)
    }

    /// An iPhone on 2.0.0 sends a removal in the row and the ledger alike.
    @MainActor
    func testARemovalInRowAndLedgerIsTakenAndNothingIsSent() async throws {
        let reading = "p_1_0_2026"
        var (phones, bundle) = try await planPhones(["one", "two"])
        let one = phones[0], two = phones[1]
        try await one.finish(reading, true)
        for phone in phones + phones { try await phone.sync(&bundle) }
        try await two.finish(reading, false)
        try await two.follow("p", false)
        try await two.sync(&bundle)

        let sent = bundle
        try await one.sync(&bundle)
        XCTAssertEqual(try one.readings, [])
        XCTAssertEqual(try one.plans, ["a"])
        XCTAssertEqual(bundle, sent)
        try await assertSettled(phones, bundle)
    }

    @MainActor
    func testATickHereIsNeverTakenOffToBePutBack() async throws {
        let reading = "p_1_0_2026"
        // Unticked there, then unticked and ticked again here.
        var (phones, bundle) = try await planPhones(["one", "two"])
        try await phones[0].finish(reading, true)
        for phone in phones + phones { try await phone.sync(&bundle) }
        try await phones[1].finish(reading, false)
        try await phones[1].sync(&bundle)
        try await phones[0].finish(reading, false)
        try await phones[0].finish(reading, true)
        try await refusing("INSERT", on: phones[0]) { try await phones[0].sync(&bundle) }
        XCTAssertEqual(try phones[0].readings, [reading])
        for phone in phones + phones { try await phone.sync(&bundle) }
        XCTAssertEqual(try phones[1].readings, [reading])
        try await assertSettled(phones, bundle)
    }

    /// The library's row still has the reading unticked and the plan dropped
    /// here, and a new plan. What the row brings is undone with the failure.
    @MainActor
    func testAPassThatCannotTakeAReadingOffChangesNothing() async throws {
        let reading = "p_1_0_2026"
        var (phones, bundle) = try await planPhones(["one", "two"])
        try await phones[0].finish(reading, true)
        for phone in phones + phones { try await phone.sync(&bundle) }
        try await phones[1].follow("q", true)
        try await phones[1].sync(&bundle)
        try await phones[0].finish(reading, false)
        try await phones[0].follow("p", false)
        let before = try phones[0].database.syncSnapshot(), ledger = try phones[0].database.planProgress()
        let sent = bundle
        try await refusing("DELETE", on: phones[0]) {
            do {
                try await phones[0].sync(&bundle)
                XCTFail("Expected the reading not to be taken off")
            } catch let error as GRDB.DatabaseError { XCTAssertEqual(error.message, "refused") }
        }
        XCTAssertEqual(try phones[0].database.syncSnapshot().settings, before.settings)
        XCTAssertEqual(try phones[0].database.syncSnapshot().readings, before.readings)
        XCTAssertEqual(try phones[0].database.planProgress(), ledger)
        XCTAssertEqual(bundle, sent)
        for phone in phones + phones { try await phone.sync(&bundle) }
        for phone in phones {
            XCTAssertEqual(try phone.readings, [])
            XCTAssertEqual(try phone.plans, ["a", "q"])
        }
        try await assertSettled(phones, bundle)
    }

    @MainActor
    func testWhatTheMacClearsInTheLedgerAloneIsSentInTheRowOnce() async throws {
        let reading = "p_1_0_2026"
        var (phones, bundle) = try await planPhones(["one", "two"])
        try await phones[0].finish(reading, true)
        for phone in phones + phones { try await phone.sync(&bundle) }
        try macRecords(in: &bundle) {
            $0.recordUncompletion(reading, at: $1)
            $0.recordDeselection("p", at: $1)
        }
        XCTAssertEqual(try rowReadings(in: &bundle), [reading])

        try await phones[0].sync(&bundle)
        XCTAssertEqual(try phones[0].readings, [])
        XCTAssertEqual(try phones[0].plans, ["a"])
        XCTAssertEqual(try rowReadings(in: &bundle), [])
        XCTAssertEqual(try rowPlans(in: &bundle), ["a"])
        try await assertSettled(phones, bundle)
    }

    /// Its time decides which device's settings are later, so sending an
    /// untick, which the library's row still lacks, leaves it alone.
    @MainActor
    func testSendingARemovalIsNoEditOfTheSettings() async throws {
        let reading = "p_1_0_2026"
        var (phones, bundle) = try await planPhones(["one"])
        try await phones[0].finish(reading, true)
        try await phones[0].sync(&bundle)
        try await phones[0].finish(reading, false)
        try await phones[0].follow("p", false)
        let edited = try phones[0].database.syncSnapshot().settings
        try await phones[0].sync(&bundle)
        XCTAssertEqual(try phones[0].database.syncSnapshot().settings, edited)
        XCTAssertEqual(try rowReadings(in: &bundle), [])
        XCTAssertEqual(try rowPlans(in: &bundle), ["a"])
    }

    /// The drop or untick goes out with a setting taken from the library, and
    /// is no later a choice of the speed.
    @MainActor
    func testALaterSpeedStandsOverOneSentWithARemoval() async throws {
        let reading = "p_1_0_2026"
        for unticks in [false, true] {
            let what = unticks ? "unticked" : "dropped"
            var (phones, bundle) = try await planPhones(["one", "two"])
            let one = phones[0], two = phones[1]
            try await one.finish(reading, true)
            for phone in phones + phones { try await phone.sync(&bundle) }
            try await one.choose { $0.planWpm = 220 }
            if unticks { try await one.finish(reading, false) } else { try await one.follow("p", false) }
            try await two.choose { $0.planReaderCount = 2 }
            try await two.sync(&bundle)
            try await two.choose { $0.planWpm = 280 }
            for phone in [one, two, one] { try await phone.sync(&bundle) }
            for phone in phones {
                XCTAssertEqual(try phone.settings.planWpm, 280, what)
                XCTAssertEqual(try phone.settings.planReaderCount, 2, what)
                XCTAssertEqual(try phone.readings, unticks ? [] : [reading], what)
                XCTAssertEqual(try phone.plans, unticks ? ["a", "p"] : ["a"], what)
            }
            try await assertSettled(phones, bundle, what)
        }
    }

    @MainActor
    func testALaterSpeedStandsOverOneSentWithATickTakenIn() async throws {
        let reading = "p_1_0_2026"
        var (phones, bundle) = try await planPhones(["one", "two"])
        let one = phones[0], two = phones[1]
        try await one.choose { $0.planWpm = 220 }
        try await two.finish(reading, true)
        try await two.sync(&bundle)
        try await two.choose { $0.planWpm = 280 }
        for phone in [one, two, one] { try await phone.sync(&bundle) }
        for phone in phones {
            XCTAssertEqual(try phone.settings.planWpm, 280)
            XCTAssertEqual(try phone.readings, [reading])
        }
        try await assertSettled(phones, bundle)
    }

    /// A library put back to an earlier day, by a phone with nothing of its
    /// own to send but what that day lacks.
    @MainActor
    func testAnOlderRowTakenWholeKeepsItsTime() async throws {
        let reading = "p_1_0_2026"
        var (phones, bundle) = try await planPhones(["one", "two"])
        let one = phones[0], two = phones[1]
        try await one.choose { $0.planWpm = 220 }
        try await one.sync(&bundle)
        var older = bundle
        let time = try rowSettings(in: &older).updatedAt
        try await two.choose { $0.planWpm = 280 }
        try await one.choose { $0.planWpm = 260 }
        try await one.finish(reading, true)
        try await one.sync(&bundle)
        XCTAssertFalse(try one.hasUnsyncedChanges)

        try await one.sync(&older)
        XCTAssertEqual(try rowReadings(in: &older), [reading])
        for settings in [try one.settings, try rowSettings(in: &older)] {
            XCTAssertEqual(settings.planWpm, 220)
            XCTAssertEqual(settings.updatedAt, time)
        }
        for phone in [two, one] { try await phone.sync(&older) }
        for phone in phones { XCTAssertEqual(try phone.settings.planWpm, 280) }
        try await assertSettled(phones, older)
    }

    /// Ticked on the Mac before this phone reads the bundle, with and without
    /// a row beside it, and as the phone writes it.
    @MainActor
    func testATickInTheLedgerAloneIsNoEditOfTheSettings() async throws {
        let reading = "p_1_0_2026"
        for when in ["beside a row", "without one", "during the write"] {
            var (phones, bundle) = try await planPhones(["one"])
            let one = phones[0], before = try one.settings
            func tick(_ bundle: inout LampSyncSettingsBundle) throws {
                try macRecords(in: &bundle) { $0.recordCompletion(reading, at: $1) }
            }
            if when == "during the write" {
                try await one.sync(&bundle, meanwhile: tick)
            } else {
                try tick(&bundle)
                if when == "without one" { bundle.userSettings = nil }
                try await one.sync(&bundle)
                XCTAssertEqual(try rowReadings(in: &bundle), [reading], when)
            }
            XCTAssertEqual(try one.readings, [reading], when)
            XCTAssertEqual(try one.settings, before, when)
            XCTAssertFalse(try one.hasUnsyncedChanges, when)
            // What was ticked during the write is in the row from the next one.
            if when == "during the write" { try await one.sync(&bundle) }
            XCTAssertEqual(try rowReadings(in: &bundle), [reading], when)
            XCTAssertEqual(try one.settings, before, when)
            try await assertSettled(phones, bundle, when)
        }
    }

    @MainActor
    func testAPhoneBackFromWeeksOfflineTakesTheUntickAndKeepsItsOwnTicks() async throws {
        let unticked = "p_1_0_2026", again = "p_2_0_2026", own = "p_3_0_2026"
        var (phones, bundle) = try await planPhones(["one", "away"])
        let one = phones[0], away = phones[1]
        for reading in [unticked, again] { try await one.finish(reading, true) }
        for phone in phones + phones { try await phone.sync(&bundle) }

        for reading in [unticked, again] { try await one.finish(reading, false) }
        try await one.sync(&bundle)
        try await away.finish(own, true)
        // Unticked there first, so this tick is the later choice.
        try await away.finish(again, false)
        try await away.finish(again, true)
        for phone in [away, one] { try await phone.sync(&bundle) }
        for phone in phones { XCTAssertEqual(Set(try phone.readings), [again, own]) }
        try await assertSettled(phones, bundle)
    }

    @MainActor
    func testTwoServersUsedInTurnEndWithTheLastChoice() async throws {
        let reading = "p_1_0_2026"
        var (phones, home) = try await planPhones(["one"])
        let one = phones[0]
        try await one.finish(reading, true)
        try await one.sync(&home)
        var away = LampSyncSettingsBundle()
        try await one.sync(&away, at: "away")

        // Unticked and dropped while at home, with the other still holding both.
        try await one.finish(reading, false)
        try await one.follow("p", false)
        try await one.sync(&home)
        try await one.sync(&away, at: "away")
        XCTAssertEqual(try one.readings, [])
        XCTAssertEqual(try one.plans, ["a"])
        XCTAssertEqual(try rowReadings(in: &away), [])
        XCTAssertEqual(try rowPlans(in: &away), ["a"])

        // Followed and ticked again while away.
        try await one.follow("p", true)
        try await one.finish(reading, true)
        try await one.sync(&away, at: "away")
        try await one.sync(&home)
        XCTAssertEqual(try one.readings, [reading])
        XCTAssertEqual(Set(try one.plans), ["a", "p"])
        try await assertSettled(phones, home)
        try await one.sync(&away, at: "away")
        XCTAssertEqual(away.planProgress, home.planProgress)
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

    @concurrent func testPlanDaysAreGregorianWhateverTheDevicesCalendar() async throws {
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

    @concurrent func testContinueShowsCalendarDayWhileReadingsKeepTheLeapDaySlot() async throws {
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
    func testWhatArrivesOverLibraryOpensOnceAndBackLeadsToLibrary() throws {
        for item in [AppNavigator.Item.importedDecks, .readerChat(.init(id: "chat"))] {
            let navigator = AppNavigator.seeing()
            navigator.select(.library)
            navigator.present(item)
            let link = try XCTUnwrap(navigator.sheet())
            XCTAssertTrue(navigator.isPresented(link.id).wrappedValue)
            XCTAssertEqual(navigator.backList.map(\.displayName), ["Library"])
            navigator.pop()
            XCTAssertNil(navigator.sheet())
            XCTAssertEqual(navigator.selectedTab, .library)
            XCTAssertTrue(navigator.planBarVisible)
        }
        let navigator = AppNavigator.seeing()
        navigator.select(.library)
        navigator.openCover(.deck(.init(deck: .starter(), origin: .imported, modifiedAt: nil)))
        XCTAssertNotNil(navigator.cover)
        navigator.open(ContentView.reader(verseID: 43_011_035, translationID: nil, planMode: false))
        XCTAssertNil(navigator.cover)
        XCTAssertEqual(navigator.backList.map(\.displayName), ["Library"])
        navigator.pop()
        XCTAssertEqual(navigator.selectedTab, .library)
        XCTAssertTrue(navigator.path.isEmpty)
    }

    @MainActor
    func testModuleActionWaitsForTheLoadAndRunsOnce() {
        for action in [ModuleManagerView.Action.importModule, .createModule] {
            var opening = ModuleManagerView.InitialAction()
            XCTAssertNil(opening.take(action, isLoading: true))
            XCTAssertEqual(opening.take(action, isLoading: false), action)
            XCTAssertNil(opening.take(action, isLoading: false))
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
        let hidden = await listing.cards(titles: .init(held: [:]), keeps: [])
        XCTAssertTrue(hidden.isEmpty)
        let titles = WritingStore.Titles(held: [LampExactID("w"): "Writing"])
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
    func testLibraryOffersExactlyTheLandedPlacesAndOpensThem() {
        let landed: Set<LampLibraryPlace> = [.bibles, .commentaries, .books, .dictionaries, .plans, .quizzes, .notesAndHighlights, .chats, .writing, .decks, .modules]
        for ai in [false, true] {
            XCTAssertEqual(PhoneLibraryPlaces.groups(aiEnabled: ai), LampLibraryPlaces.groups(available: landed, aiEnabled: ai))
        }
        let navigator = AppNavigator(aiEnabled: { true })
        navigator.openReader()
        guard case .passage = navigator.path.first else { return XCTFail("Reader did not open") }
        let reader = navigator.path
        let screens: [(LampLibraryPlace, AppNavigator.Screen)] = [
            (.bibles, .bibles), (.commentaries, .commentaries), (.books, .books), (.dictionaries, .dictionaries), (.plans, .plans), (.writing, .writings),
            (.notesAndHighlights, .notesAndHighlights), (.chats, .chats), (.quizzes, .quizzes), (.decks, .decks), (.modules, .modules(nil))
        ]
        for (place, screen) in screens {
            PhoneLibraryPlaces.open(place, in: navigator)
            XCTAssertEqual(navigator.path, reader + [screen])
            XCTAssertEqual(navigator.currentPlace, place)
            navigator.openReader()
            XCTAssertEqual(navigator.path, reader)
        }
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

    private var second: LampAgentRemoteChatSummary {
        var chat = first
        chat.id = "a"
        chat.title = "A question"
        chat.subtitle = nil
        chat.updatedAt = Date(timeIntervalSince1970: 1)
        return chat
    }

    /// A writing's chat, its summary titled by what was first asked.
    private func writing(_ id: String, _ title: String?, asked: String = "Tighten the question") -> LampAgentRemoteChatSummary {
        .init(id: "writing:" + id, title: asked, subtitle: title, kind: LampAgentRemoteChatSummary.writing, writingID: id,
              provider: "claude", providerName: "Claude", acceptsMessages: true)
    }

    private var everyChat: [LampAgentRemoteChatSummary] {
        var other = writing("x", "Unknown")
        other.kind = "other"
        var nameless = writing("y", "Of no writing")
        nameless.writingID = nil
        return [first, writing("sunday", "Grace for Sunday"), other, nameless, second]
    }

    private func list(
        _ query: String = "", _ filter: ChatFilter = .all, chats: [LampAgentRemoteChatSummary]? = nil,
        phase: AgentRemoteClient.Phase = .connected("Mac"), current: Bool = true
    ) -> ChatList {
        ChatList(chats: chats ?? everyChat, phase: phase, paired: true, current: current, search: query, filter: filter)
    }

    private func ids(_ list: ChatList) -> [String] { list.rows.map(\.summary.id) }

    func testListsBothKindsInHostOrderUnderEachFilter() {
        XCTAssertEqual(ids(list()), ["z", "writing:sunday", "a"])
        XCTAssertEqual(ids(list("", .reader)), ["z", "a"])
        XCTAssertEqual(ids(list("", .writing)), ["writing:sunday"])
        XCTAssertEqual(ChatFilter.allCases.map(\.title), ["All", "Reader", "Writing"])
    }

    func testTheReadersPanelListsReaderChatsAlone() {
        XCTAssertEqual(ReaderChatList.readers(everyChat).map(\.id), ["z", "a"])
    }

    func testAWritingsChatIsNamedByItsWriting() throws {
        let row = try XCTUnwrap(ListedChat(writing("sunday", "Grace for Sunday")))
        XCTAssertEqual(row.title, "Grace for Sunday")
        XCTAssertNil(row.passage)
        XCTAssertEqual(ListedChat(writing("sunday", ""))?.title, "Tighten the question")
        XCTAssertEqual(ListedChat(first)?.passage, "Romans 5:20")
    }

    func testSearchesTheNamesOfBothKinds() {
        XCTAssertEqual(ids(list("  grace ")), ["z", "writing:sunday"])
        XCTAssertEqual(ids(list("grace", .writing)), ["writing:sunday"])
        XCTAssertEqual(ids(list("ROMANS 5")), ["z"])
        XCTAssertEqual(ids(list("question")), ["a"], "What was first asked of a writing isn't on its row")
        XCTAssertTrue(list("Claude").rows.isEmpty)
    }

    func testDisconnectKeepsLastListUntilRefresh() {
        for filter in ChatFilter.allCases {
            let stale = list("", filter, phase: .unavailable("Lost"), current: false)
            XCTAssertEqual(stale.status, .stale)
            XCTAssertEqual(stale.rows, list("", filter).rows)
            XCTAssertEqual(list("nothing", filter, phase: .searching, current: false).status, .stale)
            XCTAssertEqual(list("", filter, current: false).status, .refreshing)
            XCTAssertEqual(list("", filter).status, .current)
            XCTAssertEqual(list("", filter, phase: .needsCode(host: "Mac", notice: nil)).status, .unpaired)
            // The last list is still one with only the other kind in it.
            for only in [first, writing("sunday", "Sunday")] {
                XCTAssertEqual(list("", filter, chats: [only], phase: .searching, current: false).status, .stale)
            }
            for paired in [false, true] {
                let empty = ChatList(chats: [], phase: .searching, paired: paired, current: false, search: "", filter: filter)
                XCTAssertEqual(empty.status, paired ? .offline : .unpaired)
            }
        }
    }

    func testSaysWhatThereIsNoneOf() {
        XCTAssertNil(list().nothing)
        for filter in ChatFilter.allCases {
            XCTAssertEqual(list("", filter, chats: []).nothing, .chats(.all))
            XCTAssertEqual(list("Leviticus", filter).nothing, .matches)
            XCTAssertEqual(list("", filter, chats: [], current: false).nothing, .yet, "The Mac's list is still to come")
        }
        let readers = [first, second], writings = [writing("sunday", "Sunday")]
        XCTAssertEqual(list("", .writing, chats: readers).nothing, .chats(.writing))
        XCTAssertEqual(list("", .reader, chats: writings).nothing, .chats(.reader))
        XCTAssertEqual(list("Romans", .writing, chats: readers).nothing, .chats(.writing), "None to search")
        XCTAssertEqual(list("", .writing, chats: readers, phase: .searching, current: false).nothing, .chats(.writing))
        XCTAssertEqual(list("", .writing, chats: readers, current: false).nothing, .yet)
    }

    /// As a Mac lists a person's own writing beside a copy of it in a module.
    func testAWritingsChatListedTwiceIsThePersonsOwn() {
        var copy = writing("abc", "Copy")
        copy.acceptsMessages = false
        let own = writing("abc", "Own")
        for chats in [[first, copy, own, second], [first, own, copy, second]] {
            XCTAssertEqual(list(chats: chats).rows.map(\.title), ["Grâce", "Own", "A question"])
            XCTAssertEqual(list(chats: chats).rows.map(\.summary.acceptsMessages), [true, true, true])
            XCTAssertTrue(list("Copy", chats: chats).rows.isEmpty, "The row left out isn't found")
        }
    }

    func testWritingsWhoseIDsDifferByCaseAreTwoRows() {
        var sameName = first
        sameName.id = "abc"
        let rows = list(chats: [writing("abc", "Lower"), writing("ABC", "Upper"), sameName]).rows
        XCTAssertEqual(rows.map(\.title), ["Lower", "Upper", "Grâce"])
        XCTAssertEqual(Set(rows.map(\.id)).count, 3)
    }

    /// Runs with AI features on, as a demo turns them, whatever the setting:
    /// turned off, they close a client's chat.
    private func withDemo(_ demo: String, _ body: (AgentRemoteClient) -> Void) {
        func set(_ name: String?) {
            UserDefaults.standard.set(name, forKey: "AgentRemoteDemo")
            NotificationCenter.default.post(name: .userDatabaseDidChange, object: nil)
        }
        let before = UserDefaults.standard.string(forKey: "AgentRemoteDemo")
        set(demo)
        defer { set(before) }
        let client = AgentRemoteClient(memory: AgentRemoteMemory(storage: AgentRemoteTests.InMemorySecrets()),
                                       addressBook: AgentRemoteAddressBook(defaults: suite.defaults))
        client.start()
        body(client)
    }

    /// The ids of two writings can differ only by case, or only in how a
    /// letter is composed. Neither has the other's chat, draft or question.
    func testAWritingsChatIsMatchedByItsExactID() {
        var composed = writing("é", nil)
        XCTAssertTrue(composed.isAbout(writing: "é"))
        XCTAssertFalse(composed.isAbout(writing: "e\u{301}"))
        composed.writingID = nil
        XCTAssertFalse(composed.isAbout(writing: "é"))

        XCTAssertNotEqual(AgentRemoteClient.newChatKey(writing: "abc"), AgentRemoteClient.newChatKey(writing: "ABC"))

        withDemo("chat") { client in
            XCTAssertEqual(client.chatSummary(forWriting: "demo-elsewhere")?.id, "demo-elsewhere")
            XCTAssertNil(client.chatSummary(forWriting: "DEMO-ELSEWHERE"))
            client.show(chatID: "demo-elsewhere")
            XCTAssertTrue(client.isChatOpen(aboutWriting: "demo-elsewhere"))
            XCTAssertFalse(client.isChatOpen(aboutWriting: "DEMO-ELSEWHERE"))
        }
        for (id, isOpen) in [("demo", true), ("DEMO", false)] {
            withDemo("writing-chat") { client in
                XCTAssertEqual(client.chat?.summary.isAbout(writing: id), isOpen)
                let key = AgentRemoteClient.newChatKey(writing: id)
                XCTAssertEqual(client.places(with: key), isOpen ? [key, "demo-w"] : [key])
                XCTAssertEqual(client.places(with: "demo-w").contains(key), isOpen)
            }
        }
    }

    /// AI features turned off over a writing opened from Chats, as in another
    /// window: no way back from it leads to Chats.
    func testAIOffUnderAWritingLeavesNoWayBackToChats() {
        let ways: [(String, (AppNavigator) -> Void)] = [
            ("swiping", { $0.stack = [.chats] }), ("Back", { $0.pop() }),
            ("the Back menu", { $0.pop(to: $0.backList[0]) }),
            ("a wipe", { _ in NotificationCenter.default.post(name: .personalDataWiped, object: nil) }),
        ]
        let writing = Devotional(meta: .init(id: "a", title: "A", created: 1, lastModified: 1))
        for (name, goBack) in ways {
            for isOn in [true, false] {
                var aiEnabled = true
                let navigator = AppNavigator(aiEnabled: { aiEnabled })
                navigator.open(.chats)
                navigator.open(.writing(.init(linked: LinkedWriting(devotional: writing, moduleId: "m"))))
                aiEnabled = isOn
                navigator.redirectDisabledChats()
                XCTAssertEqual(navigator.path.map(\.place), [.chats, .writing], "The writing stays")
                goBack(navigator)
                XCTAssertEqual(navigator.path, isOn ? [.chats] : [], name)
            }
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
        let navigator = AppNavigator.seeing()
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

/// A Mac on this device's own loopback, which knows this device by a key and
/// lists these chats. Each holds one reply, "From" and the Mac's name. It
/// answers no question asked of it, until told to refuse them.
@MainActor
final class LoopbackMac {
    let host: AgentRemoteClient.Host
    let address: String
    let remembered: LampAgentRemoteRememberedHost
    private let listener: NWListener
    var chats: [LampAgentRemoteChatSummary]
    /// The questions asked, in a chat or to begin one.
    var asked: [String] { sent.map { $0.text ?? $0.newChat?.firstMessage ?? "" } }
    /// The messages they came in, whole.
    private(set) var sent: [LampAgentRemoteMessage] = []
    var requests: [UUID] { sent.compactMap(\.requestID) }
    /// Where each was to go and what with: the chat, or the writing a new
    /// one is about; the words chosen in it; and which copy it is.
    var targets: [String] {
        sent.map { message in
            let new = message.newChat
            let parts: [String?] = [message.chatID ?? new?.writingID ?? "reader's", message.selection ?? new?.selection,
                         (message.writingRevision ?? new?.writingRevision).map(String.init), message.writingDigest ?? new?.writingDigest]
            return parts.map { $0 ?? "-" }.joined(separator: " ")
        }
    }
    /// Who each new chat was to be with.
    var choices: [String] {
        sent.map { "\($0.newChat?.provider ?? "-") \($0.newChat?.model ?? "-") \($0.newChat?.effort ?? "-")" }
    }
    /// Who answers each: the chat's own provider, where there is one.
    private(set) var answering: [String?] = []
    /// The requests the snapshots name.
    var named: Set<UUID> = []
    var setup: LampAgentRemoteSetup?
    /// It says nothing on being asked to open a chat.
    var holdsOpening = false
    /// The chat the device follows, whose events alone it's sent.
    private(set) var followed: String?
    private var unanswered: [UUID] = []
    private let arrived: AsyncStream<NWConnection>.Continuation
    private var serving: Task<Void, Never>?
    private var links: [(host: LampAgentRemoteHostConnection, connection: NWConnection)] = []

    init(_ name: String, chats: [LampAgentRemoteChatSummary]) async throws {
        let parameters = NWParameters.tcp
        parameters.requiredLocalEndpoint = .hostPort(host: "127.0.0.1", port: .any)
        let listener = try NWListener(using: parameters)
        self.listener = listener
        self.chats = chats
        let key = LampAgentRemoteDeviceCredential.generate()
        remembered = .init(id: name, name: name, deviceID: key.deviceID, deviceKey: key.deviceKey,
                           hostSecret: LampAgentRemoteHandshake.generateHostSecret(), pairedAt: Date(timeIntervalSince1970: 1))
        let (connections, arrived) = AsyncStream<NWConnection>.makeStream()
        self.arrived = arrived
        listener.newConnectionHandler = { arrived.yield($0) }
        try await withCheckedThrowingContinuation { (ready: CheckedContinuation<Void, Error>) in
            listener.stateUpdateHandler = { [weak listener] state in
                switch state {
                case .ready: ready.resume()
                case .failed(let error): ready.resume(throwing: error)
                default: return
                }
                listener?.stateUpdateHandler = nil
            }
            listener.start(queue: .main)
        }
        let port = try XCTUnwrap(listener.port)
        host = .init(id: name, name: name, endpoint: .hostPort(host: "127.0.0.1", port: port))
        address = "127.0.0.1:\(port.rawValue)"
        serving = Task { [weak self] in
            for await connection in connections { self?.serve(connection) }
        }
    }

    func stop() {
        listener.cancel()
        arrived.finish()
        serving?.cancel()
        links.forEach { $0.connection.cancel() }
    }

    /// Waits until these are the questions it has been asked.
    func has(_ questions: [String]) async throws {
        let deadline = Date().addingTimeInterval(60)
        while asked != questions, Date() < deadline { try await Task.sleep(for: .milliseconds(20)) }
        XCTAssertEqual(asked, questions)
    }

    /// Refuses one question, or all it hasn't answered.
    func refuse(_ code: String = LampAgentRemoteFailure.busy, only request: UUID? = nil) {
        for id in unanswered where request == nil || id == request { send(.failed(code, "Busy", requestID: id)) }
        unanswered.removeAll { request == nil || $0 == request }
    }

    /// Says a chat isn't there: on being asked for it, or as it's deleted.
    func lose(_ chatID: String, for request: UUID? = nil) {
        send(.failed(LampAgentRemoteFailure.notFound, "Gone", requestID: request, chatID: chatID))
    }

    /// The network goes, with nothing said.
    func cut() { links.last?.connection.cancel() }

    /// Begins a turn with the question last asked, in a chat open already.
    func begin(in chatID: String) {
        guard followed == chatID, let id = unanswered.popLast(), let words = asked.last else { return }
        let question = LampAgentRemoteChatMessage(role: LampAgentRemoteChatMessage.user, text: words, date: Date(timeIntervalSince1970: 2))
        send(.event(.init(chatID: chatID, kind: LampAgentRemoteChatEvent.turnStarted, turnID: question.id, message: question, requestID: id)))
    }

    /// Begins a turn with a question asked elsewhere.
    func hear(in chatID: String) {
        let question = LampAgentRemoteChatMessage(role: LampAgentRemoteChatMessage.user, text: "Elsewhere", date: Date(timeIntervalSince1970: 2))
        send(.event(.init(chatID: chatID, kind: LampAgentRemoteChatEvent.turnStarted, turnID: question.id, message: question)))
    }

    /// Opens the new chat last asked for, which it doesn't list yet.
    func start(_ summary: LampAgentRemoteChatSummary) {
        followed = summary.id
        send(.snapshot(.init(summary: summary, messages: []), requestID: unanswered.last))
    }

    /// Opens a chat afresh on the device, as it is listed now.
    func show(_ chatID: String, for request: UUID? = nil) {
        guard let summary = chats.first(where: { $0.id == chatID }) else { return }
        let reply = LampAgentRemoteChatMessage(role: LampAgentRemoteChatMessage.assistant, text: "From \(host.name)",
                                               date: Date(timeIntervalSince1970: 1))
        send(.snapshot(.init(summary: summary, messages: [reply], askedBy: named.map { .init(messageID: UUID(), requestID: $0) }), requestID: request))
    }

    private func send(_ message: LampAgentRemoteMessage) {
        guard let last = links.indices.last else { return }
        perform(links[last].host.seal(message), last)
    }

    private func perform(_ effects: [LampAgentRemoteHostConnection.Effect], _ link: Int) {
        let connection = links[link].connection
        for effect in effects {
            switch effect {
            case .send(let data): connection.send(content: data, completion: .contentProcessed { _ in })
            case .received(let message): answer(message, link)
            case .close: connection.cancel()
            default: break
            }
        }
    }

    private func answer(_ message: LampAgentRemoteMessage, _ link: Int) {
        switch message.kind {
        case .listChats: perform(links[link].host.seal(.chats(chats)), link)
        case .getSetup: if let setup { perform(links[link].host.seal(.setup(setup)), link) }
        case .openChat:
            followed = message.chatID
            guard let id = message.chatID, !holdsOpening else { return }
            if chats.contains(where: { $0.id == id }) { show(id, for: message.requestID) } else { lose(id, for: message.requestID) }
        case .setChoices:
            guard let index = chats.firstIndex(where: { $0.id == message.chatID }) else { return }
            chats[index].provider = message.choices?.provider ?? chats[index].provider
            show(chats[index].id, for: message.requestID)
        case .closeChat: followed = nil
        case .send, .startChat:
            if let new = message.newChat { followed = new.writingID.map { "writing:" + $0 } ?? "new" }
            sent.append(message)
            let chat = chats.first { $0.id == message.chatID || $0.writingID != nil && $0.writingID == message.newChat?.writingID }
            answering.append(chat?.provider ?? message.newChat?.provider)
            if let id = message.requestID { unanswered.append(id) }
        default: break
        }
    }

    private func serve(_ connection: NWConnection) {
        links.append((.init(hostSecret: remembered.hostSecret), connection))
        connection.start(queue: .main)
        connection.send(content: links[links.count - 1].host.opening, completion: .contentProcessed { _ in })
        receive(on: connection, links.count - 1)
    }

    private func receive(on connection: NWConnection, _ link: Int) {
        connection.receive(minimumIncompleteLength: 1, maximumLength: 65_536) { [weak self] data, _, isComplete, error in
            MainActor.assumeIsolated {
                guard let self, let data, error == nil else { return connection.cancel() }
                let known = LampAgentRemoteCredential.device(.init(deviceID: self.remembered.deviceID, deviceKey: self.remembered.deviceKey))
                var pairing: LampAgentRemotePairingWindow?
                self.perform(self.links[link].host.receive(data, trusted: [known].compactMap { $0 }, pairing: &pairing), link)
                if isComplete { connection.cancel() } else { self.receive(on: connection, link) }
            }
        }
    }
}

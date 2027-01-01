import XCTest
import GRDB
import LampCore
import LampModuleKit
import RealmSwift
@testable import Lamp_Bible

final class RealmMigrationTests: XCTestCase {
    private var folder: URL!
    private var database: UserDatabase!
    private var file: URL { folder.appendingPathComponent("v4.realm") }
    private let companion = "the_bible_companion"
    private let junior = "the_childrens_bible_companion_junior_7_9_yrs"
    private let intermediate = "the_childrens_bible_companion_intermediate_10_12_yrs"

    override func setUpWithError() throws {
        folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        database = UserDatabase(directory: folder)
    }

    override func tearDownWithError() throws {
        database = nil
        try FileManager.default.removeItem(at: folder)
    }

    private func writeRealm(
        name: String = "v4.realm", plans: [Int] = [1, 3],
        ticks: [String] = ["1_10_0_2025", "1_10_1_2025", "3_2_0_2025", "3_3_0_2025", "1_1_0_2026"],
        hasUser: Bool = true, translationID: String? = "KJV", fontSize: Float = 22
    ) throws {
        try autoreleasepool {
            let realm = try Realm(configuration: .init(
                fileURL: folder.appendingPathComponent(name),
                schemaVersion: name == "default.realm" ? 1 : 2,
                objectTypes: [
                    StoreGenre.self, StoreBook.self, StoreTranslation.self, StoreCrossReference.self,
                    StoreVerse.self, StorePlan.self, StorePlanDay.self, StoreReading.self,
                    StoreReadingRange.self, StoreCompletedReading.self, StoreUser.self
                ]
            ))
            guard hasUser else { return }
            let user = StoreUser()
            user.planInAppBible = false
            user.planExternalBible = "com.example.bible"
            user.planWpm = 220.5
            user.planNotification = true
            user.planNotificationDate = try XCTUnwrap(Calendar.current.date(
                from: DateComponents(year: 2025, month: 1, day: 10, hour: 7, minute: 45)
            ))
            user.readerCrossReferenceSort = "v"
            user.readerFontSize = fontSize
            if let translationID {
                let translation = StoreTranslation()
                translation.id = 7
                translation.abbreviation = translationID
                user.readerTranslation = translation
            }
            for id in plans {
                let plan = StorePlan()
                plan.id = id
                user.plans.append(plan)
            }
            for id in ticks {
                let reading = StoreCompletedReading()
                reading.id = id
                user.completedReadings.append(reading)
            }
            try realm.write { realm.add(user) }
        }
    }

    private func migrate() {
        RealmMigrator.migrateIfNeeded(in: folder, database: database)
    }

    func testHasLegacyFile() throws {
        try Data().write(to: folder.appendingPathComponent("v4.realm.lock"))
        XCTAssertFalse(RealmMigrator.hasLegacyFile(in: folder))
        for name in ["default.realm", "v1.realm", "v2.realm", "v3.realm", "v4.realm"] {
            let url = folder.appendingPathComponent(name)
            try Data().write(to: url)
            XCTAssertTrue(RealmMigrator.hasLegacyFile(in: folder), name)
            try FileManager.default.removeItem(at: url)
            XCTAssertFalse(RealmMigrator.hasLegacyFile(in: folder))
        }
    }

    func testStoreUpgrade() throws {
        try writeRealm()
        let queue = try DatabaseQueue(path: folder.appendingPathComponent("user.db").path)
        try queue.write { db in
            try db.execute(sql: "UPDATE user_settings SET updated_at = ?", arguments: [Date(timeIntervalSince1970: 0)])
        }
        let before = database.getSettings()
        migrate()
        let settings = database.getSettings()
        XCTAssertEqual(settings.planIds, [companion, intermediate])
        XCTAssertEqual(settings.planExternalBible, "com.example.bible")
        XCTAssertEqual(settings.planWpm, 220.5)
        XCTAssertTrue(settings.planNotification)
        XCTAssertEqual(settings.planNotificationHour, 7)
        XCTAssertEqual(settings.planNotificationMinute, 45)
        XCTAssertEqual(settings.readerFontSize, 22)
        XCTAssertEqual(settings.readerCrossReferenceSort, "v")
        XCTAssertEqual(settings.readerTranslationId, "KJV")
        XCTAssertNotEqual(settings.updatedAt, before.updatedAt)
        let expected: Set<String> = [
            "\(companion)_10_0_2025", "\(companion)_10_1_2025", "\(intermediate)_2_0_2025",
            "\(intermediate)_3_0_2025", "\(companion)_1_0_2026"
        ]
        XCTAssertEqual(database.getCompletedReadingIds(), expected)
        XCTAssertEqual(database.getCompletedReadings(year: 2025).filter { $0.id.hasPrefix(companion + "_") }.count, 2)
        let progress = try XCTUnwrap(database.planProgress())
        XCTAssertEqual(Set(progress.selections.keys), Set(settings.planIds))
        XCTAssertEqual(Set(progress.readings.keys), expected)
        for row in try database.syncSnapshot().readings {
            XCTAssertEqual(progress.readings[row.id]?.presentSince, UserDatabase.milliseconds(row.completedAt))
        }
        XCTAssertFalse(FileManager.default.fileExists(atPath: file.path))
    }

    func testOnlyImportedPlansHaveAnUnknownSelectionTime() throws {
        try database.updateSettings { $0.addPlan(companion) }
        let chosen = try XCTUnwrap(database.planProgress()?.selections[companion]?.presentSince)
        XCTAssertGreaterThan(chosen, 0)
        try writeRealm()
        migrate()
        let progress = try XCTUnwrap(database.planProgress())
        XCTAssertEqual(progress.selections[companion]?.presentSince, chosen)
        XCTAssertEqual(progress.selections[intermediate]?.presentSince, 1)
        XCTAssertGreaterThan(try XCTUnwrap(progress.readings["\(companion)_10_0_2025"]?.presentSince), 0)
    }

    @MainActor
    private func firstSync(remoteLater: Bool, progress: LampSyncPlanProgress = .init()) async throws {
        let localTime = try database.syncSnapshot().settings.updatedAt
        let remote = folder.appendingPathComponent("remote.db")
        let queue = try DatabaseQueue(path: remote.path)
        try UserDatabase.migrator.migrate(queue)
        let plan = junior, time = localTime.addingTimeInterval(remoteLater ? 60 : -60)
        try await queue.write { db in
            try db.execute(sql: """
                UPDATE user_settings SET selected_plan_ids = ?, reader_font_size = 25, updated_at = ?
                """, arguments: [plan, time])
        }
        try queue.close()
        var bundle = LampSyncSettingsBundle(
            userSettings: try Data(contentsOf: remote), planProgress: try progress.encoded()
        )
        let suite = TemporaryDefaults()
        let part = PhoneSettingsPart(
            source: "realm-upgrade", defaults: suite.defaults, database: database,
            reading: BookReadingState.store(defaults: suite.defaults)
        )
        try await part.receive(.init(bundle: bundle, revision: "first"))
        try part.contribute(&bundle)
        let published = try XCTUnwrap(LampSyncBundleLedgers.planProgress(in: bundle))
        XCTAssertEqual(published.selectedPlanIDs, Set(try database.syncSnapshot().settings.planIds))
    }

    @MainActor
    func testFirstSyncWithNewerImportKeepsLibraryPlansAndFont() async throws {
        try writeRealm(ticks: [], fontSize: 16)
        migrate()
        try await firstSync(remoteLater: false)
        let settings = try database.syncSnapshot().settings
        XCTAssertEqual(settings.planIds, [junior, companion, intermediate])
        XCTAssertEqual(settings.readerFontSize, 25)
    }

    @MainActor
    func testFirstSyncWithNewerLibraryKeepsImportedPlans() async throws {
        // Re-adding lost selections from the ledger would sort them by ID.
        try writeRealm(plans: [3, 1], ticks: [])
        migrate()
        try await firstSync(remoteLater: true)
        XCTAssertEqual(try database.syncSnapshot().settings.planIds, [junior, intermediate, companion])
    }

    @MainActor
    func testFirstSyncHonorsPlansDroppedOnEitherDevice() async throws {
        try writeRealm(ticks: [])
        migrate()
        var remote = LampSyncPlanProgress()
        remote.recordDeselection(companion, at: 50)
        var local = LampSyncPlanProgress()
        local.recordDeselection(junior, at: 60)
        try database.applyPlanProgress(joining: [local])
        try await firstSync(remoteLater: false, progress: remote)
        XCTAssertEqual(try database.syncSnapshot().settings.planIds, [intermediate])
        XCTAssertEqual(try database.planProgress()?.selectedPlanIDs, [intermediate])
    }

    @MainActor
    func testWithABaseOnlyTheLedgerDropsAPlan() throws {
        try writeRealm(ticks: [])
        migrate()
        let agreed = try database.syncSnapshot().settings
        var remote = agreed
        remote.removePlan(companion)
        var dropped = LampSyncPlanProgress()
        dropped.recordDeselection(companion, at: 50)
        for (ledger, expected) in [
            (nil, [intermediate, companion]), (dropped, [intermediate])
        ] as [(LampSyncPlanProgress?, [String])] {
            _ = try UserSettingsSyncManager.shared.mergeRemoteRows(
                remote, readings: [], planLedger: ledger,
                lastExport: .distantPast,
                base: .init(source: "test", token: nil, readingIDs: [], settings: agreed), into: database
            )
            XCTAssertEqual(try database.syncSnapshot().settings.planIds, expected)
            XCTAssertEqual(try database.planProgress()?.selections[companion]?.deletedAt, ledger == nil ? nil : 50)
        }
    }

    func testOldDefaultFontUsesFactorySizeAndOtherSizesSurvive() throws {
        try writeRealm(fontSize: 16)
        migrate()
        let settings = try database.syncSnapshot().settings
        XCTAssertEqual(settings.readerFontSize, 18)
        XCTAssertEqual(settings.readerTranslationId, "KJV")
        try writeRealm(fontSize: 23)
        migrate()
        XCTAssertEqual(try database.syncSnapshot().settings.readerFontSize, 23)
    }

    private func failImport(on event: String) throws {
        let queue = try DatabaseQueue(path: folder.appendingPathComponent("user.db").path)
        try queue.write { db in
            try db.execute(sql: """
                CREATE TRIGGER reject_import BEFORE \(event)
                BEGIN SELECT RAISE(ABORT, 'forced import failure'); END
                """)
        }
        migrate()
        try queue.write { try $0.execute(sql: "DROP TRIGGER reject_import") }
        XCTAssertTrue(FileManager.default.fileExists(atPath: file.path))
    }

    func testLaterTickFailureRollsBackAndRetries() throws {
        try writeRealm()
        let original = try database.syncSnapshot().settings
        let ledger = try database.planProgress()
        try failImport(on: "INSERT ON completed_readings WHEN NEW.id = '\(intermediate)_2_0_2025'")
        let failed = try database.syncSnapshot()
        XCTAssertEqual(failed.settings, original)
        XCTAssertTrue(failed.readings.isEmpty)
        XCTAssertEqual(try database.planProgress(), ledger)
        migrate()
        XCTAssertEqual(database.getSettings().planIds, [companion, intermediate])
        XCTAssertEqual(database.getCompletedReadingIds().count, 5)
        XCTAssertFalse(FileManager.default.fileExists(atPath: file.path))
    }

    func testSettingsFailureThenRetryKeepsInterveningChoices() throws {
        try writeRealm()
        let original = try database.syncSnapshot().settings
        try failImport(on: "UPDATE ON user_settings")
        XCTAssertTrue(try database.syncSnapshot().readings.isEmpty)
        XCTAssertEqual(try database.syncSnapshot().settings, original)
        try database.updateSettings {
            $0.addPlan(junior)
            $0.addPlan(companion)
            $0.readerFontSize = 26
            $0.planNotificationHour = 9
            $0.readerTranslationId = "chosen"
        }
        let duplicate = "\(companion)_10_0_2025"
        let added = "\(junior)_8_0_2026"
        try database.addCompletedReading(duplicate)
        try database.addCompletedReading(added)
        let previous = try database.syncSnapshot().readings
        migrate()
        let result = try database.syncSnapshot()
        XCTAssertEqual(result.settings.planIds, [junior, companion, intermediate])
        XCTAssertEqual(result.settings.readerFontSize, 26)
        XCTAssertEqual(result.settings.readerTranslationId, "chosen")
        XCTAssertEqual(result.settings.planNotificationHour, 9)
        XCTAssertEqual(result.settings.planNotificationMinute, original.planNotificationMinute)
        XCTAssertEqual(result.settings.planWpm, 220.5)
        XCTAssertEqual(result.readings.count, 6)
        for row in previous { XCTAssertTrue(result.readings.contains(row)) }
        XCTAssertFalse(FileManager.default.fileExists(atPath: file.path))
    }

    func testRetryRespectsPlanAndTickRemovedAfterFailure() throws {
        try writeRealm()
        try failImport(on: "UPDATE ON user_settings")
        let tick = "\(companion)_10_0_2025"
        try database.updateSettings { $0.addPlan(companion) }
        try database.addCompletedReading(tick)
        try database.updateSettings { $0.removePlan(companion) }
        try database.removeCompletedReading(tick)
        let before = try XCTUnwrap(database.planProgress())
        migrate()
        XCTAssertEqual(try database.syncSnapshot().settings.planIds, [intermediate])
        XCTAssertFalse(database.isReadingCompleted(tick))
        XCTAssertEqual(database.getCompletedReadingIds().count, 4)
        let after = try XCTUnwrap(database.planProgress())
        XCTAssertEqual(after.selections[companion], before.selections[companion])
        XCTAssertEqual(after.readings[tick], before.readings[tick])
        XCTAssertFalse(RealmMigrator.hasLegacyFile(in: folder))
    }

    func testUnreadableFileSurvives() throws {
        for bytes in [Data("invalid Realm".utf8), Data()] {
            try bytes.write(to: file)
            migrate()
            XCTAssertEqual(try Data(contentsOf: file), bytes)
        }
    }

    func testEmptyRealmIsRemovedWithoutWriting() throws {
        try writeRealm(hasUser: false)
        let original = try database.syncSnapshot().settings
        migrate()
        XCTAssertFalse(FileManager.default.fileExists(atPath: file.path))
        XCTAssertEqual(try database.syncSnapshot().settings, original)
    }

    func testUnknownPlanAndUnexpectedIDs() throws {
        let odd = ["99_1_0_2025", "1_2", "1__0_2025", "1_day_0_2025", "1_2_0_2025_extra"]
        try writeRealm(plans: [99, 2], ticks: odd + ["2_7_0_2025"])
        migrate()
        XCTAssertEqual(database.getSettings().planIds, [junior])
        XCTAssertEqual(database.getCompletedReadingIds(), Set(odd + ["\(junior)_7_0_2025"]))
        XCTAssertFalse(FileManager.default.fileExists(atPath: file.path))
    }

    func testEarlierFiles() throws {
        for (index, name) in ["default.realm", "v1.realm", "v2.realm", "v3.realm"].enumerated() {
            try writeRealm(name: name, ticks: ["1_10_0_\(2020 + index)"])
            migrate()
            XCTAssertTrue(database.isReadingCompleted("\(companion)_10_0_\(2020 + index)"))
            XCTAssertFalse(FileManager.default.fileExists(atPath: folder.appendingPathComponent(name).path))
        }
    }

    func testSchemaZeroWithoutCompletedReadingsUpgradesOnlyACopy() throws {
        let url = folder.appendingPathComponent("default.realm")
        try autoreleasepool {
            let realm = try Realm(configuration: .init(
                fileURL: url, schemaVersion: 0,
                objectTypes: [
                    FirstStoreUser.self, StoreTranslation.self, StoreVerse.self, StorePlan.self,
                    StorePlanDay.self, StoreReading.self, StoreReadingRange.self
                ]
            ))
            let user = FirstStoreUser()
            let plan = StorePlan()
            plan.id = 2
            user.plans.append(plan)
            user.planWpm = 204
            let translation = StoreTranslation()
            translation.id = 7
            translation.abbreviation = "KJV"
            user.readerTranslation = translation
            try realm.write { realm.add(user) }
        }
        let original = try Data(contentsOf: url)
        let data = try XCTUnwrap(RealmMigrator.readLegacyData(at: url, schemaVersion: 1))
        XCTAssertEqual(data.planIds, junior)
        XCTAssertEqual(data.planWpm, 204)
        XCTAssertEqual(data.readerTranslationId, "KJV")
        XCTAssertTrue(data.completedReadingIds.isEmpty)
        XCTAssertEqual(try Data(contentsOf: url), original)
        migrate()
        let result = try database.syncSnapshot()
        XCTAssertEqual(result.settings.planIds, [junior])
        XCTAssertTrue(result.readings.isEmpty)
        XCTAssertFalse(FileManager.default.fileExists(atPath: url.path))
    }

    func testStoredNames() {
        XCTAssertEqual(LegacyUser._realmObjectName(), "User")
        XCTAssertEqual(LegacyTranslation._realmObjectName(), "Translation")
        XCTAssertEqual(LegacyPlan._realmObjectName(), "Plan")
        XCTAssertEqual(LegacyCompletedReading._realmObjectName(), "CompletedReading")
    }

    func testUserWithoutPlansOrTranslation() throws {
        try writeRealm(plans: [], ticks: [], translationID: nil)
        migrate()
        let result = try database.syncSnapshot()
        XCTAssertTrue(result.settings.planIds.isEmpty)
        XCTAssertTrue(result.readings.isEmpty)
        XCTAssertEqual(result.settings.readerFontSize, 22)
        XCTAssertEqual(result.settings.readerTranslationId, try RealmMigrator.resolveMigratedTranslationId("BSBs", in: .shared))
        XCTAssertFalse(FileManager.default.fileExists(atPath: file.path))
    }

    func testEmptyCatalogKeepsThePreferredTranslation() throws {
        final class EmptyCatalog: TranslationDatabase {
            var missingBundle = false
            override func getAllTranslations() throws -> [TranslationModule] { [] }
            override func resolvedID(_ id: String) throws -> String? {
                if missingBundle { throw PhoneLibrary.ReadError.unresolved }
                return nil
            }
        }
        let empty = EmptyCatalog(userDb: try UserModulesFixture.empty(in: self))
        XCTAssertEqual(try RealmMigrator.resolveMigratedTranslationId("YLT", in: empty), "YLT")
        empty.missingBundle = true
        XCTAssertEqual(try RealmMigrator.resolveMigratedTranslationId("YLT", in: empty), "YLT")
    }

    func testKnownTranslationSurvivesAnUnavailableListing() throws {
        final class FailedListing: TranslationDatabase {
            override func getAllTranslations() throws -> [TranslationModule] { throw PhoneLibrary.ReadError.unresolved }
            override func resolvedID(_ id: String) throws -> String? { id == "YLT" ? id : nil }
        }
        let catalog = FailedListing(userDb: try UserModulesFixture.empty(in: self))
        XCTAssertEqual(try RealmMigrator.resolveMigratedTranslationId("YLT", in: catalog), "YLT")
    }

    /// A 1.0.13 reader of the KJV, in a build whose bundle leaves it out.
    func testAKJVReaderKeepsTheKJVStoredAndReadsTheBSB() throws {
        let catalog = TranslationDatabase(
            userDb: try UserModulesFixture.empty(in: self), bundledDb: try UserModulesFixture.bundle(["ASV", "BSB"], in: self)
        )
        XCTAssertNil(try catalog.resolvedID("KJV"))
        try writeRealm()
        RealmMigrator.migrateIfNeeded(in: folder, database: database, translations: catalog)
        let stored = try database.syncSnapshot().settings.readerTranslationId
        XCTAssertEqual(stored, "KJV")
        XCTAssertEqual(catalog.reading(stored), "BSB")
        XCTAssertFalse(FileManager.default.fileExists(atPath: file.path))
    }

    /// The Realm goes after one import, so a choice lost to a library not
    /// yet listed would be lost for good.
    func testAReaderKeepsTheirTranslationWhenNothingCanBeLookedUp() throws {
        final class Unlisted: TranslationDatabase {
            var listing: Result<[TranslationModule], Error> = .success([])
            override func resolvedID(_ id: String) throws -> String? { throw PhoneLibrary.ReadError.unresolved }
            override func getAllTranslations() throws -> [TranslationModule] { try listing.get() }
        }
        let catalog = Unlisted(userDb: try UserModulesFixture.empty(in: self))
        let listed = TranslationModule(id: "ASV", name: "Test", abbreviation: "T", language: "en")
        for id in ["KJV", "KJVs", "YLT", "ESVs"] {
            for listing: Result<[TranslationModule], Error> in [.success([listed]), .failure(PhoneLibrary.ReadError.unresolved)] {
                catalog.listing = listing
                try database.updateSettings { $0.readerTranslationId = UserSettings().readerTranslationId }
                try writeRealm(translationID: id)
                RealmMigrator.migrateIfNeeded(in: folder, database: database, translations: catalog)
                XCTAssertEqual(try database.syncSnapshot().settings.readerTranslationId, id)
                XCTAssertFalse(FileManager.default.fileExists(atPath: file.path))
            }
        }
    }

    /// The next launch can look it up, and finds that Lamp no longer has it.
    func testATranslationTheAppNoLongerHasStaysSavedAndIsReadAsTheBSB() throws {
        final class Unread: TranslationDatabase {
            override func resolvedID(_ id: String) throws -> String? { throw PhoneLibrary.ReadError.unresolved }
        }
        let store = try UserModulesFixture.empty(in: self)
        let bundle = try UserModulesFixture.bundle(["ASV", "BSB"], in: self)
        try writeRealm(translationID: "BBE")
        RealmMigrator.migrateIfNeeded(in: folder, database: database, translations: Unread(userDb: store, bundledDb: bundle))
        let healthy = TranslationDatabase(userDb: store, bundledDb: bundle)
        RealmMigrator.migrateIfNeeded(in: folder, database: database, translations: healthy)
        let stored = try database.syncSnapshot().settings.readerTranslationId
        XCTAssertEqual(stored, "BBE", "Another device can have it")
        XCTAssertEqual(UserSettings.readerTranslation(savedAs: stored, in: healthy), "BSB")
    }

    /// What is read in its place never reaches the stored choice, nor what
    /// the reader's other devices are sent.
    @MainActor
    func testTheKJVIsSentAsStoredWhateverIsRead() async throws {
        for id in ["KJV", "KJVs"] {
            try database.updateSettings { $0.readerTranslationId = id }
            let settings = try database.syncSnapshot().settings
            let held = try TranslationDatabase.shared.resolvedID("KJV")
            XCTAssertEqual(settings.readerTranslation, held ?? TranslationDatabase.shared.held("BSB"))

            var bundle = LampSyncSettingsBundle()
            let suite = TemporaryDefaults()
            let part = PhoneSettingsPart(
                source: "kjv", defaults: suite.defaults, database: database,
                reading: BookReadingState.store(defaults: suite.defaults)
            )
            try await part.receive(.init(bundle: bundle, revision: "first"))
            try part.contribute(&bundle)
            XCTAssertEqual(bundle.preferences.fields["reader.defaultTranslationID"]?.value, .string(id))
            let sent = folder.appendingPathComponent("sent-\(id).db")
            try XCTUnwrap(bundle.userSettings).write(to: sent)
            let stored = try await DatabaseQueue(path: sent.path).read {
                try String.fetchOne($0, sql: "SELECT reader_translation_id FROM user_settings")
            }
            XCTAssertEqual(stored, id)
        }
    }

    func testADefaultOfTheKJVArrivingBySyncIsStoredAsGiven() throws {
        for id in ["KJV", "KJVs"] {
            let agreed = try database.syncSnapshot().settings
            var remote = agreed
            remote.readerTranslationId = id
            _ = try UserSettingsSyncManager.shared.mergeRemoteRows(
                remote, readings: [], lastExport: .distantPast,
                base: .init(source: "test", token: nil, readingIDs: [], settings: agreed), into: database
            )
            XCTAssertEqual(try database.syncSnapshot().settings.readerTranslationId, id)
        }
    }

    /// The import follows the move, which has taken a translation of the
    /// reader's own out of the old store. Its new spelling can only come from
    /// finding it: a lookup that fails keeps the old one.
    func testAReadersOwnTranslationIsFoundOnceItHasMoved() async throws {
        let store = try UserModulesFixture.empty(in: self)
        try await store.write { try UserModulesFixture.addTranslation("ESV", in: $0) }
        try await UserModulesFixture.move([.translation], in: store)
        let catalog = TranslationDatabase(userDb: store, bundledDb: try UserModulesFixture.bundle(["BSB"], in: self))
        try writeRealm(translationID: "ESVs")
        RealmMigrator.migrateIfNeeded(in: folder, database: database, translations: catalog)
        XCTAssertEqual(try database.syncSnapshot().settings.readerTranslationId, "ESV")
        XCTAssertFalse(FileManager.default.fileExists(atPath: file.path))
    }

    /// Coming from 1.0.13 the library is new and empty, and can still be
    /// waiting to be listed. That it has no such file is enough to know.
    func testARetiredTranslationIsReplacedBeforeTheFirstListing() async throws {
        let store = try UserModulesFixture.empty(in: self)
        try claimCollections(store)
        let catalog = TranslationDatabase(userDb: store, bundledDb: try UserModulesFixture.bundle(["ASV", "BSB"], in: self))
        try writeRealm(translationID: "BBE")
        try await store.phone.load { [self] in
            let files = try await store.phone.library.installedModuleFiles()
            RealmMigrator.migrateIfNeeded(in: folder, database: database, translations: catalog)
            XCTAssertNil(store.phone.installedModuleFiles, "The listing is still held back")
            return files
        }
        XCTAssertEqual(try database.syncSnapshot().settings.readerTranslationId, "BSB")
        XCTAssertFalse(FileManager.default.fileExists(atPath: file.path))
    }

    func testRetiredLegacyTranslationSelectionFallsBackToBSB() async throws {
        let store = try UserModulesFixture.empty(in: self)
        try await store.write { try UserModulesFixture.addTranslation("BSBs", in: $0) }
        try await UserModulesFixture.move([.translation], in: store)
        let resolved = try RealmMigrator.resolveMigratedTranslationId("BBE", in: TranslationDatabase(userDb: store))
        XCTAssertEqual(resolved, "BSBs")
    }

    func testAvailableLegacyTranslationSelectionIsPreserved() async throws {
        let store = try UserModulesFixture.empty(in: self)
        try await store.write { try UserModulesFixture.addTranslation("BSBs", in: $0) }
        try await UserModulesFixture.move([.translation], in: store)
        let resolved = try RealmMigrator.resolveMigratedTranslationId("YLT", in: TranslationDatabase(userDb: store))
        XCTAssertEqual(resolved, "YLT")
    }
}

// The full 1.0.13 schema, independent of the reader's projection.
// The installed SDK still writes its own Realm file format.
class StoreGenre: RealmSwift.Object {
    override class func _realmObjectName() -> String? { "Genre" }
    @Persisted(primaryKey: true) var id: Int
    @Persisted var name: String
}

class StoreBook: RealmSwift.Object {
    override class func _realmObjectName() -> String? { "Book" }
    @Persisted(primaryKey: true) var id: Int
    @Persisted var genre: Int
    @Persisted var name: String
    @Persisted var osisId: String
    @Persisted var osisParatextAbbreviation: String
    @Persisted var testament: String
}

class StoreTranslation: RealmSwift.Object {
    override class func _realmObjectName() -> String? { "Translation" }
    @Persisted(primaryKey: true) var id: Int
    @Persisted var abbreviation: String
    @Persisted var language: String
    @Persisted var name: String
    @Persisted var url: String
    @Persisted var license: String
    @Persisted var fullDescription: String
    @Persisted var verses: RealmSwift.List<StoreVerse>
}

class StoreCrossReference: RealmSwift.Object {
    override class func _realmObjectName() -> String? { "CrossReference" }
    @Persisted(indexed: true) var id: Int
    @Persisted var r: Int
    @Persisted var sv: Int
    @Persisted var ev: Int?
}

class StoreVerse: RealmSwift.Object {
    override class func _realmObjectName() -> String? { "Verse" }
    @Persisted(indexed: true) var id: Int
    @Persisted var b: Int
    @Persisted var c: Int
    @Persisted var v: Int
    @Persisted var t: String
    @Persisted(indexed: true) var tr: Int
}

class StorePlan: RealmSwift.Object {
    override class func _realmObjectName() -> String? { "Plan" }
    @Persisted(primaryKey: true) var id: Int
    @Persisted var author: String
    @Persisted var name: String
    @Persisted var shortDescription: String
    @Persisted var fullDescription: String
    @Persisted var plan: RealmSwift.List<StorePlanDay>
}

class StorePlanDay: RealmSwift.Object {
    override class func _realmObjectName() -> String? { "PlanDay" }
    @Persisted(indexed: true) var day: Int
    @Persisted var readings: RealmSwift.List<StoreReading>
}

class StoreReading: RealmSwift.Object {
    override class func _realmObjectName() -> String? { "Reading" }
    @Persisted var book: StoreReadingRange?
    @Persisted var chapter: StoreReadingRange?
    @Persisted var verse: StoreReadingRange?
}

class StoreReadingRange: RealmSwift.Object {
    override class func _realmObjectName() -> String? { "ReadingRange" }
    @Persisted var start: Int?
    @Persisted var end: Int?
}

class StoreCompletedReading: RealmSwift.Object {
    override class func _realmObjectName() -> String? { "CompletedReading" }
    @Persisted(primaryKey: true) var id: String
}

// The first releases had neither a completedReadings property nor its target table.
class FirstStoreUser: RealmSwift.Object {
    override class func _realmObjectName() -> String? { "User" }
    @Persisted var plans: RealmSwift.List<StorePlan>
    @Persisted var planInAppBible = true
    @Persisted var planExternalBible: String?
    @Persisted var planWpm: Double = 183
    @Persisted var planNotification = false
    @Persisted var planNotificationDate: Date = Date()
    @Persisted var readerTranslation: StoreTranslation?
    @Persisted var readerCrossReferenceSort = "r"
    @Persisted var readerFontSize: Float = 16
}

class StoreUser: RealmSwift.Object {
    override class func _realmObjectName() -> String? { "User" }
    @Persisted var plans: RealmSwift.List<StorePlan>
    @Persisted var planInAppBible = true
    @Persisted var planExternalBible: String?
    @Persisted var planWpm: Double = 183
    @Persisted var planNotification = false
    @Persisted var planNotificationDate: Date = Date()
    @Persisted var readerTranslation: StoreTranslation?
    @Persisted var readerCrossReferenceSort = "r"
    @Persisted var readerFontSize: Float = 16
    @Persisted var completedReadings: RealmSwift.List<StoreCompletedReading>
}

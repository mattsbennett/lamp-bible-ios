import Foundation
import GRDB
import LampCore
import LampModuleKit
import XCTest
import os
@testable import Lamp_Bible

/// What a person is left with when a setting both apps have is changed in two
/// places, or while a sync writes. The library holds such a setting twice: in
/// the phone's settings row, and in the preferences it shares with the Mac.
@MainActor
final class SettingsAgreementTests: XCTestCase {
    private typealias Folder = LibraryPassControllerTests.KeptCopies

    private let path = LampSyncSettingsStore.path
    private let sizeKey = "reader.fontSize"
    private let factory = UserSettings().readerFontSize

    // MARK: Devices

    @MainActor private struct Phone {
        let store: ModuleDatabase
        let user: UserDatabase
        let suite: TemporaryDefaults

        func sync(with storage: any LibraryEndpoint) async throws {
            var pass = LibrarySyncPass(storage: storage, source: UserModulesFixture.source,
                                       database: store, defaults: suite.defaults)
            pass.patience = .immediate
            let conversion = LibraryConversion(
                database: store, phone: store.phone,
                support: store.documentsURL.appendingPathComponent("Support"), kinds: ModuleType.allCases
            )
            guard case .synced = try await pass.runIfMigrated(conversion: conversion) else {
                throw LibrarySyncError.incomplete(["Expected a synced library"])
            }
        }

        /// The person's change at `minute`. The order of changes on different
        /// phones is then the test's to say, not the clock's.
        func change(at minute: Int, _ change: (inout UserSettings) -> Void) throws {
            try user.updateSettings(change)
            try Self.execute("UPDATE user_settings SET updated_at = ?",
                             [Date(timeIntervalSince1970: 4_000_000_000 + Double(minute) * 60)], in: user.databaseURL)
        }

        func settings() throws -> UserSettings { try user.syncSnapshot().settings }

        nonisolated static func execute(_ sql: String, _ arguments: StatementArguments = [], in file: URL) throws {
            let queue = try DatabaseQueue(path: file.path)
            try queue.write { try $0.execute(sql: sql, arguments: arguments) }
            try queue.close()
        }
    }

    private func phone() async throws -> Phone {
        let store = try await Task.detached { [self] in
            let database = try UserModulesFixture.empty(in: self)
            try claimCollections(database)
            return database
        }.value
        try await store.phone.load()
        let suite = TemporaryDefaults()
        try await attemptRecordsMove(store, source: UserModulesFixture.source, suite: suite)
        XCTAssertTrue(store.isSyncClaimed)
        return Phone(store: store, user: await Task.detached { store.userDatabase }.value, suite: suite)
    }

    /// An iCloud folder with no copies beside its bundle yet.
    private func folder(holding bytes: Data? = nil) throws -> Folder {
        let folder = try Folder()
        addTeardownBlock { try FileManager.default.removeItem(at: folder.root) }
        if let bytes { try Self.put(bytes, in: folder) }
        return folder
    }

    private nonisolated static func put(_ bytes: Data, in folder: Folder) throws {
        let file = folder.root.appendingPathComponent("Library").appendingPathComponent(LampSyncSettingsStore.path)
        try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
        try bytes.write(to: file, options: .atomic)
    }

    private func bundle(on server: LibraryServer) async throws -> LampSyncSettingsBundle {
        let file = await server.file(path)
        return try .decode(XCTUnwrap(file).data)
    }

    /// The reader's size changed on the Mac, which sets the shared preference
    /// and carries the phones' row as it found it.
    private nonisolated static func changeSizeOnMac(to size: Double, in bundle: inout LampSyncSettingsBundle) throws {
        let agreed = bundle.preferences
        var values = agreed.fields.compactMapValues(\.value)
        values["reader.fontSize"] = .number(size)
        bundle.preferences = try LampSharedPreferenceLedger.merge(
            local: values, base: agreed, remote: agreed, now: 0
        ).publishable
    }

    /// Another device's place in a book, for a copy to have something of its own.
    private func readElsewhere(in bundle: LampSyncSettingsBundle) throws -> LampSyncSettingsBundle {
        var reading = LampSyncBundleLedgers.bookReading(in: bundle) ?? .init()
        reading.record(.init(sectionID: "one"), for: "elsewhere")
        var copy = bundle
        copy.bookReading = try reading.encoded()
        return copy
    }

    /// The phones' row in a bundle.
    private func row(in bundle: LampSyncSettingsBundle) throws -> UserSettings {
        let file = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString + ".db")
        defer { try? FileManager.default.removeItem(at: file) }
        try XCTUnwrap(bundle.userSettings).write(to: file)
        let queue = try DatabaseQueue(path: file.path)
        defer { try? queue.close() }
        return try queue.read { try XCTUnwrap(UserSettings.fetchOne($0, key: 1)) }
    }

    /// `bundle` with the phones' row changed, and dated as given.
    private func bundle(
        _ bundle: LampSyncSettingsBundle, dated date: Date, finishing readings: [String] = [],
        _ change: (inout UserSettings) -> Void
    ) throws -> LampSyncSettingsBundle {
        let file = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString + ".db")
        defer { try? FileManager.default.removeItem(at: file) }
        try XCTUnwrap(bundle.userSettings).write(to: file)
        let queue = try DatabaseQueue(path: file.path)
        try queue.write { db in
            var row = try XCTUnwrap(UserSettings.fetchOne(db, key: 1))
            change(&row)
            row.updatedAt = date
            try row.update(db)
            for id in readings { try CompletedReading(id: id, completedAt: date).insert(db) }
        }
        try queue.close()
        var copy = bundle
        copy.userSettings = try Data(contentsOf: file)
        return copy
    }

    private func assertPublishes(
        _ size: Float, as field: LampSharedPreferenceLedger.Field?, _ bundle: LampSyncSettingsBundle,
        _ when: String, line: UInt = #line
    ) throws {
        let published = bundle.preferences.fields[sizeKey]
        XCTAssertEqual(published?.value, .number(Double(size)), "preferences, \(when)", line: line)
        XCTAssertEqual(try row(in: bundle).readerFontSize, size, "userSettings, \(when)", line: line)
        if let field { XCTAssertEqual(published?.revision, field.revision, "set again, \(when)", line: line) }
    }

    // MARK: A setting changed on two devices

    /// Both phones and the library say `size`, and go on saying it.
    private func assertSettled(
        on size: Float, _ phones: [Phone], through storage: any LibraryEndpoint,
        line: UInt = #line, bundle: () async throws -> LampSyncSettingsBundle
    ) async throws {
        var published: LampSharedPreferenceLedger.Field?
        for round in 0..<3 {
            for (number, phone) in phones.enumerated() {
                try await phone.sync(with: storage)
                let when = "phone \(number), round \(round)"
                XCTAssertEqual(try phone.settings().readerFontSize, size, when, line: line)
                try await assertPublishes(size, as: published, bundle(), when, line: line)
                published = try await bundle().preferences.fields[sizeKey]
            }
        }
    }

    /// The Mac sets 30, and each phone takes it in one pass. The person then
    /// goes back to 24 on this one, and the phones sync in turn, neither twice
    /// running. Nobody has chosen 30 since.
    func testTwoPhonesSettleOnASizePutBackAfterTheMacChangedIt() async throws {
        let server = LibraryServer(), storage = LibraryServerStorage(server: server)
        let here = try await phone(), there = try await phone()
        try here.change(at: 0) { $0.readerFontSize = 24 }
        for phone in [here, there, here] { try await phone.sync(with: storage) }
        _ = try await LampSyncSettingsStore.update(in: storage) { try Self.changeSizeOnMac(to: 30, in: &$0) }
        for phone in [here, there] {
            try await phone.sync(with: storage)
            XCTAssertEqual(try phone.settings().readerFontSize, 30)
        }
        try here.change(at: 1) { $0.readerFontSize = 24 }
        var sizes: [Float] = []
        for _ in 0..<4 {
            for phone in [here, there] {
                try await phone.sync(with: storage)
                sizes.append(try phone.settings().readerFontSize)
            }
        }
        XCTAssertEqual(sizes, Array(repeating: 24, count: 8))
        try await assertPublishes(24, as: nil, bundle(on: server), "settled")
    }

    /// The row a phone writes has what it is about to take from the Mac, so
    /// that no other phone reads the old value there as a choice. Where the
    /// two are in dispute it has the phone's own, which is how the other
    /// phones hear of it.
    func testAPublishedRowHasWhatItsPhoneIsAboutToTakeAndNothingDisputed() async throws {
        for disputed in [false, true] {
            let (phone, agreed) = try await agreedPhone()
            var bundle = agreed
            try Self.changeSizeOnMac(to: 30, in: &bundle)
            let set = bundle.preferences.fields[sizeKey]
            if disputed { try phone.user.updateSettings { $0.readerFontSize = 27 } }
            let size: Float = disputed ? 27 : 30
            let part = part(on: phone)
            try await write(part, into: &bundle)
            XCTAssertEqual(try row(in: bundle).readerFontSize, size, "disputed: \(disputed)")
            try await part.finish()
            for _ in 0..<2 {
                XCTAssertEqual(try phone.settings().readerFontSize, size, "disputed: \(disputed)")
                XCTAssertEqual(bundle.preferences.fields[sizeKey], set, "disputed: \(disputed)")
                let settled = bundle
                try await pass(on: phone, with: &bundle)
                XCTAssertEqual(bundle, settled, "disputed: \(disputed)")
            }
        }
    }

    /// Two phones agree on 24. The person sets 25 on one, which syncs, and
    /// then 30 on this one before it has heard. The later choice reaches both
    /// phones and the library: this phone's row takes it to the other, which
    /// publishes it as the shared preference. No copies, in any kind of sync.
    func testTwoPhonesThatSetASettingEndAtTheLaterChoice() async throws {
        let server = LibraryServer(), storage = LibraryServerStorage(server: server)
        let here = try await phone(), there = try await phone()
        try here.change(at: 0) { $0.readerFontSize = 24 }
        for phone in [here, there, here] { try await phone.sync(with: storage) }
        XCTAssertEqual(try there.settings().readerFontSize, 24)
        try there.change(at: 1) { $0.readerFontSize = 25 }
        try await there.sync(with: storage)
        try await assertPublishes(25, as: nil, bundle(on: server), "before the dispute")

        try here.change(at: 2) { $0.readerFontSize = 30 }
        try await here.sync(with: storage)
        XCTAssertEqual(try here.settings().readerFontSize, 30)
        try await assertSettled(on: 30, [there, here], through: storage) { try await bundle(on: server) }
    }

    /// The same, met in a copy iCloud kept: the other phone wrote 25 while
    /// this one wrote something else, and the person then set 30 here. The
    /// write that combines the copies says 25 in both places.
    func testASettingDisputedByACopyIsCombinedAsOneValueAndEndsAtTheLaterChoice() async throws {
        let shared = try folder()
        let here = try await phone(), there = try await phone()
        try here.change(at: 0) { $0.readerFontSize = 24 }
        for phone in [here, there, here] { try await phone.sync(with: shared.storage) }

        let apart = try folder(holding: shared.bytes())
        try there.change(at: 1) { $0.readerFontSize = 25 }
        try await there.sync(with: apart.storage)
        try here.change(at: 2) { $0.planWpm = 300 }
        try await here.sync(with: shared.storage)
        let copy = try apart.bundle(), set = copy.preferences.fields[sizeKey]
        try assertPublishes(25, as: nil, copy, "the copy")
        try shared.keep(copy)

        try here.change(at: 3) { $0.readerFontSize = 30 }
        let combined = OSAllocatedUnfairLock<Data?>(initialState: nil)
        shared.whenCombined {
            let bytes = try shared.bytes()
            combined.withLock { $0 = bytes }
        }
        try await here.sync(with: shared.storage)
        XCTAssertEqual([shared.count, shared.timesCombined], [0, 1])
        let first = try LampSyncSettingsBundle.decode(XCTUnwrap(combined.withLock { $0 }))
        try assertPublishes(25, as: set, first, "the write that combines them")
        XCTAssertEqual(try row(in: first).planWpm, 300)
        XCTAssertEqual(try here.settings().readerFontSize, 30)
        try await assertSettled(on: 30, [there, here], through: shared.storage) { try shared.bundle() }
    }

    // MARK: A setting changed while a sync writes

    private enum Moment: String, CaseIterable { case duringTheWrite, afterTheFailure }

    /// The person had 21, sets 25, and goes back to 21 as it syncs or just
    /// after, when the phone has no room to save plan progress. They have a
    /// reading plan, so there is some to save.
    private func goBack(
        _ moment: Moment, on phone: Phone, through storage: any LibraryEndpoint,
        afterWriting: (@escaping @Sendable () throws -> Void) async throws -> Void
    ) async throws {
        let user = phone.user
        try user.updateSettings { $0.readerFontSize = 25 }
        try await afterWriting {
            if moment == .duringTheWrite { try user.updateSettings { $0.readerFontSize = 21 } }
            try Phone.execute("""
                CREATE TRIGGER no_room BEFORE INSERT ON plan_progress BEGIN SELECT RAISE(ABORT, 'no room'); END
                """, in: user.databaseURL)
        }
        do {
            try await phone.sync(with: storage)
            XCTFail("Expected plan progress not to be saved, \(moment)")
        } catch let error as GRDB.DatabaseError {
            XCTAssertEqual(error.message, "no room")
        }
        try Phone.execute("DROP TRIGGER no_room", in: user.databaseURL)
        if moment == .afterTheFailure { try user.updateSettings { $0.readerFontSize = 21 } }
        XCTAssertEqual(try phone.settings().readerFontSize, 21, "before the next pass, \(moment)")
        try await phone.sync(with: storage)
    }

    private func settled(through storage: any LibraryEndpoint) async throws -> Phone {
        let phone = try await phone()
        try phone.user.updateSettings {
            $0.readerFontSize = 21
            $0.addPlan("chosen")
        }
        try await phone.sync(with: storage)
        try await phone.sync(with: storage)
        return phone
    }

    func testASettingPutBackOutlivesAFailureToSavePlanProgress() async throws {
        for moment in Moment.allCases {
            let server = LibraryServer(), storage = LibraryServerStorage(server: server), path = path
            let phone = try await settled(through: storage)
            try await goBack(moment, on: phone, through: storage) { act in
                await server.whileWriting(path) { do { try act() } catch { XCTFail("\(error)") } }
            }
            XCTAssertEqual(try phone.settings().readerFontSize, 21, "on the phone, \(moment)")
            try await assertPublishes(21, as: nil, bundle(on: server), "\(moment)")
        }
    }

    func testASettingPutBackOutlivesAFailureToSavePlanProgressOnceCopiesAreCombined() async throws {
        for moment in Moment.allCases {
            let shared = try folder()
            let phone = try await settled(through: shared.storage)
            try shared.keep(readElsewhere(in: shared.bundle()))
            try await goBack(moment, on: phone, through: shared.storage) { shared.whenCombined($0) }
            XCTAssertEqual([shared.count, shared.timesCombined], [0, 1])
            XCTAssertEqual(try phone.settings().readerFontSize, 21, "on the phone, \(moment)")
            try assertPublishes(21, as: nil, shared.bundle(), "\(moment)")
        }
    }

    /// The Mac sets 30 after this phone's 25 reached the library, and the
    /// person has since chosen another size here. Whatever that size, and
    /// whether chosen between passes or during the write, both devices changed
    /// the setting since they agreed: the phone keeps its own and the library
    /// keeps the Mac's.
    func testASettingPutBackToTheFactoryValueDuringTheWriteIsStillAnEdit() async throws {
        for (during, size) in [(false, Float(27)), (false, factory), (true, 27), (true, factory)] {
            let when = "\(size) chosen \(during ? "during the write" : "between passes")"
            let server = LibraryServer(), storage = LibraryServerStorage(server: server)
            let phone = try await phone(), user = phone.user
            try user.updateSettings { $0.readerFontSize = 24 }
            try await phone.sync(with: storage)
            try await phone.sync(with: storage)
            try user.updateSettings { $0.readerFontSize = 25 }
            if during {
                await server.whileWriting(path) {
                    do { try user.updateSettings { $0.readerFontSize = size } } catch { XCTFail("\(error)") }
                }
            }
            try await phone.sync(with: storage)
            try await assertPublishes(25, as: nil, bundle(on: server), when)
            if !during { try user.updateSettings { $0.readerFontSize = size } }

            _ = try await LampSyncSettingsStore.update(in: storage) { try Self.changeSizeOnMac(to: 30, in: &$0) }
            let set = try await bundle(on: server).preferences.fields[sizeKey]
            for pass in ["the next pass", "the one after"] {
                try await phone.sync(with: storage)
                XCTAssertEqual(try phone.settings().readerFontSize, size, "\(when), \(pass)")
                let published = try await bundle(on: server).preferences.fields[sizeKey]
                XCTAssertEqual(published, set, "\(when), \(pass)")
            }
        }
    }

    /// The same where the phone's write combined two copies: the Mac's change
    /// arrives between that write and the pass that follows it in the same run.
    func testASettingPutBackToTheFactoryValueWhileCopiesAreCombinedIsStillAnEdit() async throws {
        for size in [Float(27), factory] {
            let shared = try folder()
            let phone = try await phone(), user = phone.user
            try user.updateSettings { $0.readerFontSize = 24 }
            try await phone.sync(with: shared.storage)
            try await phone.sync(with: shared.storage)
            try shared.keep(readElsewhere(in: shared.bundle()))
            try user.updateSettings { $0.readerFontSize = 25 }
            shared.whenCombined {
                try user.updateSettings { $0.readerFontSize = size }
                var bundle = try shared.bundle()
                // The phone's 25 hasn't left it yet.
                XCTAssertEqual(bundle.preferences.fields["reader.fontSize"]?.value, .number(24))
                try Self.changeSizeOnMac(to: 30, in: &bundle)
                try Self.put(bundle.encoded(), in: shared)
            }
            try await phone.sync(with: shared.storage)
            XCTAssertEqual([shared.count, shared.timesCombined], [0, 1])
            XCTAssertEqual(try phone.settings().readerFontSize, size, "\(size) chosen during the write")
            XCTAssertEqual(try shared.bundle().preferences.fields[sizeKey]?.value, .number(30), "\(size)")
        }
    }

    // MARK: A pass that stops partway

    /// A phone's own part of a pass, for one that stops before its end.
    private func part(on phone: Phone) -> PhoneSettingsPart {
        PhoneSettingsPart(source: "bundle:" + UserModulesFixture.source, defaults: phone.suite.defaults,
                          database: phone.user, reading: BookReadingState.store(defaults: phone.suite.defaults))
    }

    private func write(_ part: PhoneSettingsPart, into bundle: inout LampSyncSettingsBundle) async throws {
        try await part.receive(.init(bundle: bundle, revision: "read"))
        try part.contribute(&bundle)
        try part.committed(.init(bundle: bundle, revision: "written"))
    }

    private func pass(on phone: Phone, with bundle: inout LampSyncSettingsBundle) async throws {
        let part = part(on: phone)
        try await write(part, into: &bundle)
        try await part.finish()
    }

    /// The app is stopped straight after the write. The person then goes back
    /// to the size agreed before it, which is a change all the same.
    func testASettingPutBackAfterAPassThatNeverFinishedIsAnEdit() async throws {
        let phone = try await phone()
        var bundle = LampSyncSettingsBundle()
        try phone.user.updateSettings { $0.readerFontSize = 21 }
        for _ in 0..<2 { try await pass(on: phone, with: &bundle) }
        try phone.user.updateSettings { $0.readerFontSize = 25 }
        let stopped = part(on: phone)
        try await write(stopped, into: &bundle)
        try assertPublishes(25, as: nil, bundle, "the write")
        try phone.user.updateSettings { $0.readerFontSize = 21 }

        try await pass(on: phone, with: &bundle)
        XCTAssertEqual(try phone.settings().readerFontSize, 21)
        try assertPublishes(21, as: nil, bundle, "the next pass")
        let settled = bundle
        try await pass(on: phone, with: &bundle)
        XCTAssertEqual(bundle, settled)
        // Joined only so that nothing outlives the test.
        try await stopped.finish()
    }

    private enum Stop: String, CaseIterable { case beforeItIsSaved, beforeItIsAgreed }

    /// The Mac's 30 has reached the phone, and the app stops before it is
    /// saved here or before it is agreed. It is still the Mac's: it is taken
    /// by the next pass, or stands against what the person has chosen since.
    /// On a phone that has never finished a sync it is taken whatever was
    /// chosen: the two have yet to agree anything that could have changed.
    func testASettingTakenByAPassThatStoppedIsTakenByTheNext() async throws {
        for stop in Stop.allCases {
            for joins in [false, true] {
                for chosen in [nil, Float(22), factory] {
                    let when = "\(stop), \(joins ? "first sync" : "synced before"), chosen \(chosen.map { "\($0)" } ?? "nothing")"
                    let phone = try await phone(), defaults = phone.suite.defaults
                    var bundle = LampSyncSettingsBundle()
                    try phone.user.updateSettings {
                        $0.readerFontSize = joins ? 27 : 24
                        $0.addPlan("chosen")
                    }
                    if !joins { for _ in 0..<2 { try await pass(on: phone, with: &bundle) } }
                    try Self.changeSizeOnMac(to: 30, in: &bundle)
                    let set = bundle.preferences.fields[sizeKey]

                    let stopped = part(on: phone)
                    try await stopped.receive(.init(bundle: bundle, revision: "read"))
                    try stopped.contribute(&bundle)
                    if stop == .beforeItIsSaved {
                        try Phone.execute("""
                            CREATE TRIGGER no_room BEFORE INSERT ON plan_progress BEGIN SELECT RAISE(ABORT, 'no room'); END
                            """, in: phone.user.databaseURL)
                    }
                    try stopped.committed(.init(bundle: bundle, revision: "written"))
                    let key = "SharedPreferenceArchiveSync.bases.v1", agreed = defaults.dictionary(forKey: key)
                    if stop == .beforeItIsSaved {
                        do {
                            try await stopped.finish()
                            XCTFail("Expected nothing to be saved, \(when)")
                        } catch let error as GRDB.DatabaseError { XCTAssertEqual(error.message, "no room") }
                        try Phone.execute("DROP TRIGGER no_room", in: phone.user.databaseURL)
                        // Neither half of what it took is kept alone.
                        XCTAssertEqual(try phone.settings().readerFontSize, joins ? 27 : 24, when)
                    } else {
                        try await stopped.finish()
                        defaults.set(agreed, forKey: key)
                        XCTAssertEqual(try phone.settings().readerFontSize, 30, when)
                    }

                    if let chosen { try phone.user.updateSettings { $0.readerFontSize = chosen } }
                    for _ in 0..<2 {
                        try await pass(on: phone, with: &bundle)
                        XCTAssertEqual(try phone.settings().readerFontSize, joins ? 30 : chosen ?? 30, when)
                        XCTAssertEqual(bundle.preferences.fields[sizeKey], set, when)
                    }
                }
            }
        }
    }

    /// iPhone 2.0.0 agreed no field for a size changed during the write, and
    /// kept the revision it had written. The updated phone sends the change,
    /// whatever its value, and has no more use for the revision.
    func testASizeIPhone2LeftPendingIsSentOnce() async throws {
        for size in [Float(27), factory] {
            let phone = try await phone(), defaults = phone.suite.defaults
            var bundle = LampSyncSettingsBundle()
            try phone.user.updateSettings { $0.readerFontSize = 25 }
            for _ in 0..<2 { try await pass(on: phone, with: &bundle) }
            let source = "bundle:" + UserModulesFixture.source, key = "SharedPreferenceArchiveSync.bases.v1"
            let pendingKey = "PhoneSettingsPart.pendingRevisions.v1." + source
            let agreed = try XCTUnwrap(LampSyncPreferenceState.cached(for: source, in: defaults, key: key))
            let written = try XCTUnwrap(agreed.fields[sizeKey])
            try LampSyncPreferenceState.remember(
                .init(fields: agreed.fields.filter { $0.key != sizeKey }), for: source, in: defaults, key: key
            )
            defaults.set([sizeKey: written.revision], forKey: pendingKey)
            try phone.user.updateSettings { $0.readerFontSize = size }

            try await pass(on: phone, with: &bundle)
            try assertPublishes(size, as: nil, bundle, "\(size)")
            XCTAssertNil(defaults.object(forKey: pendingKey))
            XCTAssertEqual(LampSyncPreferenceState.cached(for: source, in: defaults, key: key)?.fields[sizeKey],
                           bundle.preferences.fields[sizeKey])
            // Agreed, it goes on as any setting does.
            try phone.user.updateSettings { $0.readerFontSize = 22 }
            try await pass(on: phone, with: &bundle)
            try assertPublishes(22, as: nil, bundle, "after \(size)")
        }
    }

    // MARK: A pass whose bundle moved before it could write

    /// Prepares from a bundle and goes no further: another device has written
    /// since, or the pass failed.
    private func prepare(on phone: Phone, from bundle: LampSyncSettingsBundle) async throws {
        try await part(on: phone).receive(.init(bundle: bundle, revision: "read"))
    }

    private let day = Date(timeIntervalSince1970: 1_700_000_000)

    /// A phone that has synced 24 and 250 words a minute, and its bundle.
    private func agreedPhone() async throws -> (Phone, LampSyncSettingsBundle) {
        let phone = try await phone()
        var bundle = LampSyncSettingsBundle()
        try phone.user.updateSettings {
            $0.readerFontSize = 24
            $0.planWpm = 250
        }
        for _ in 0..<2 { try await pass(on: phone, with: &bundle) }
        return (phone, bundle)
    }

    /// Another phone's change, in its row and in the shared preferences.
    private func changedOnAPhone(
        _ bundle: LampSyncSettingsBundle, size: Double, wordsPerMinute: Double, dated: Date
    ) throws -> LampSyncSettingsBundle {
        var changed = try self.bundle(bundle, dated: dated) {
            $0.readerFontSize = Float(size)
            $0.planWpm = wordsPerMinute
        }
        try Self.changeSizeOnMac(to: size, in: &changed)
        return changed
    }

    /// Another phone sets 30, and the Mac then puts it back to 18 in the
    /// preferences alone. This phone has had no say in it.
    func testAPreferenceTheMacSetsWhileAPassPreparesIsTaken() async throws {
        for putBack in [Double(factory), 21] {
            let (phone, agreed) = try await agreedPhone()
            let first = try changedOnAPhone(agreed, size: 30, wordsPerMinute: 250, dated: day)
            var second = first
            try Self.changeSizeOnMac(to: putBack, in: &second)
            let set = second.preferences.fields[sizeKey]

            let part = part(on: phone)
            try await part.receive(.init(bundle: first, revision: "first"))
            try await write(part, into: &second)
            try await part.finish()
            for _ in 0..<2 {
                XCTAssertEqual(try phone.settings().readerFontSize, Float(putBack))
                XCTAssertEqual(second.preferences.fields[sizeKey], set)
                try await pass(on: phone, with: &second)
            }
            try assertPublishes(Float(putBack), as: set, second, "settled")
        }
    }

    /// The pass fails once it has prepared, the app is opened again, and the
    /// other phone has changed its mind meanwhile.
    func testWhatAFailedPassTookIsNotAnEditInTheNext() async throws {
        for (size, words) in [(Double(21), 275.0), (24, 250)] {
            let (phone, agreed) = try await agreedPhone()
            let first = try changedOnAPhone(agreed, size: 30, wordsPerMinute: 300, dated: day)
            var second = try changedOnAPhone(first, size: size, wordsPerMinute: words, dated: day + 60)
            let set = second.preferences.fields[sizeKey]
            try await prepare(on: phone, from: first)
            try await pass(on: phone, with: &second)
            XCTAssertEqual(try phone.settings().planWpm, words)
            XCTAssertEqual(try phone.settings().readerFontSize, Float(size))
            XCTAssertEqual(try row(in: second).planWpm, words)
            try assertPublishes(Float(size), as: set, second, "the next pass")
        }
    }

    /// The Mac's 30 is in the preferences alone, so a pass that fails has not
    /// taken it. This phone's 24 is no answer to it.
    func testWhatAFailedPassHadYetToTakeIsTakenByTheNext() async throws {
        let (phone, agreed) = try await agreedPhone()
        var bundle = agreed
        try Self.changeSizeOnMac(to: 30, in: &bundle)
        let set = bundle.preferences.fields[sizeKey]
        try await prepare(on: phone, from: bundle)
        XCTAssertEqual(try phone.settings().readerFontSize, 24)
        try await pass(on: phone, with: &bundle)
        XCTAssertEqual(try phone.settings().readerFontSize, 30)
        XCTAssertEqual(bundle.preferences.fields[sizeKey], set)
    }

    /// Another phone ticks a reading, chooses its plan and sets 300 words a
    /// minute. This phone reads that, its pass fails, and the server then
    /// answers with the bundle from before, as one behind a cache can straight
    /// after a write. Nobody unticked anything.
    func testAnOlderBundleReadAfterAFailedPassClearsNothing() async throws {
        let reading = "chosen_1_0_2027"
        for hasSynced in [true, false] {
            for hasLedger in [true, false] {
                let when = "\(hasSynced ? "synced before" : "first sync"), ledger: \(hasLedger)"
                let (synced, agreed) = try await agreedPhone()
                let there = try await phone()
                var older = agreed, newer = agreed
                try await pass(on: there, with: &newer)
                try there.user.updateSettings {
                    $0.planWpm = 300
                    $0.addPlan("chosen")
                }
                try there.user.addCompletedReading(reading)
                try await pass(on: there, with: &newer)
                XCTAssertEqual(try readingIDs(in: newer), [reading])
                if !hasLedger {
                    older.planProgress = nil
                    newer.planProgress = nil
                }

                let here = hasSynced ? synced : try await phone()
                func assertKept(_ step: String, line: UInt = #line) throws {
                    let (settings, readings) = try here.user.syncSnapshot()
                    XCTAssertEqual(settings.planIds, ["chosen"], "\(step), \(when)", line: line)
                    XCTAssertEqual(readings.map(\.id), [reading], "\(step), \(when)", line: line)
                    let progress = try XCTUnwrap(here.user.planProgress())
                    XCTAssertNil(progress.selections["chosen"]?.deletedAt, "\(step), \(when)", line: line)
                    XCTAssertNil(progress.readings[reading]?.deletedAt, "\(step), \(when)", line: line)
                }
                try await prepare(on: here, from: newer)
                try assertKept("the failed pass")
                try await prepare(on: here, from: older)
                try assertKept("the older bundle")
                // The server has caught up by now, or it refuses the write.
                try await pass(on: here, with: &newer)
                try assertKept("the next pass")
                XCTAssertEqual(try here.settings().planWpm, 300, when)
                XCTAssertEqual(try row(in: newer).planWpm, 300, when)
                XCTAssertEqual(try row(in: newer).planIds, ["chosen"], when)
                XCTAssertEqual(try readingIDs(in: newer), [reading], when)
                XCTAssertNil(LampSyncBundleLedgers.planProgress(in: newer)?.readings[reading]?.deletedAt, when)
            }
        }
    }

    /// A reading the failed pass took can be unticked here, and its plan
    /// dropped, before the next. The library still has both, and neither was
    /// ever agreed, so only the date of each says what was done last.
    func testWhatAFailedPassTookCanBeClearedHere() async throws {
        let reading = "chosen_1_0_2027"
        for hasSynced in [true, false] {
            let (synced, agreed) = try await agreedPhone()
            let there = try await phone(), here = hasSynced ? synced : try await phone()
            var bundle = agreed
            try await pass(on: there, with: &bundle)
            try there.user.updateSettings { $0.addPlan("chosen") }
            try there.user.addCompletedReading(reading)
            try await pass(on: there, with: &bundle)
            try await prepare(on: here, from: bundle)
            try here.user.removeCompletedReading(reading)
            try here.user.updateSettings { $0.removePlan("chosen") }
            for _ in 0..<2 {
                try await pass(on: here, with: &bundle)
                let (settings, readings) = try here.user.syncSnapshot()
                XCTAssertEqual(settings.planIds, [], "synced before: \(hasSynced)")
                XCTAssertEqual(readings.map(\.id), [], "synced before: \(hasSynced)")
                XCTAssertEqual(try row(in: bundle).planIds, [], "synced before: \(hasSynced)")
                XCTAssertEqual(try readingIDs(in: bundle), [], "synced before: \(hasSynced)")
            }
        }
    }

    private enum Failure: String, CaseIterable { case planProgress, copyingToPublish }

    /// Another phone's 26 is merged here and shown, and the pass fails at once
    /// after, as with no room left. The person goes back to 24.
    func testASizePutBackAfterAPassThatFailedOnceItWasMergedIsAnEdit() async throws {
        for failure in Failure.allCases {
            let (phone, agreed) = try await agreedPhone()
            var bundle = agreed
            try phone.user.updateSettings { $0.addPlan("chosen") }
            try await pass(on: phone, with: &bundle)
            bundle = try changedOnAPhone(bundle, size: 26, wordsPerMinute: 250, dated: day)
            try Phone.execute("CREATE TRIGGER no_room \(failure == .planProgress ? "BEFORE INSERT ON plan_progress" : "BEFORE UPDATE OF sync_settings_json ON user_settings") BEGIN SELECT RAISE(ABORT, 'no room'); END",
                              in: phone.user.databaseURL)
            do {
                try await prepare(on: phone, from: bundle)
                XCTFail("Expected a failure: \(failure)")
            } catch let error as GRDB.DatabaseError { XCTAssertEqual(error.message, "no room", "\(failure)") }
            try Phone.execute("DROP TRIGGER no_room", in: phone.user.databaseURL)
            XCTAssertEqual(try phone.settings().readerFontSize, 26, "\(failure)")
            try phone.user.updateSettings { $0.readerFontSize = 24 }
            for _ in 0..<2 {
                try await pass(on: phone, with: &bundle)
                XCTAssertEqual(try phone.settings().readerFontSize, 24, "\(failure)")
                try assertPublishes(24, as: nil, bundle, "\(failure)")
            }
        }
    }

    /// The person can change it the moment it's merged, before the pass has
    /// copied the settings. A trigger does it here, as the plan progress that
    /// comes between the two is saved.
    func testASizeChangedAsSoonAsItWasMergedIsAnEdit() async throws {
        let (phone, agreed) = try await agreedPhone()
        var bundle = agreed
        try phone.user.updateSettings { $0.addPlan("chosen") }
        try await pass(on: phone, with: &bundle)
        bundle = try changedOnAPhone(bundle, size: 26, wordsPerMinute: 250, dated: day)
        try Phone.execute("""
            CREATE TRIGGER person AFTER INSERT ON plan_progress
            BEGIN UPDATE user_settings SET reader_font_size = 22 WHERE reader_font_size = 26; END
            """, in: phone.user.databaseURL)
        for _ in 0..<2 {
            try await pass(on: phone, with: &bundle)
            XCTAssertEqual(try phone.settings().readerFontSize, 22)
            try assertPublishes(22, as: nil, bundle, "the change")
        }
    }

    /// A phone with a size of its own meets a library where the Mac set 30,
    /// and the app stops before taking it. Nothing the library never held may
    /// be recorded as agreed.
    func testAFirstPassAgreesNothingTheLibraryNeverHeld() async throws {
        let (_, agreed) = try await agreedPhone()
        var bundle = agreed
        try Self.changeSizeOnMac(to: 30, in: &bundle)
        let phone = try await phone()
        try phone.user.updateSettings {
            $0.readerFontSize = 27
            $0.addPlan("chosen")
        }
        let stopped = part(on: phone)
        try await stopped.receive(.init(bundle: bundle, revision: "read"))
        try stopped.contribute(&bundle)
        try Phone.execute("""
            CREATE TRIGGER no_room BEFORE INSERT ON plan_progress BEGIN SELECT RAISE(ABORT, 'no room'); END
            """, in: phone.user.databaseURL)
        try stopped.committed(.init(bundle: bundle, revision: "written"))
        do {
            try await stopped.finish()
            XCTFail("Expected a failure")
        } catch let error as GRDB.DatabaseError { XCTAssertEqual(error.message, "no room") }
        try Phone.execute("DROP TRIGGER no_room", in: phone.user.databaseURL)
        let kept = LampSyncPreferenceState.cached(for: "bundle:" + UserModulesFixture.source, in: phone.suite.defaults,
                                                  key: "SharedPreferenceArchiveSync.bases.v1")
        for (key, field) in kept?.fields ?? [:] {
            XCTAssertEqual(field.revision, bundle.preferences.fields[key]?.revision, key)
        }
        try await pass(on: phone, with: &bundle)
        XCTAssertEqual(try phone.settings().readerFontSize, 30)
    }

    /// A library moved from the app's earlier store could hold a size of 0,
    /// which no shared preference can.
    func testASizeNoPreferenceCanHaveGivesWayToTheLibrarys() async throws {
        let (_, agreed) = try await agreedPhone()
        var bundle = agreed
        try Self.changeSizeOnMac(to: 30, in: &bundle)
        let phone = try await phone()
        try phone.change(at: 0) { $0.readerFontSize = 0 }
        for _ in 0..<2 {
            try await pass(on: phone, with: &bundle)
            XCTAssertEqual(try phone.settings().readerFontSize, 30)
        }
    }

    /// What the person did here and hasn't sent is still theirs when the pass
    /// prepares twice, whatever the library holds each time: a setting, a
    /// preference, a reading ticked and one unticked. The rows come without a
    /// plan ledger too, as from a migrated archive, where nothing else says
    /// who ticked what.
    func testWhatIsUnsentSurvivesPreparingAgain() async throws {
        let ticked = "chosen_1_0_2027", unticked = "chosen_2_0_2027"
        for hasLedger in [true, false] {
            let phone = try await phone()
            var agreed = LampSyncSettingsBundle()
            try phone.user.updateSettings { $0.readerFontSize = 24 }
            try phone.user.addCompletedReading(unticked)
            for _ in 0..<2 { try await pass(on: phone, with: &agreed) }
            if !hasLedger { agreed.planProgress = nil }
            try phone.user.updateSettings {
                $0.planWpm = 300
                $0.readerFontSize = 22
            }
            try phone.user.addCompletedReading(ticked)
            try phone.user.removeCompletedReading(unticked)
            let first = try bundle(agreed, dated: day) { $0.defaultQuizAgeGroup = "child" }
            var second = try bundle(agreed, dated: day + 60) { $0.defaultQuizAgeGroup = "teen" }

            try await prepare(on: phone, from: first)
            try await pass(on: phone, with: &second)
            let (settings, readings) = try phone.user.syncSnapshot()
            XCTAssertEqual(settings.planWpm, 300)
            XCTAssertEqual(settings.readerFontSize, 22)
            XCTAssertEqual(settings.defaultQuizAgeGroup, "teen")
            XCTAssertEqual(readings.map(\.id), [ticked], "ledger: \(hasLedger)")
            let published = try row(in: second)
            XCTAssertEqual(published.planWpm, 300)
            XCTAssertEqual(published.defaultQuizAgeGroup, "teen")
            try assertPublishes(22, as: nil, second, "ledger: \(hasLedger)")
            XCTAssertEqual(try readingIDs(in: second), [ticked], "ledger: \(hasLedger)")
        }
    }

    private func readingIDs(in bundle: LampSyncSettingsBundle) throws -> [String] {
        let file = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString + ".db")
        defer { try? FileManager.default.removeItem(at: file) }
        try XCTUnwrap(bundle.userSettings).write(to: file)
        let queue = try DatabaseQueue(path: file.path)
        defer { try? queue.close() }
        return try queue.read { try CompletedReading.fetchAll($0).map(\.id) }
    }

    /// The first pass at a server prepares twice. Nothing counts as synced
    /// there until one finishes, which the move of the library goes by.
    func testAFirstPassThatPreparesTwiceTakesTheLastAndIsNotYetASync() async throws {
        let (donor, agreed) = try await agreedPhone()
        XCTAssertEqual(try donor.settings().planWpm, 250)
        let factoryWords = UserSettings().planWpm
        let first = try changedOnAPhone(agreed, size: 30, wordsPerMinute: 233, dated: day)
        var second = try changedOnAPhone(first, size: Double(factory), wordsPerMinute: factoryWords, dated: day + 60)
        let phone = try await phone(), defaults = phone.suite.defaults
        try await prepare(on: phone, from: first)
        XCTAssertEqual(try phone.settings().planWpm, 233)
        XCTAssertNil(UserSettingsSyncManager.lastSyncedSource(in: defaults))
        let part = part(on: phone)
        try await part.receive(.init(bundle: second, revision: "second"))
        XCTAssertNil(UserSettingsSyncManager.lastSyncedSource(in: defaults))
        try part.contribute(&second)
        try part.committed(.init(bundle: second, revision: "written"))
        try await part.finish()
        XCTAssertEqual(UserSettingsSyncManager.lastSyncedSource(in: defaults), UserModulesFixture.source)
        XCTAssertEqual(try phone.settings().planWpm, factoryWords)
        XCTAssertEqual(try row(in: second).planWpm, factoryWords)
        XCTAssertEqual(try phone.settings().readerFontSize, factory)
        XCTAssertNil(defaults.object(forKey: mergedBaseKey))
    }

    /// A phone with a size of its own, in its first pass at a library that has
    /// none. The Mac sets one before the pass can write, and the library's
    /// stands, as it would have if the phone had come a moment later.
    func testASizeSetDuringAFirstPassIsTakenNotDisputed() async throws {
        let (_, agreed) = try await agreedPhone()
        var bundle = agreed
        bundle.preferences = .init(fields: [:])
        let phone = try await phone()
        try phone.user.updateSettings { $0.readerFontSize = 27 }
        try await prepare(on: phone, from: bundle)
        try Self.changeSizeOnMac(to: 30, in: &bundle)
        let set = bundle.preferences.fields[sizeKey]
        for _ in 0..<2 {
            try await pass(on: phone, with: &bundle)
            XCTAssertEqual(try phone.settings().readerFontSize, 30)
            XCTAssertEqual(bundle.preferences.fields[sizeKey], set)
        }
    }

    private let mergedBaseKey = "UserSettingsSync.mergedBase.v1"

    /// What was merged or agreed at one server says nothing of another, nor
    /// of the first once the phone has synced elsewhere. Two accounts can
    /// differ in the form of a letter alone, which Swift calls equal: a K and
    /// the Kelvin sign.
    func testWhatWasMergedAtAnotherServerIsNoBase() async throws {
        let server = "https://fixture.invalid/Lamp#"
        XCTAssertEqual(server + "K", server + "\u{212A}")
        for (first, second) in [(UserModulesFixture.source, UserModulesFixture.otherSource), (server + "K", server + "\u{212A}")] {
            for finishes in [false, true] {
                let when = "\(second), \(finishes ? "a pass" : "no pass") finished at the first"
                let (donor, agreed) = try await agreedPhone()
                XCTAssertEqual(try donor.settings().planWpm, 250)
                let phone = try await phone(), defaults = phone.suite.defaults
                func part(at source: String) -> PhoneSettingsPart {
                    PhoneSettingsPart(source: "bundle:" + source, defaults: defaults, database: phone.user,
                                      reading: BookReadingState.store(defaults: defaults))
                }
                var bundle = try changedOnAPhone(agreed, size: 24, wordsPerMinute: 300, dated: day)
                let atFirst = part(at: first)
                try await atFirst.receive(.init(bundle: bundle, revision: "read"))
                if finishes {
                    try atFirst.contribute(&bundle)
                    try atFirst.committed(.init(bundle: bundle, revision: "written"))
                    try await atFirst.finish()
                }
                // There the 300 would be the library's own against a base that had it.
                var elsewhere = try self.bundle(agreed, dated: day + 60) { $0.planWpm = 275 }
                try phone.change(at: 0) { $0.planWpm = 300 }
                let atSecond = part(at: second)
                try await write(atSecond, into: &elsewhere)
                try await atSecond.finish()
                XCTAssertEqual(try phone.settings().planWpm, 300, "the later of two with no shared history: \(when)")
                XCTAssertNil(defaults.object(forKey: mergedBaseKey), when)
            }
        }
    }

    /// A wipe takes the notes, writing and highlights, and leaves the
    /// settings, readings and plans. So the base it leaves too is still true
    /// of them, and nothing reads as removed here.
    func testAWipeAfterAFailedPassRemovesNoSettingOrReading() async throws {
        let (phone, agreed) = try await agreedPhone(), reading = "chosen_1_0_2027"
        var library = agreed
        try phone.user.updateSettings { $0.addPlan("chosen") }
        try phone.user.addCompletedReading(reading)
        try await pass(on: phone, with: &library)
        try await prepare(on: phone, from: bundle(library, dated: day) { $0.planWpm = 300 })
        XCTAssertNotNil(phone.suite.defaults.object(forKey: mergedBaseKey))

        let store = phone.store
        try await Task.detached { try store.userDatabase.prepareBackendTransition(previousSettings: .default) }.value
        try await SyncCoordinator.wipePersonalData(in: store, manager: .forPass(in: store), schedule: {})
        var later = try bundle(library, dated: day + 60) { $0.planWpm = 275 }
        try await pass(on: phone, with: &later)
        let (settings, readings) = try phone.user.syncSnapshot()
        XCTAssertEqual(settings.planWpm, 275)
        XCTAssertEqual(settings.readerFontSize, 24)
        XCTAssertEqual(settings.planIds, ["chosen"])
        XCTAssertEqual(readings.map(\.id), [reading])
        XCTAssertEqual(try readingIDs(in: later), [reading])
        XCTAssertEqual(LampSyncBundleLedgers.planProgress(in: later)?.selectedPlanIDs, ["chosen"])
    }

    // MARK: Copies put together

    private func combine(_ copies: [LampSyncSettingsBundle], on phone: Phone) async throws -> LampSyncSettingsBundle {
        var bundle = copies[0]
        let part = part(on: phone)
        try await part.receive(.init(bundle: bundle, revision: "read", versions: copies.dropFirst().enumerated().map {
            .init(bundle: $1, revision: "version \($0)")
        }))
        try part.contribute(&bundle)
        try part.committed(.init(bundle: bundle, revision: "written"))
        try await part.finish()
        return bundle
    }

    /// Three copies, dated long before the phone that puts them together, and
    /// one a Mac wrote with no row. The latest row's words a minute stand
    /// whichever copy is the current one, under that row's date: a new
    /// installation's row, dated today, would hold off all but the first.
    func testCopiesAreCombinedByTheirOwnDates() async throws {
        let phone = try await phone()
        var bundle = LampSyncSettingsBundle()
        try await pass(on: phone, with: &bundle)
        func day(_ number: Double) -> Date { Date(timeIntervalSince1970: 1_000_000_000 + number * 86_400) }
        let old = try self.bundle(bundle, dated: day(1)) { $0.planWpm = 300; $0.defaultQuizAgeGroup = "child" }
        let middle = try self.bundle(bundle, dated: day(2)) { $0.planWpm = 275 }
        let latest = try self.bundle(bundle, dated: day(3)) { $0.planWpm = 250 }
        var macs = old
        macs.userSettings = nil
        for copies in [[old, middle, latest], [latest, old, middle], [middle, latest, old], [macs, latest, middle, old]] {
            let row = try row(in: await combine(copies, on: phone))
            XCTAssertEqual(row.planWpm, 250)
            XCTAssertEqual(row.updatedAt, day(3))
            // Only the oldest has one that isn't a new installation's.
            XCTAssertEqual(row.defaultQuizAgeGroup, "child")
        }
        // The oldest said again on the last day, and so the latest.
        let again = try self.bundle(old, dated: day(3)) { _ in }
        for copies in [[old, again, middle], [again, old, middle], [middle, old, again]] {
            let row = try row(in: await combine(copies, on: phone))
            XCTAssertEqual(row.planWpm, 300)
            XCTAssertEqual(row.updatedAt, day(3))
        }
        let rowless = try await combine([macs, macs], on: phone)
        XCTAssertNil(rowless.userSettings)
    }

    /// 250 words a minute, then 300 on another phone. A third, which still
    /// has a new installation's, had something else changed on it last. The
    /// 300 is the last choice anyone made, whichever copy is the current one.
    /// A reading taken in with a row makes it no later than it is. Rows of one
    /// date have no later choice, but come to the same whatever their order.
    func testCopiesComeToTheSameInAnyOrder() async throws {
        let phone = try await phone()
        var bundle = LampSyncSettingsBundle()
        try await pass(on: phone, with: &bundle)
        for spaced in [true, false] {
            func date(_ number: Double) -> Date { Date(timeIntervalSince1970: 1_000_000_000 + (spaced ? number * 86_400 : 0)) }
            let a = try self.bundle(bundle, dated: date(1), finishing: ["chosen_1_0_2027"]) { $0.planWpm = 250 }
            let b = try self.bundle(bundle, dated: date(2), finishing: ["chosen_2_0_2027"]) {
                $0.planWpm = 300
                $0.defaultQuizAgeGroup = "child"
            }
            let c = try self.bundle(bundle, dated: date(3)) {
                $0.defaultQuizAgeGroup = "teen"
                $0.planInAppBible.toggle()
            }
            var macs = a
            macs.userSettings = nil
            var rows: [UserSettings] = []
            for copies in [[a, b, c], [a, c, b], [b, a, c], [b, c, a], [c, a, b], [c, b, a],
                           [macs, c, a, b], [c, macs, a, b], [b, c, a, macs]] {
                let combined = try await combine(copies, on: phone), row = try row(in: combined)
                XCTAssertEqual(try readingIDs(in: combined).sorted(), ["chosen_1_0_2027", "chosen_2_0_2027"])
                rows.append(row)
                guard spaced else { continue }
                XCTAssertEqual(row.planWpm, 300, "\(rows.count)")
                XCTAssertEqual(row.defaultQuizAgeGroup, "teen", "\(rows.count)")
                XCTAssertEqual(row.planInAppBible, try self.row(in: c).planInAppBible, "\(rows.count)")
                XCTAssertEqual(row.updatedAt, date(3), "\(rows.count)")
            }
            XCTAssertTrue(rows.allSatisfy { $0 == rows[0] }, "spaced: \(spaced): \(rows.map { ($0.planWpm, $0.defaultQuizAgeGroup, $0.planInAppBible) })")
        }
    }

    /// Nothing of the phone's goes into the copies, and nothing of theirs
    /// stays here, whether the run ends well, is stopped, or can't read one.
    func testCombiningCopiesLeavesThePhoneAlone() async throws {
        let phone = try await phone()
        var bundle = LampSyncSettingsBundle()
        try phone.user.updateSettings { $0.readerFontSize = 24 }
        for _ in 0..<2 { try await pass(on: phone, with: &bundle) }
        // A pass that failed has left what it merged, to be kept too.
        try await prepare(on: phone, from: bundle)
        XCTAssertNotNil(phone.suite.defaults.object(forKey: mergedBaseKey))
        var copy = try self.bundle(readElsewhere(in: bundle), dated: Date(timeIntervalSince1970: 4_000_000_000)) {
            $0.planWpm = 250
            $0.addPlan("theirs")
        }
        var progress = LampSyncPlanProgress()
        progress.recordSelection("theirs", at: 4_000_000_000_000)
        progress.recordCompletion("theirs_1_0_2027", at: 4_000_000_000_000)
        copy.planProgress = try progress.encoded()
        try Self.changeSizeOnMac(to: 30, in: &copy)
        try phone.user.updateSettings { $0.readerFontSize = 22 }
        var broken = copy
        broken.userSettings = Data("not a database".utf8)

        func scratch() throws -> Set<String> {
            Set(try FileManager.default.contentsOfDirectory(atPath: FileManager.default.temporaryDirectory.path)
                .filter(TemporaryFileSweeper.isLeftover))
        }
        func kept() throws -> [Data] {
            let domain = phone.suite.defaults.persistentDomain(forName: phone.suite.name) ?? [:]
            let (settings, readings) = try phone.user.syncSnapshot()
            return [try PropertyListSerialization.data(fromPropertyList: domain, format: .xml, options: 0),
                    Data("\(settings) \(settings.updatedAt.timeIntervalSince1970) \(readings)".utf8),
                    try XCTUnwrap(phone.user.planProgress()).encoded()]
        }
        func mainQueueDrains() async { await withCheckedContinuation { done in DispatchQueue.main.async { done.resume() } } }
        await mainQueueDrains()
        let before = try kept(), files = try scratch(), posts = OSAllocatedUnfairLock(initialState: 0)
        let observer = NotificationCenter.default.addObserver(forName: .userDatabaseDidChange, object: nil, queue: nil) { _ in
            posts.withLock { $0 += 1 }
        }
        defer { NotificationCenter.default.removeObserver(observer) }

        let combined = try await combine([bundle, copy], on: phone)
        try assertPublishes(30, as: copy.preferences.fields[sizeKey], combined, "combined")
        XCTAssertEqual(try row(in: combined).planWpm, 250)
        XCTAssertEqual(try row(in: combined).planIds, ["theirs"])
        XCTAssertEqual(LampSyncBundleLedgers.planProgress(in: combined)?.selectedPlanIDs, ["theirs"])

        let copies = [bundle, copy]
        let stopped = Task { @MainActor in
            withUnsafeCurrentTask { $0?.cancel() }
            return try await combine(copies, on: phone)
        }
        do {
            _ = try await stopped.value
            XCTFail("Expected the run to stop")
        } catch is CancellationError {}
        do {
            _ = try await combine([bundle, copy, broken], on: phone)
            XCTFail("Expected the copy not to be read")
        } catch is GRDB.DatabaseError {}

        await mainQueueDrains()
        XCTAssertEqual(try kept(), before)
        XCTAssertEqual(try scratch().subtracting(files), [])
        XCTAssertEqual(posts.withLock { $0 }, 0)
    }

    /// Another phone unticked a reading and dropped its plan in a copy that
    /// iCloud takes back while this phone is putting the copies together. What
    /// it said isn't this phone's to pass on.
    func testACopyTakenBackLeavesItsDeletionsBehind() async throws {
        let shared = try folder(), reading = "chosen_1_0_2027"
        let here = try await phone(), there = try await phone()
        try here.user.updateSettings { $0.addPlan("chosen") }
        try here.user.addCompletedReading(reading)
        for phone in [here, there, here] { try await phone.sync(with: shared.storage) }
        XCTAssertEqual(try there.user.syncSnapshot().readings.map(\.id), [reading])
        let apart = try folder(holding: shared.bytes())
        try there.user.removeCompletedReading(reading)
        try there.user.updateSettings { $0.removePlan("chosen") }
        try await there.sync(with: apart.storage)
        XCTAssertEqual(LampSyncBundleLedgers.planProgress(in: try apart.bundle())?.selectedPlanIDs, [])

        let other = try readElsewhere(in: shared.bundle())
        try shared.keep(apart.bundle())
        try shared.keep(other)
        let taken = OSAllocatedUnfairLock(initialState: false)
        try await LibrarySyncPass.$afterSafetyCheck.withValue({
            guard taken.withLock({ seen in defer { seen = true }; return !seen }) else { return }
            shared.withdraw()
            try shared.keep(other)
        }) { try await here.sync(with: shared.storage) }
        XCTAssertEqual([shared.count, shared.timesCombined], [0, 1])
        for _ in 0..<2 {
            let (settings, readings) = try here.user.syncSnapshot()
            XCTAssertEqual(settings.planIds, ["chosen"])
            XCTAssertEqual(readings.map(\.id), [reading])
            let ledger = try XCTUnwrap(LampSyncBundleLedgers.planProgress(in: shared.bundle()))
            XCTAssertEqual(ledger.selectedPlanIDs, ["chosen"])
            XCTAssertNotNil(ledger.completedReadings[reading])
            try await here.sync(with: shared.storage)
        }
    }

    // MARK: Three phones, and copies of two of them

    /// All three have 250 words a minute. The person sets 300 here (1). A
    /// phone that is offline still has 250 when something else is changed on
    /// it (2). A third takes the 300, and has its text size changed (3).
    /// iCloud then keeps the second's bundle beside the third's, either one as
    /// the current one. Nobody chose 250 after 300.
    func testAnOlderCopyDoesNotBringBackASettingALaterOneAgreesOn() async throws {
        for olderIsCurrent in [false, true] {
            for changesMore in [false, true] {
                let when = "older copy \(olderIsCurrent ? "current" : "kept"), "
                    + "later copy changes \(changesMore ? "another setting too" : "a shared setting only")"
                let shared = try folder()
                let here = try await phone(), offline = try await phone(), third = try await phone()
                try here.change(at: 0) { $0.planWpm = 250 }
                for phone in [here, offline, third, here] { try await phone.sync(with: shared.storage) }
                let apart = try folder(holding: shared.bytes())

                try here.change(at: 1) { $0.planWpm = 300 }
                try await here.sync(with: shared.storage)
                try offline.change(at: 2) { $0.defaultQuizAgeGroup = "child" }
                try await offline.sync(with: apart.storage)
                try await third.sync(with: shared.storage)
                try third.change(at: 3) {
                    $0.readerFontSize = 25
                    if changesMore { $0.planReaderCount = 2 }
                }
                try await third.sync(with: shared.storage)

                let older = try apart.bundle(), later = try shared.bundle()
                XCTAssertEqual(try row(in: older).planWpm, 250, when)
                XCTAssertEqual(try row(in: later).planWpm, 300, when)
                XCTAssertLessThan(try row(in: older).updatedAt, try row(in: later).updatedAt, when)
                XCTAssertEqual(try here.settings().planWpm, 300, when)

                let meeting = try folder(holding: (olderIsCurrent ? older : later).encoded())
                try meeting.keep(olderIsCurrent ? later : older)
                try await here.sync(with: meeting.storage)
                XCTAssertEqual([meeting.count, meeting.timesCombined], [0, 1], when)
                XCTAssertEqual(try here.settings().planWpm, 300, "on the phone: \(when)")
                XCTAssertEqual(try row(in: meeting.bundle()).planWpm, 300, "in the library: \(when)")
                XCTAssertEqual(try here.settings().readerFontSize, 25, when)
            }
        }
    }

    // MARK: A setting the Mac put back

    private enum Repeating: CaseIterable { case copiesHere, copiesThere, theOtherPhone, theOtherPhoneAfterIPhone2 }

    /// The Mac sets 30, which this phone takes. Before it syncs again the
    /// person goes back to 24 here. The library then says 30 once more without
    /// anyone choosing it: two bundles that differ in something else are
    /// combined, by either phone, or the other phone takes the 30 and writes
    /// it in the phones' row. iPhone 2.0.0 left that row, and its own copy of
    /// it, at 24 when it took the 30, and this phone may have been updated
    /// since.
    func testASizePutBackIsNotUndoneByALibraryThatOnlyRepeatsItself() async throws {
        for repeating in Repeating.allCases {
            let when = "\(repeating)", shared = try folder()
            let here = try await phone(), there = try await phone()
            try here.change(at: 0) { $0.readerFontSize = 24 }
            for phone in [here, there, here] { try await phone.sync(with: shared.storage) }
            var changed = try shared.bundle()
            try Self.changeSizeOnMac(to: 30, in: &changed)
            try Self.put(changed.encoded(), in: shared)
            try await here.sync(with: shared.storage)
            XCTAssertEqual(try here.settings().readerFontSize, 30, when)
            if repeating == .theOtherPhoneAfterIPhone2 { try leaveAsIPhone2(here, rowSize: 24) }
            try here.change(at: 1) { $0.readerFontSize = 24 }

            switch repeating {
            case .copiesHere: try shared.keep(readElsewhere(in: shared.bundle()))
            case .copiesThere:
                try shared.keep(readElsewhere(in: shared.bundle()))
                try await there.sync(with: shared.storage)
            case .theOtherPhone, .theOtherPhoneAfterIPhone2:
                for _ in 0..<2 { try await there.sync(with: shared.storage) }
                XCTAssertEqual(try row(in: shared.bundle()).readerFontSize, 30, when)
            }
            try await here.sync(with: shared.storage)
            XCTAssertEqual(try here.settings().readerFontSize, 24, when)
            try assertPublishes(24, as: nil, shared.bundle(), when)
            for phone in [there, here, there, here] {
                try await phone.sync(with: shared.storage)
                XCTAssertEqual(try phone.settings().readerFontSize, 24, when)
            }
        }
    }

    /// The settings this phone last agreed, with the size iPhone 2.0.0 kept
    /// there after taking another from the preferences.
    private func leaveAsIPhone2(_ phone: Phone, rowSize size: Float) throws {
        let key = "UserSettingsSync.readingsBase.v1", defaults = phone.suite.defaults
        let base = try JSONDecoder().decode(
            UserSettingsSyncManager.SettingsSyncBase.self, from: XCTUnwrap(defaults.data(forKey: key))
        )
        var settings = base.settings
        settings.readerFontSize = size
        defaults.set(try JSONEncoder().encode(UserSettingsSyncManager.SettingsSyncBase(
            source: base.source, token: base.token, readingIDs: base.readingIDs, settings: settings
        )), forKey: key)
    }

    private enum Combining: CaseIterable { case here, there, theMac }

    /// The phones' row says 24 and the Mac has put the size back to 18, which
    /// iPhone 2.0.0 took in one pass, leaving the row alone, before it was
    /// updated here. Two bundles with that row meet, and a phone or the Mac
    /// combines them, the Mac while this phone was trying to.
    func testTwoPhonesKeepASettingTheMacPutBackHoweverItsCopiesAreCombined() async throws {
        for combining in Combining.allCases {
            let shared = try folder()
            let here = try await phone(), there = try await phone()
            try here.change(at: 0) { $0.readerFontSize = 24 }
            for phone in [here, there, here] { try await phone.sync(with: shared.storage) }
            var changed = try shared.bundle()
            try Self.changeSizeOnMac(to: Double(factory), in: &changed)
            try Self.put(changed.encoded(), in: shared)
            try await here.sync(with: shared.storage)
            XCTAssertEqual(try here.settings().readerFontSize, factory, "\(combining)")
            XCTAssertEqual(try there.settings().readerFontSize, 24, "\(combining)")
            try Self.put(changed.encoded(), in: shared)
            try leaveAsIPhone2(here, rowSize: 24)
            XCTAssertEqual(try row(in: shared.bundle()).readerFontSize, 24, "\(combining)")
            let set = changed.preferences.fields[sizeKey]

            let copy = try readElsewhere(in: shared.bundle())
            try shared.keep(copy)
            switch combining {
            case .here: try await here.sync(with: shared.storage)
            case .there: try await there.sync(with: shared.storage)
            case .theMac:
                do {
                    try await LibrarySyncPass.$afterSafetyCheck.withValue({
                        shared.withdraw()
                        try Self.put(copy.encoded(), in: shared)
                    }) { try await here.sync(with: shared.storage) }
                    XCTFail("Expected the run to end")
                } catch LampSyncLibraryPass.PassError.mergingCopies(combined: false) {}
            }
            XCTAssertEqual([shared.count, shared.timesCombined], [0, combining == .theMac ? 0 : 1], "\(combining)")
            for phone in [here, there, here, there] {
                try await phone.sync(with: shared.storage)
                XCTAssertEqual(try phone.settings().readerFontSize, factory, "\(combining)")
            }
            try assertPublishes(factory, as: set, shared.bundle(), "\(combining)")
        }
    }
}

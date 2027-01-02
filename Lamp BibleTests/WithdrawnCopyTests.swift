import Foundation
import GRDB
@testable import LampCore
@testable import LampModuleKit
import os
import SwiftUI
import XCTest
@testable import Lamp_Bible

/// What a phone keeps of a bundle it read and then couldn't write over: a
/// copy iCloud took back, or a bundle another device wrote again meanwhile.
@MainActor
final class WithdrawnCopyTests: XCTestCase {
    private typealias KeptCopies = LibraryPassControllerTests.KeptCopies

    /// iCloud's, so that the poll takes the folder for the server in use.
    private let source = ICloudLibraryStorage.librarySource
    private let bundlePath = LampSyncSettingsStore.path
    private let plan = "companion"
    private let reading = "companion_1_0_2027"
    private let fontKey = "reader.fontSize"

    @MainActor private struct Phone {
        let store: ModuleDatabase
        let user: UserDatabase
        let suite: TemporaryDefaults
        let checks: SyncCoordinator
        let copies: KeptCopies
        let pass: LibrarySyncPass

        @discardableResult
        func run() async throws -> LibrarySyncPass.Report {
            let conversion = LibraryConversion(
                database: store, phone: store.phone,
                support: store.documentsURL.appendingPathComponent("Support"), kinds: ModuleType.allCases
            )
            guard case .synced(_, let report) = try await pass.runIfMigrated(conversion: conversion) else {
                throw LibrarySyncError.incomplete(["Expected a migrated library"])
            }
            return report
        }

        /// As `LibrarySyncPass.hasLocalWork(at:)` asks it of the app's own.
        func hasLocalWork() async -> Bool {
            guard let settings = try? user.syncSnapshot().settings else { return true }
            if UserDatabase.hasUnsyncedChanges(in: settings, defaults: suite.defaults) { return true }
            if SharedPreferenceArchiveSync.hasLocalChanges(
                source: "bundle:" + pass.source, settings: settings, defaults: suite.defaults
            ) { return true }
            return await pass.hasLocalWork()
        }

        func settings() throws -> UserSettings { try user.syncSnapshot().settings }
    }

    private func folder() throws -> KeptCopies {
        let copies = try KeptCopies()
        addTeardownBlock { try FileManager.default.removeItem(at: copies.root) }
        return copies
    }

    /// A phone with a library of its own that has synced with the folder and
    /// has nothing to send.
    private func phone(at copies: KeptCopies) async throws -> Phone {
        let store = try await Task.detached { [self] in
            let database = try UserModulesFixture.empty(in: self)
            try claimCollections(database)
            return database
        }.value
        try await store.phone.load()
        let suite = TemporaryDefaults()
        try await attemptRecordsMove(store, source: source, suite: suite)
        XCTAssertTrue(store.isSyncClaimed)
        let user = try await Task.detached {
            let user = store.userDatabase
            try user.saveSyncSettings(SyncSettings(backend: .icloudDrive, backendSelectionWasExplicit: true))
            return user
        }.value
        let checks = SyncCoordinator(database: store, userDatabase: user, defaults: suite.defaults)
        await checks.launchTask?.value
        XCTAssertTrue(isActiveLibraryEndpoint(copies.storage, checks: checks))
        let phone = self.phone(store, user, suite, checks, at: copies)
        try await phone.run()
        try await phone.run()
        return phone
    }

    private func phone(
        _ store: ModuleDatabase, _ user: UserDatabase, _ suite: TemporaryDefaults, _ checks: SyncCoordinator,
        at copies: KeptCopies
    ) -> Phone {
        var pass = LibrarySyncPass(storage: copies.storage, source: source, database: store, defaults: suite.defaults)
        pass.patience = .immediate
        pass.coordinator = checks
        return Phone(store: store, user: user, suite: suite, checks: checks, copies: copies, pass: pass)
    }

    private nonisolated func put(_ bytes: Data, in copies: KeptCopies) throws {
        let file = copies.root.appendingPathComponent("Library", isDirectory: true)
            .appendingPathComponent(LampSyncSettingsStore.path)
        try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
        try bytes.write(to: file, options: .atomic)
    }

    /// The bundle as `other` writes it after `act`, from the one the folder
    /// holds now and without touching it: what iCloud keeps as a copy when
    /// two devices write at once.
    private func written(
        by other: Phone, over copies: KeptCopies, _ act: (UserDatabase) throws -> Void
    ) async throws -> LampSyncSettingsBundle {
        let apart = try folder()
        try put(copies.bytes(), in: apart)
        try act(other.user)
        try await phone(other.store, other.user, other.suite, other.checks, at: apart).run()
        return try apart.bundle()
    }

    private nonisolated func readElsewhere(
        _ section: String, in bundle: LampSyncSettingsBundle
    ) throws -> LampSyncSettingsBundle {
        var reading = LampSyncBundleLedgers.bookReading(in: bundle) ?? .init()
        reading.record(.init(sectionID: section), for: "elsewhere")
        var copy = bundle
        copy.bookReading = try reading.encoded()
        return copy
    }

    /// The settings row and the finished readings a bundle carries.
    private func rows(in bundle: LampSyncSettingsBundle) throws -> (settings: UserSettings, readings: Set<String>) {
        let file = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString + ".db")
        defer { try? FileManager.default.removeItem(at: file) }
        try XCTUnwrap(bundle.userSettings).write(to: file)
        let queue = try DatabaseQueue(path: file.path)
        defer { try? queue.close() }
        return try queue.read { db in
            (try XCTUnwrap(UserSettings.fetchOne(db, key: 1)),
             Set(try String.fetchAll(db, sql: "SELECT id FROM completed_readings")))
        }
    }

    /// Runs a pass that is handed the copies kept now, which are gone, all
    /// but `left`, before it prepares and so before it can write. Gives back
    /// the bundle as the copies left were combined in it, if any were.
    private func runAsCopiesAreWithdrawn(
        _ phone: Phone, leaving left: LampSyncSettingsBundle?
    ) async throws -> LampSyncSettingsBundle? {
        let copies = phone.copies
        let pending = OSAllocatedUnfairLock(initialState: true), combined = OSAllocatedUnfairLock<Data?>(initialState: nil)
        copies.whenCombined {
            let bytes = try copies.bytes()
            combined.withLock { $0 = bytes }
        }
        do {
            try await LibrarySyncPass.$afterSafetyCheck.withValue({
                guard pending.withLock({ defer { $0 = false }; return $0 }) else { return }
                copies.withdraw()
                if let left { try copies.keep(left) }
            }) { _ = try await phone.run() }
            XCTAssertNotNil(left, "Nothing was left to combine, so the run had to end")
        } catch LampSyncLibraryPass.PassError.mergingCopies(combined: false) {
            XCTAssertNil(left)
        }
        XCTAssertFalse(pending.withLock { $0 })
        XCTAssertEqual(copies.count, 0)
        XCTAssertEqual(copies.timesCombined, left == nil ? 0 : 1)
        return try combined.withLock { $0 }.map(LampSyncSettingsBundle.decode)
    }

    // MARK: A reading unticked, or a plan dropped, in a copy taken back

    private enum Clearing: String { case reading, plan }
    /// A Mac writes the plan ledger alone. A phone writes its settings file too.
    private enum Writer: String, CaseIterable { case mac, phone }

    private func copy(
        clearing: Clearing, by writer: Writer, over copies: KeptCopies
    ) async throws -> LampSyncSettingsBundle {
        let plan = plan, reading = reading
        switch writer {
        case .mac:
            var copy = try copies.bundle()
            var progress = try XCTUnwrap(LampSyncBundleLedgers.planProgress(in: copy))
            switch clearing {
            case .reading: progress.recordUncompletion(reading, at: try XCTUnwrap(progress.readings[reading]?.presentSince) + 10)
            case .plan: progress.recordDeselection(plan, at: try XCTUnwrap(progress.selections[plan]?.presentSince) + 10)
            }
            copy.planProgress = try progress.encoded()
            return copy
        case .phone:
            let other = try await phone(at: copies)
            XCTAssertTrue(other.user.isReadingCompleted(reading))
            XCTAssertTrue(try other.settings().isPlanSelected(plan))
            return try await written(by: other, over: copies) { user in
                switch clearing {
                case .reading: try user.removeCompletedReading(reading)
                case .plan: try user.updateSettings { $0.removePlan(plan) }
                }
            }
        }
    }

    private func cleared(_ clearing: Clearing, in progress: LampSyncPlanProgress?) -> Int64? {
        switch clearing {
        case .reading: progress?.readings[reading]?.deletedAt
        case .plan: progress?.selections[plan]?.deletedAt
        }
    }

    private func expectKept(_ clearing: Clearing, on phone: Phone, _ when: String, line: UInt = #line) throws {
        XCTAssertTrue(phone.user.isReadingCompleted(reading), "\(when): the phone lost the reading", line: line)
        XCTAssertTrue(try phone.settings().isPlanSelected(plan), "\(when): the phone lost the plan", line: line)
        XCTAssertNil(cleared(clearing, in: try phone.user.planProgress()),
                     "\(when): the phone's plan ledger has the clearing", line: line)
    }

    private func expectKept(_ clearing: Clearing, in bundle: LampSyncSettingsBundle, _ when: String, line: UInt = #line) throws {
        XCTAssertNil(cleared(clearing, in: LampSyncBundleLedgers.planProgress(in: bundle)),
                     "\(when): the bundle has the clearing", line: line)
        let rows = try rows(in: bundle)
        XCTAssertTrue(rows.readings.contains(reading), "\(when): the bundle's settings file lost the reading", line: line)
        XCTAssertTrue(rows.settings.isPlanSelected(plan), "\(when): the bundle's settings file lost the plan", line: line)
    }

    /// A phone with the plan chosen and the reading finished, as agreed.
    private func planned() async throws -> Phone {
        let here = try await phone(at: folder())
        try here.user.updateSettings { $0.addPlan(plan) }
        try here.user.addCompletedReading(reading)
        try await here.run()
        try await here.run()
        try expectKept(.reading, in: here.copies.bundle(), "as agreed")
        let isPending = await here.hasLocalWork()
        XCTAssertFalse(isPending)
        return here
    }

    private func exercise(_ clearing: Clearing, leavingAnother: Bool, line: UInt = #line) async throws {
        for writer in Writer.allCases {
            let here = try await planned(), name = "\(clearing) by \(writer)"
            let withdrawn = try await copy(clearing: clearing, by: writer, over: here.copies)
            XCTAssertNotNil(cleared(clearing, in: LampSyncBundleLedgers.planProgress(in: withdrawn)), line: line)
            try expectKept(clearing, on: here, "\(name), before", line: line)
            let another = leavingAnother ? try readElsewhere("one", in: here.copies.bundle()) : nil
            try here.copies.keep(withdrawn)
            if let another { try here.copies.keep(another) }

            let combined = try await runAsCopiesAreWithdrawn(here, leaving: another)
            try expectKept(clearing, on: here, "\(name), once withdrawn", line: line)
            if let combined { try expectKept(clearing, in: combined, "\(name), combined with the other", line: line) }
            let isPending = await here.hasLocalWork()
            XCTAssertFalse(isPending, "\(name): the phone has an edit of its own to send", line: line)

            try await here.run()
            try expectKept(clearing, on: here, "\(name), a pass later", line: line)
            try expectKept(clearing, in: here.copies.bundle(), "\(name), a pass later", line: line)
        }
    }

    func testAReadingUntickedInAWithdrawnCopyStaysWhileAnotherCopyIsCombined() async throws {
        try await exercise(.reading, leavingAnother: true)
    }

    func testAReadingUntickedInAWithdrawnCopyStaysWithNoCopyLeft() async throws {
        try await exercise(.reading, leavingAnother: false)
    }

    func testAPlanDroppedInAWithdrawnCopyStaysWhileAnotherCopyIsCombined() async throws {
        try await exercise(.plan, leavingAnother: true)
    }

    func testAPlanDroppedInAWithdrawnCopyStaysWithNoCopyLeft() async throws {
        try await exercise(.plan, leavingAnother: false)
    }

    /// One that stands until the write is another device's change like any other.
    func testAClearingInACopyThatStandsIsTaken() async throws {
        for writer in Writer.allCases {
            for clearing in [Clearing.reading, .plan] {
                let here = try await planned(), name = "\(clearing) by \(writer)"
                try here.copies.keep(await copy(clearing: clearing, by: writer, over: here.copies))
                try await here.run()
                XCTAssertEqual([here.copies.count, here.copies.timesCombined], [0, 1], name)
                let bundle = try here.copies.bundle(), rows = try rows(in: bundle)
                XCTAssertNotNil(cleared(clearing, in: LampSyncBundleLedgers.planProgress(in: bundle)), name)
                XCTAssertEqual(here.user.isReadingCompleted(reading), clearing == .plan, name)
                XCTAssertEqual(rows.readings.contains(reading), clearing == .plan, name)
                XCTAssertEqual(try here.settings().isPlanSelected(plan), clearing == .reading, name)
                XCTAssertEqual(rows.settings.isPlanSelected(plan), clearing == .reading, name)
            }
        }
    }

    // MARK: What else is taken before the write

    /// A setting the devices don't share by name, so only the settings file
    /// carries it.
    func testASettingOnlyAWithdrawnCopyHasIsNotTaken() async throws {
        for leavingAnother in [true, false] {
            let here = try await planned(), other = try await phone(at: here.copies), name = "another: \(leavingAnother)"
            let before = try here.settings().planWpm
            let withdrawn = try await written(by: other, over: here.copies) { try $0.updateSettings { $0.planWpm = before + 50 } }
            XCTAssertEqual(try rows(in: withdrawn).settings.planWpm, before + 50)
            let another = leavingAnother ? try readElsewhere("one", in: here.copies.bundle()) : nil
            try here.copies.keep(withdrawn)
            if let another { try here.copies.keep(another) }
            _ = try await runAsCopiesAreWithdrawn(here, leaving: another)
            XCTAssertEqual(try here.settings().planWpm, before, "\(name), once withdrawn")
            try await here.run()
            XCTAssertEqual(try here.settings().planWpm, before, "\(name), a pass later")
            XCTAssertEqual(try rows(in: here.copies.bundle()).settings.planWpm, before, "\(name), in the bundle")
        }
    }

    /// A shared preference in a copy waits for the write already.
    func testASharedPreferenceOnlyAWithdrawnCopyHasIsNotTaken() async throws {
        let here = try await planned(), other = try await phone(at: here.copies)
        let before = try here.settings().readerFontSize
        let withdrawn = try await written(by: other, over: here.copies) { try $0.updateSettings { $0.readerFontSize = 24 } }
        XCTAssertEqual(withdrawn.preferences.fields[fontKey]?.value, .number(24))
        try here.copies.keep(withdrawn)
        _ = try await runAsCopiesAreWithdrawn(here, leaving: nil)
        XCTAssertEqual(try here.settings().readerFontSize, before)
        try await here.run()
        XCTAssertEqual(try rows(in: here.copies.bundle()).settings.readerFontSize, before)
        XCTAssertNil(try here.copies.bundle().preferences.fields[fontKey]?.value)
    }

    /// Runs an ordinary pass that reads the bundle as the other phone leaves
    /// it after `first`, and finds it as `second` leaves it when it writes.
    private func runAsTheBundleMoves(
        _ here: Phone, _ other: Phone, first: (UserDatabase) throws -> Void, second: (UserDatabase) throws -> Void
    ) async throws {
        try first(other.user)
        try await other.run()
        let read = try here.copies.bytes()
        try second(other.user)
        try await other.run()
        let found = try here.copies.bytes()
        XCTAssertNotEqual(read, found)
        try put(read, in: here.copies)
        let pending = OSAllocatedUnfairLock(initialState: true), copies = here.copies
        try await LibrarySyncPass.$afterSafetyCheck.withValue({ [self] in
            guard pending.withLock({ defer { $0 = false }; return $0 }) else { return }
            try put(found, in: copies)
        }) { _ = try await here.run() }
        XCTAssertFalse(pending.withLock { $0 })
        XCTAssertEqual(copies.timesCombined, 0)
    }

    /// The ledger dates both, so taking the untick early did no harm.
    func testAReadingTickedAgainDuringAPassIsKept() async throws {
        let here = try await planned(), other = try await phone(at: here.copies)
        try await runAsTheBundleMoves(
            here, other, first: { try $0.removeCompletedReading(self.reading) },
            second: { try $0.addCompletedReading(self.reading) }
        )
        XCTAssertTrue(here.user.isReadingCompleted(reading))
        XCTAssertTrue(try rows(in: here.copies.bundle()).readings.contains(reading))
    }

    // MARK: Copies that keep coming

    /// The app's poll of one phone, by a clock of its own.
    @MainActor private final class Poll {
        let phone: Phone
        let start = ContinuousClock.now
        private let elapsed = OSAllocatedUnfairLock(initialState: 0)
        private(set) var timesAskedForLocalWork = 0

        init(_ phone: Phone) {
            self.phone = phone
            phone.checks.clock = { [start, elapsed] in start + .seconds(elapsed.withLock { $0 }) }
        }

        func isDue(at second: Int) async -> Bool {
            elapsed.withLock { $0 = second }
            return await UserSettingsSyncManager.shared.pollDue(
                at: phone.copies.storage, database: phone.store, checks: phone.checks, now: start + .seconds(second),
                hasLocalWork: { _ in
                    self.timesAskedForLocalWork += 1
                    return await self.phone.hasLocalWork()
                }
            )
        }

        /// Whether it ran a pass, and whether that got through.
        func callAsFunction(at second: Int) async throws -> (ran: Bool, synced: Bool) {
            guard await isDue(at: second) else { return (false, false) }
            do {
                try await phone.run()
                return (true, true)
            } catch LampSyncLibraryPass.PassError.mergingCopies(combined: true) { return (true, false) }
        }
    }

    private func poll(_ phone: Phone) -> Poll {
        UserSettingsSyncManager.shared.resetListingForTesting()
        addTeardownBlock { @MainActor in UserSettingsSyncManager.shared.resetListingForTesting() }
        return Poll(phone)
    }

    /// Another device that writes each time this phone has.
    private final class OtherWriter: @unchecked Sendable {
        private let copies: KeptCopies
        private let add: @Sendable (Int, LampSyncSettingsBundle) throws -> LampSyncSettingsBundle
        private let state = OSAllocatedUnfairLock(initialState: (writes: 0, stopped: true))

        init(_ copies: KeptCopies, add: @escaping @Sendable (Int, LampSyncSettingsBundle) throws -> LampSyncSettingsBundle) {
            self.copies = copies
            self.add = add
        }

        func start() throws {
            state.withLock { $0.stopped = false }
            try write()
        }

        func stop() { state.withLock { $0.stopped = true } }

        private func write() throws {
            let number = state.withLock { state -> Int? in
                guard !state.stopped else { return nil }
                state.writes += 1
                return state.writes
            }
            guard let number else { return }
            try copies.keep(add(number, copies.bundle()))
            copies.whenCombined { try self.write() }
        }
    }

    private func otherWriter(_ copies: KeptCopies) -> OtherWriter {
        OtherWriter(copies) { [self] in try readElsewhere("section \($0)", in: $1) }
    }

    /// Every poll would find the bundle moved, a copy beside it and this
    /// phone's own unsent note, so none of those may set the pace.
    func testThePollCombinesCopiesThatKeepComingLessAndLessOften() async throws {
        let here = try await phone(at: folder()), copies = here.copies, poll = poll(here), other = otherWriter(copies)
        try await here.store.phone.library.setPersonalVerseNote(reference: 1_001_001, content: "Waiting")
        try other.start()
        var passes: [Int] = []
        for second in stride(from: 30, through: 1_500, by: 30) {
            let asked = copies.timesAsked, askedForLocalWork = poll.timesAskedForLocalWork
            let result = try await poll(at: second)
            XCTAssertFalse(result.synced)
            if result.ran { passes.append(second) } else {
                XCTAssertEqual(copies.timesAsked, asked, "\(second)")
                XCTAssertEqual(poll.timesAskedForLocalWork, askedForLocalWork, "\(second)")
            }
        }
        XCTAssertEqual(passes, [30, 60, 120, 240, 480, 960, 1_440])
        XCTAssertEqual(copies.timesCombined, 2 * passes.count)

        // An edit's own pass isn't held, and doesn't put the poll's off.
        XCTAssertTrue(here.checks.waitsBesideCopies(at: poll.start + .seconds(1_500)))
        XCTAssertTrue(here.checks.moveDue(at: poll.start + .seconds(1_500)))
        do {
            try await here.run()
            XCTFail("Expected copies again")
        } catch LampSyncLibraryPass.PassError.mergingCopies(combined: true) {}

        // They stop, with the last still there.
        other.stop()
        XCTAssertEqual(copies.count, 1)
        passes = []
        for second in stride(from: 1_530, through: 2_400, by: 30) {
            let result = try await poll(at: second)
            XCTAssertEqual(result.ran, result.synced, "\(second)")
            if result.ran { passes.append(second) }
        }
        XCTAssertEqual(passes, [1_920])
        XCTAssertEqual(copies.count, 0)
        let isPending = await here.hasLocalWork()
        XCTAssertFalse(isPending)
    }

    /// Whether the copies were combined on the way or there were none left.
    func testAPassThatFinishesStartsTheWaitAfresh() async throws {
        for leavesOne in [true, false] {
            let here = try await phone(at: folder()), copies = here.copies, poll = poll(here), other = otherWriter(copies)
            func passes(from first: Int, through last: Int) async throws -> [Int] {
                var passes: [Int] = []
                for second in stride(from: first, through: last, by: 30) where try await poll(at: second).ran { passes.append(second) }
                return passes
            }
            try other.start()
            let before = try await passes(from: 30, through: 210)
            XCTAssertEqual(before, [30, 60, 120])
            other.stop()
            if !leavesOne { copies.withdraw() }
            // An edit's own pass gets through while the poll waits.
            XCTAssertTrue(here.checks.waitsBesideCopies(at: poll.start + .seconds(210)))
            try await here.run()
            XCTAssertFalse(here.checks.waitsBesideCopies(at: poll.start + .seconds(210)))
            try other.start()
            let after = try await passes(from: 240, through: 420)
            XCTAssertEqual(after, [240, 270, 330], "leaves one: \(leavesOne)")
        }
    }

    /// Another pass can be owed for hours, as while a safety copy waits for
    /// room. Neither wait is the other's.
    func testAnotherPassOwedDoesNotSetTheWaitBesideCopies() async throws {
        let here = try await phone(at: folder()), poll = poll(here), checks = here.checks, other = otherWriter(here.copies)
        checks.settleAnotherPass(at: source, isOwed: true, now: poll.start)
        for second in [120, 360, 840, 1_800] {
            XCTAssertTrue(checks.claimAnotherPass(at: poll.start + .seconds(second)))
        }
        // It is next due at 3,600 seconds, having waited as long as it can.
        try other.start()
        var passes: [Int] = []
        for second in stride(from: 1_830, through: 3_750, by: 30) where try await poll(at: second).ran { passes.append(second) }
        // Nothing runs at 3,600, while the poll waits beside copies. The pass
        // at 3,720 does for both.
        XCTAssertEqual(passes, [1_830, 1_860, 1_920, 2_040, 2_280, 2_760, 3_240, 3_720])
        XCTAssertFalse(checks.claimAnotherPass(at: poll.start + .seconds(3_720 + 1_799)))
        XCTAssertTrue(checks.claimAnotherPass(at: poll.start + .seconds(3_720 + 1_800)))
    }

    /// One owed before the copies came still runs, though nothing is to be
    /// sent and nobody's file has moved.
    func testAnotherPassOwedRunsOnceThePollNoLongerWaits() async throws {
        let here = try await phone(at: folder()), poll = poll(here), checks = here.checks
        checks.settleAnotherPass(at: source, isOwed: true, now: poll.start)
        // It is due at 120 seconds, and the poll waits from then until 240.
        for second in [30, 60, 120] {
            checks.endedBesideCopies(at: source, now: poll.start + .seconds(second))
        }
        let held = await poll.isDue(at: 239), then = await poll.isDue(at: 240)
        XCTAssertEqual([held, then], [false, true])
        XCTAssertFalse(checks.claimAnotherPass(at: poll.start + .seconds(479)))
        XCTAssertTrue(checks.claimAnotherPass(at: poll.start + .seconds(480)))
    }

    func testAChangeOfServerAndAWipeEndTheWaitBesideCopies() async throws {
        for wipes in [true, false] {
            let here = try await phone(at: folder()), poll = poll(here), checks = here.checks
            checks.endedBesideCopies(at: source, now: poll.start)
            XCTAssertTrue(checks.waitsBesideCopies(at: poll.start))
            if wipes {
                SyncCoordinator.commitWipe(of: here.store, manager: ModuleSyncManager.forPass(in: here.store))
            } else {
                let user = here.user
                try await Task.detached { try user.saveSyncSettings(.default) }.value
                await checks.takeSavedSettings()
            }
            XCTAssertFalse(checks.waitsBesideCopies(at: poll.start), "wipes: \(wipes)")
            XCTAssertFalse(checks.claimPassBesideCopies(at: poll.start + .seconds(7_200)), "wipes: \(wipes)")
        }
    }

    /// The bundle came before the notes file it names. The wait is no error,
    /// and Settings speaks of it once it has lasted an hour. The phone keeps
    /// when it began from pass to pass, or it would never end.
    func testNotesWaitingForAnotherDevicesAreSaidOnlyAfterAnHour() async throws {
        for wipes in [false, true] {
            let here = try await phone(at: folder()), checks = here.checks, notes = "Notes/notes.lamp"
            let start = ModuleDatabase.nowMilliseconds() + 60_000, hour: Int64 = 3_600_000
            func run(at time: Int64) async throws {
                try await LampLibrary.$fixedMilliseconds.withValue(time) { _ = try await here.run() }
            }
            func write(_ text: String, at time: Int64) async throws {
                try await LampLibrary.$fixedMilliseconds.withValue(time) {
                    _ = try await here.store.phone.library.setPersonalVerseNote(reference: 1_001_001, content: text)
                }
            }
            try await write("Light", at: start)
            for time in [start + 1, start + 2] { try await run(at: time) }
            XCTAssertNil(checks.lateCopies)
            let file = here.copies.root.appendingPathComponent("Library/" + notes), agreed = try Data(contentsOf: file)
            var bundle = try here.copies.bundle()
            let theirs = "\"" + String(repeating: "a", count: 64) + "\""
            bundle.manifest = try bundle.manifest.recordingWrite(notes, revision: theirs, replacing: nil, at: start + 3)
            try put(bundle.encoded(), in: here.copies)
            try await write("Light, and more", at: start + 4)

            let text = "A newer copy of your notes is still coming from another device. "
                + "Your changes here are kept, and will be sent once it arrives. Opening Lamp on the other device can help."
            var poll = ContinuousClock.now
            for (time, said) in [(start + 5, nil), (start + 5 + hour - 1, nil), (start + 5 + hour, text)] as [(Int64, String?)] {
                // A pass with a failure throws.
                try await run(at: time)
                XCTAssertEqual(checks.lateCopies, said)
                XCTAssertEqual(checks.heldWritings, [])
                let kept = try here.store.fileRecords().sources[source]?.namedCopies
                XCTAssertEqual(kept, [notes: .init(revision: theirs, since: start + 5)])
                XCTAssertEqual(try Data(contentsOf: file), agreed)
                // Claiming one puts the next off.
                poll += .seconds(7_200)
                XCTAssertTrue(checks.claimAnotherPass(at: poll))
            }
            // What a pass at another server ends with isn't this one's.
            checks.passFinished(at: UserModulesFixture.otherSource, held: [])
            checks.settleAnotherPass(at: UserModulesFixture.otherSource, isOwed: false)
            XCTAssertEqual(checks.lateCopies, text)
            let shown = Hosted(Form { Section { LateCopiesNotice(text: checks.lateCopies) } header: { Text("Sync") } })
            try await shown.eventually("the notice") { shown.says(text) }
            let shot = XCTAttachment(image: UIGraphicsImageRenderer(bounds: shown.window.bounds).image { _ in
                shown.window.drawHierarchy(in: shown.window.bounds, afterScreenUpdates: true)
            })
            (shot.name, shot.lifetime) = ("late-copies", .keepAlways)
            add(shot)
            shown.close()
            if wipes {
                SyncCoordinator.commitWipe(of: here.store, manager: ModuleSyncManager.forPass(in: here.store))
            } else {
                // With the day gone, the first opening notes the time and
                // later ones keep it, however short each is.
                let overdue = start + 6 + 24 * hour
                for time in [overdue, overdue + 60_000, overdue + 119_999] {
                    try await run(at: time)
                    XCTAssertEqual(try Data(contentsOf: file), agreed)
                    let kept = try here.store.fileRecords().sources[source]?.namedCopies
                    XCTAssertEqual(kept, [notes: .init(revision: theirs, since: start + 5, overdueSince: overdue)])
                }
                try await run(at: overdue + 24 * hour)
                XCTAssertNotEqual(try Data(contentsOf: file), agreed)
            }
            XCTAssertNil(checks.lateCopies, "wipes: \(wipes)")
        }
    }

    /// Nothing was written, but the pass ended there all the same. What it
    /// was to send can be something the poll doesn't look for, as a bookmark is.
    func testThePollWaitsWhereCopiesWereWithdrawn() async throws {
        for looksForIt in [true, false] {
            let here = try await phone(at: folder()), poll = poll(here)
            if looksForIt {
                try await here.store.phone.library.setPersonalVerseNote(reference: 1_001_001, content: "Waiting")
            } else {
                let isDue = await poll.isDue(at: 0)
                XCTAssertFalse(isDue)
            }
            try here.copies.keep(readElsewhere("one", in: here.copies.bundle()))
            _ = try await runAsCopiesAreWithdrawn(here, leaving: nil)
            let asked = here.copies.timesAsked
            let held = await poll.isDue(at: 29)
            XCTAssertFalse(held)
            XCTAssertEqual([here.copies.timesAsked, poll.timesAskedForLocalWork], [asked, looksForIt ? 0 : 1])
            let result = try await poll(at: 30)
            XCTAssertTrue(result.synced, "looks for it: \(looksForIt)")
        }
    }

    /// The copies are gone by the second run, so one that fails over
    /// something else is tried again as any pass is.
    func testThePollDoesNotWaitOnceTheCopiesAreCombined() async throws {
        struct Failed: Error {}
        let here = try await phone(at: folder()), poll = poll(here)
        try await here.store.phone.library.setPersonalVerseNote(reference: 1_001_001, content: "Waiting")
        try here.copies.keep(readElsewhere("one", in: here.copies.bundle()))
        let runs = OSAllocatedUnfairLock(initialState: 0)
        do {
            try await LibrarySyncPass.$afterSafetyCheck.withValue({
                if runs.withLock({ $0 += 1; return $0 }) == 2 { throw Failed() }
            }) { _ = try await here.run() }
            XCTFail("Expected the second run to fail")
        } catch is Failed {}
        XCTAssertEqual([here.copies.count, here.copies.timesCombined], [0, 1])
        XCTAssertFalse(here.checks.waitsBesideCopies(at: poll.start))
        let result = try await poll(at: 1)
        XCTAssertTrue(result.synced)
    }

    // MARK: Work a pass leaves

    /// Runs a pass that ends in failures, and answers them.
    private func failures(of phone: Phone) async throws -> [String] {
        do {
            try await phone.run()
            XCTFail("Expected a failure")
            return []
        } catch LibrarySyncError.incomplete(let failures) { return failures }
    }

    /// The wait for a copy is over and the folder refuses the send. The
    /// waiting passes noted the library as it is, and the bundle hasn't moved,
    /// so nothing else would bring the poll back to it.
    func testASendRefusedOnceItsWaitIsOverIsTriedAgain() async throws {
        let here = try await phone(at: folder()), checks = here.checks, notes = "Notes/notes.lamp"
        let start = ModuleDatabase.nowMilliseconds() + 60_000, day: Int64 = 86_400_000
        func at<T>(_ time: Int64, _ work: () async throws -> T) async throws -> T {
            try await LampLibrary.$fixedMilliseconds.withValue(time, operation: work)
        }
        func write(_ text: String) async throws {
            _ = try await here.store.phone.library.setPersonalVerseNote(reference: 1_001_001, content: text)
        }
        func isUnsent() async -> Bool {
            await LibrarySyncPass.hasUnsentNotes(
                inModule: LampSyncLocalDeletion.notesCollectionID, source: source, database: here.store, defaults: here.suite.defaults)
        }
        try await at(start) { try await write("Light") }
        for time in [start + 1, start + 2] { try await at(time) { _ = try await here.run() } }
        let sentAtFirst = await isUnsent()
        XCTAssertFalse(sentAtFirst)
        var bundle = try here.copies.bundle()
        bundle.manifest = try bundle.manifest.recordingWrite(
            notes, revision: "\"" + String(repeating: "a", count: 64) + "\"", replacing: nil, at: start + 3)
        try put(bundle.encoded(), in: here.copies)
        try await at(start + 4) { try await write("Light, and more") }
        for time in [start + 5, start + 5 + day] { try await at(time) { _ = try await here.run() } }
        let isLocalWork = await here.hasLocalWork(), unsent = await isUnsent()
        XCTAssertEqual([isLocalWork, unsent], [false, true])

        let poll = poll(here), before = try here.copies.bytes()
        // Taken, so that what is owed afterwards is the refused pass's own.
        XCTAssertTrue(checks.claimAnotherPass(at: poll.start + .seconds(121)))
        let folder = here.copies.root.appendingPathComponent("Library/Notes")
        try FileManager.default.setAttributes([.posixPermissions: 0o500], ofItemAtPath: folder.path)
        defer { try? FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: folder.path) }
        let refused = try await at(start + 5 + day + 120_000) { try await failures(of: here) }
        XCTAssertEqual(refused.count, 1)
        XCTAssertTrue(refused.first?.hasPrefix(notes) == true)
        XCTAssertEqual(try here.copies.bytes(), before)
        let stillUnsent = await isUnsent(), stillLocalWork = await here.hasLocalWork()
        XCTAssertEqual([stillUnsent, stillLocalWork], [true, false])
        let early = await poll.isDue(at: 121 + 239), then = await poll.isDue(at: 121 + 240)
        XCTAssertEqual([early, then], [false, true])

        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: folder.path)
        try await at(start + 6 + day + 120_000) { _ = try await here.run() }
        let sent = await isUnsent()
        XCTAssertFalse(sent)
        XCTAssertFalse(checks.claimAnotherPass(at: poll.start + .seconds(7_200)))
    }

    /// A deck from another device, in the folder. Answers the phone's own.
    private func bringDeck(to phone: Phone) throws -> LampPresentationDeckStore {
        let theirs = LampPresentationDeckStore(rootURL: phone.copies.root.appendingPathComponent("Made elsewhere"))
        let made = try theirs.save(LampPresentationDeck(
            id: "sunday", title: "Sunday", slides: [.init(layout: .title, blocks: [.init(kind: .title, text: "Sunday")])]))
        let folder = phone.copies.root.appendingPathComponent("Library/" + LampPresentationDeckPortableLayout.directoryPath)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        try FileManager.default.copyItem(at: made, to: folder.appendingPathComponent(made.lastPathComponent))
        return PresentationDeckStorage(documentsURL: phone.store.documentsURL, defaults: phone.suite.defaults).syncedStore
    }

    /// The same phone, with `act` run at each call the deck pull makes.
    private func phone(_ phone: Phone, asDecksComeDown act: @escaping @Sendable (String) async throws -> Void) -> Phone {
        var pass = LibrarySyncPass(storage: WatchedDecks(store: phone.copies.storage, act: act), source: source,
                                   database: phone.store, defaults: phone.suite.defaults)
        pass.patience = .immediate
        pass.coordinator = phone.checks
        return Phone(store: phone.store, user: phone.user, suite: phone.suite, checks: phone.checks, copies: phone.copies, pass: pass)
    }

    /// The app's iCloud store. Only the deck pull lists and reads files so.
    private struct WatchedDecks: LibraryEndpoint, LampSyncVersionedStore, LampSyncRootedStore {
        var store: ICloudLibraryStorage
        let act: @Sendable (String) async throws -> Void

        var librarySource: String { store.librarySource }
        func listFiles(path: String) async throws -> [StoredFileListing] {
            try await act(path)
            return try await store.listFiles(path: path)
        }
        func readDatedFile(path: String, listed: Date?) async throws -> DatedFile {
            try await act(path)
            return try await store.readDatedFile(path: path, listed: listed)
        }

        func requiringRoot() -> Self { .init(store: store.requiringRoot(), act: act) }
        func makingRoot() throws -> Self { try .init(store: store.makingRoot(), act: act) }
        func list(directory: String) async throws -> [LampSyncRemoteEntry]? { try await store.list(directory: directory) }
        func read(path: String) async throws -> LampSyncRemoteFile? { try await store.read(path: path) }
        func read(path: String, into url: URL) async throws -> LampSyncDownloadedFile? { try await store.read(path: path, into: url) }
        func revision(path: String) async throws -> String? { try await store.revision(path: path) }
        func write(_ data: Data, to path: String, condition: LampSyncWriteCondition) async throws -> String? {
            try await store.write(data, to: path, condition: condition)
        }
        func write(fileAt url: URL, to path: String, condition: LampSyncWriteCondition) async throws -> String? {
            try await store.write(fileAt: url, to: path, condition: condition)
        }
        func delete(path: String, condition: LampSyncWriteCondition) async throws { try await store.delete(path: path, condition: condition) }
        func readWithVersions(
            path: String, into url: URL
        ) async throws -> (current: LampSyncDownloadedFile?, versions: [LampSyncDownloadedFile]) {
            try await store.readWithVersions(path: path, into: url)
        }
        func resolveVersions(
            of path: String, writing data: Data, ifRevision revision: String, resolving versions: Set<String>
        ) async throws -> String {
            try await store.resolveVersions(of: path, writing: data, ifRevision: revision, resolving: versions)
        }
        func resolveVersions(of path: String, keeping revision: String, resolving versions: Set<String>) async throws {
            try await store.resolveVersions(of: path, keeping: revision, resolving: versions)
        }
        func hasVersions(path: String) async throws -> Bool { try await store.hasVersions(path: path) }
        func isAvailable() async -> Bool { await store.isAvailable() }
        func readFile(path: String) async throws -> Data { try await store.readFile(path: path) }
        func directoryURL(for type: ModuleType) -> URL? { store.directoryURL(for: type) }
        func getSyncStatus(type: ModuleType, fileName: String) async -> ModuleSyncStatus { .notAvailable }
    }

    /// Decks can take minutes to come down. What core found is said before.
    func testWhatAPassFoundIsSaidBeforeItsDecksComeDown() async throws {
        let here = try await phone(at: folder()), checks = here.checks, notes = "Notes/notes.lamp"
        let start = ModuleDatabase.nowMilliseconds() + 60_000, hour: Int64 = 3_600_000
        func at(_ time: Int64, _ work: () async throws -> Void) async throws {
            try await LampLibrary.$fixedMilliseconds.withValue(time, operation: work)
        }
        func write(_ text: String) async throws {
            _ = try await here.store.phone.library.setPersonalVerseNote(reference: 1_001_001, content: text)
        }
        try await at(start) { try await write("Light") }
        for time in [start + 1, start + 2] { try await at(time) { _ = try await here.run() } }
        var bundle = try here.copies.bundle()
        bundle.manifest = try bundle.manifest.recordingWrite(
            notes, revision: "\"" + String(repeating: "a", count: 64) + "\"", replacing: nil, at: start + 3)
        try put(bundle.encoded(), in: here.copies)
        try await at(start + 4) { try await write("Light, and more") }
        try await at(start + 5) { _ = try await here.run() }
        XCTAssertNil(checks.lateCopies)
        checks.recordMissingModules(["Translations/ESVs.lamp": .notOnServer], source: source)

        let source = source, seen = OSAllocatedUnfairLock(initialState: [[Bool]]())
        let watched = phone(here) { _ in
            let now = await MainActor.run { [checks.missingModules[source] == nil, checks.lateCopies != nil] }
            seen.withLock { $0.append(now) }
        }
        try await at(start + 5 + hour) { _ = try await watched.run() }
        XCTAssertEqual(seen.withLock { $0.first }, [true, true])
    }

    /// A change of server ends the pass as its decks come down: as they are
    /// listed, or during one, which the pull would list as not fetched.
    func testAPassEndedAsItsDecksComeDownLeavesNoRetryAndNoError() async throws {
        let deck = LampPresentationDeckPortableLayout.directoryPath + "/sunday.lampdeck"
        for (path, asksFirst) in [(LampPresentationDeckPortableLayout.directoryPath, false), (deck, false), (deck, true)] {
            let here = try await phone(at: folder()), checks = here.checks, decks = try bringDeck(to: here)
            let poll = ContinuousClock.now
            // One owed already is left as it was.
            if asksFirst { checks.settleAnotherPass(at: source, isOwed: true, now: poll) }
            let ended = phone(here) { asked in
                guard asked == path else { return }
                withUnsafeCurrentTask { $0?.cancel() }
                try Task.checkCancellation()
            }
            do {
                try await Task { _ = try await ended.run() }.value
                XCTFail("Expected it to end")
            } catch is CancellationError {}
            // Well after one begun as the pass ended would be due.
            XCTAssertEqual(checks.claimAnotherPass(at: poll + .seconds(3_600)), asksFirst, path)
            XCTAssertNil(checks.uncheckedLibraries[source])
            XCTAssertNil(try? decks.deck(id: "sunday"))
            try await here.run()
            XCTAssertEqual(try decks.deck(id: "sunday")?.title, "Sunday")
            XCTAssertFalse(checks.claimAnotherPass(at: poll + .seconds(7_200)))
        }
    }

    /// A deck that comes and can't be kept here fails the pass after the
    /// library's part of it is done. Each time it does, the next waits longer.
    func testDecksThatCannotBeKeptAreTriedLessAndLessOften() async throws {
        let here = try await phone(at: folder()), decks = try bringDeck(to: here)
        try? FileManager.default.removeItem(at: decks.decksDirectoryURL)
        try FileManager.default.createDirectory(at: decks.rootURL, withIntermediateDirectories: true)
        try Data().write(to: decks.decksDirectoryURL)

        let poll = poll(here), before = try here.copies.bytes()
        // The poll looks into the folders once, and starts a pass for the deck.
        let forTheDeck = await poll.isDue(at: 0)
        XCTAssertTrue(forTheDeck)
        let first = try await failures(of: here)
        XCTAssertEqual(first.count, 1)
        XCTAssertTrue(first.first?.hasPrefix("mirroring decks: ") == true)
        XCTAssertEqual(try here.copies.bytes(), before)
        let early = await poll.isDue(at: 119)
        XCTAssertFalse(early)
        // The first was timed by the clock itself, so it is taken well after.
        var second = 3_600
        let taken = await poll.isDue(at: second)
        XCTAssertTrue(taken)
        for wait in [240, 480, 960, 1_800, 1_800] {
            let failed = try await failures(of: here)
            XCTAssertEqual(failed, first)
            let held = await poll.isDue(at: second + wait - 1)
            second += wait
            let due = await poll.isDue(at: second)
            XCTAssertEqual([held, due], [false, true], "\(wait)")
        }

        try FileManager.default.removeItem(at: decks.decksDirectoryURL)
        try await here.run()
        XCTAssertEqual(try decks.deck(id: "sunday")?.title, "Sunday")
        let owed = await poll.isDue(at: second + 7_200)
        XCTAssertFalse(owed)
    }
}

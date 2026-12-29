import Combine
import CryptoKit
import Foundation
import GRDB
@testable import LampCore
import LampModuleKit
import os
import XCTest
@testable import Lamp_Bible

extension LibraryConversion {
    /// What a launch does with a store, as far as the app opening or the
    /// screen that stops it.
    @MainActor @discardableResult
    func launch(
        manager: ModuleSyncManager, checks: SyncCoordinator? = nil, schedule: @escaping () -> Void = {}
    ) async -> LibraryLaunchGate.State {
        let coordinator: SyncCoordinator
        if let checks { coordinator = checks } else {
            let user = await Task.detached { [database] in database.userDatabase }.value
            coordinator = SyncCoordinator(database: database, userDatabase: user, defaults: exceptionDefaults!)
            await coordinator.launchTask?.value
        }
        let gate = LibraryLaunchGate(
            conversion: { self }, manager: { manager }, checks: { coordinator }, settled: {},
            isInBackground: { false }, sleep: { _ in }, schedule: schedule
        )
        let state = await gate.start()
        if state == .open {
            await LibraryRecordsMove.atLaunch(manager: manager, checks: coordinator, conversion: self, listing: {}, schedule: schedule)?.value
        }
        return state
    }
}

extension LibraryLaunchGate {
    /// Passes it, up to where it opens or stops.
    @discardableResult
    func start() async -> State {
        Task { await pass() }
        await Task.yield()
        return await settledState()
    }

    /// The state it opens or stops in, after leaving the one it is in if
    /// `leaving`. A loop over `$state.values` could wait for good: it is told
    /// nothing that is published between one value and its asking for the next.
    func settledState(leaving: Bool = false) async -> State {
        var settled: State?
        let watching = $state.dropFirst(leaving ? 1 : 0).first {
            if case .stopped = $0 { true } else { $0 == .open }
        }.sink { settled = $0 }
        defer { watching.cancel() }
        await until("the gate opens or stops", within: .seconds(120)) { settled != nil }
        return settled ?? state
    }
}

@MainActor
final class LibraryLaunchGateTests: XCTestCase {
    private typealias Step = LibraryConversion.Step
    private typealias Stop = LibraryLaunchGate.Stop
    private struct Killed: Error {}
    private let fm = FileManager.default
    private let source = UserModulesFixture.source
    private let personal = Set(PersonalConversionPreflight.kinds)
    private let every = Set(ModuleType.allCases)

    /// One device: its store, and what each launch would find of it.
    @MainActor private final class Device {
        let store: ModuleDatabase
        let suite: TemporaryDefaults
        let manager: ModuleSyncManager
        let checks: SyncCoordinator
        var job: LibraryConversion
        var inBackground = false
        var settled = 0
        var sleeps = 0
        private let log = OSAllocatedUnfairLock(initialState: [String]())
        var lines: [String] { log.withLock { $0 } }
        private var watching: AnyCancellable?
        private(set) var states: [LibraryLaunchGate.State] = []
        lazy var gate: LibraryLaunchGate = {
            let hears: @Sendable (LibraryConversionPreflight.LogLine) -> Void = { [log] line in log.withLock { $0.append(line.publicText) } }
            let gate = LibraryLaunchGate(
                // One that stops waits for its answer for good. It may keep no
                // store open once the device has gone.
                conversion: { [unowned self] in job }, manager: { [unowned self] in manager }, checks: { [unowned self] in checks },
                settled: { [unowned self] in settled += 1 }, isInBackground: { [unowned self] in inBackground },
                sleep: { [unowned self] _ in sleeps += 1; await Task.yield() }, schedule: {},
                log: hears
            )
            watching = gate.$state.sink { [unowned self] in states.append($0) }
            return gate
        }()

        init(_ store: ModuleDatabase, syncOn: String? = nil, suite: TemporaryDefaults = .init()) async {
            self.store = store
            self.suite = suite
            manager = ModuleSyncManager.forPass(in: store)
            await manager.initialConflictLoad?.value
            // As `settled` leaves the app's.
            try? await store.phone.load()
            let user = await Task.detached { store.userDatabase }.value
            checks = SyncCoordinator(database: store, userDatabase: user, defaults: suite.defaults)
            await checks.launchTask?.value
            checks.moveSource.withLock { $0 = syncOn }
            job = LibraryConversion(
                database: store, phone: store.phone, support: LibraryConversion.support(for: store),
                kinds: LibraryConversion.order, exceptionDefaults: suite.defaults,
                isSyncOff: { syncOn == nil }, availableBytes: { _ in .max }
            )
        }

        var exceptions: LibraryExceptions { get throws { try LibraryExceptions.load(suite.defaults) } }

        /// The same device after the app was killed.
        func relaunched(syncOn: String? = nil) async throws -> Device {
            let file = store.fileURL
            let store = try await Task.detached { try ModuleDatabase(at: file) }.value
            return await Device(store, syncOn: syncOn, suite: suite)
        }
    }

    private func full() throws -> ModuleDatabase { try UserModulesFixture.settled(in: self, editableBook: false) }

    /// What the store has of a kind, for its copy in Set Aside to be held to.
    private func stamp(_ kind: ModuleType, in store: ModuleDatabase) throws -> ConversionInventory.Selection.Stamp {
        try store.read { try ConversionInventory.Selection.everything(of: kind).stamp(in: $0) }
    }

    private func setAside(_ store: ModuleDatabase) throws -> [String] {
        let folder = store.setAsidePlace
        guard fm.fileExists(atPath: folder.path) else { return [] }
        return try fm.contentsOfDirectory(atPath: folder.path).filter { !$0.hasPrefix(".") }.sorted()
    }

    private func assertKept(
        _ kind: ModuleType, as stamp: ConversionInventory.Selection.Stamp, by device: Device, libraryHeld: Bool? = nil,
        file: StaticString = #filePath, line: UInt = #line
    ) throws {
        let item = try XCTUnwrap(device.exceptions.items.first { $0.kind == kind && $0.whole == true }, "\(kind)", file: file, line: line)
        XCTAssertEqual(item.libraryHeld, libraryHeld, "\(kind)", file: file, line: line)
        let rows = device.store.setAsidePlace.appendingPathComponent("Not moved/\(kind.rawValue)/\(item.folder)/Rows.sqlite")
        XCTAssertTrue(try ConversionInventory.Selection.everything(of: kind).isKept(in: rows, as: stamp), "\(kind)", file: file, line: line)
    }

    /// Every file of the library but what a claim or a read may touch.
    private func libraryFiles(_ store: ModuleDatabase) async throws -> [String: Data] {
        let files = try await store.phone.library.installedModuleFiles()
        return try Dictionary(uniqueKeysWithValues: files.map { ($0.module.id, try Data(contentsOf: $0.fileURL)) })
    }

    private static let pictureFolders = ["ModuleMediaCache", "CommentaryMediaCache", "DictionaryMediaCache", "NoteMedia", "WritingMedia"]

    /// Every picture in the folders the store's kinds keep them in, by its path.
    private func pictures(in parent: URL) throws -> [String: Data] {
        var found: [String: Data] = [:]
        for name in Self.pictureFolders where fm.fileExists(atPath: parent.appendingPathComponent(name).path) {
            for path in try fm.subpathsOfDirectory(atPath: parent.appendingPathComponent(name).path) {
                let url = parent.appendingPathComponent(name).appendingPathComponent(path)
                if try url.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile == true {
                    found["\(name)/\(path)"] = try Data(contentsOf: url)
                }
            }
        }
        return found
    }

    /// The disk as a kill leaves it. Whatever the app goes on to do, it does
    /// elsewhere, until this puts back what there was.
    nonisolated private static func kill(_ store: ModuleDatabase) throws -> () throws -> Void {
        let folder = store.documentsURL, kept = folder.appendingPathExtension("killed")
        try FileManager.default.moveItem(at: folder, to: kept)
        return {
            if FileManager.default.fileExists(atPath: folder.path) { try FileManager.default.removeItem(at: folder) }
            try FileManager.default.moveItem(at: kept, to: folder)
        }
    }

    // MARK: Opening

    func testNothingOpensOverAnUnclaimedKind() async throws {
        for syncOn in [nil, source] {
            let device = await Device(try full(), syncOn: syncOn)
            let hasOpened = OSAllocatedUnfairLock(initialState: false), claims = OSAllocatedUnfairLock(initialState: 0)
            device.job.hook = { step in
                guard step == .beforeCommit else { return }
                claims.withLock { $0 += 1 }
                XCTAssertFalse(hasOpened.withLock { $0 })
            }
            await device.gate.pass()
            hasOpened.withLock { $0 = true }
            XCTAssertEqual(claims.withLock { $0 }, every.count)
            XCTAssertEqual(device.store.claimedKinds, every)
            XCTAssertTrue(device.store.isSyncClaimed)
            XCTAssertEqual(device.gate.state, .open)
            // Each is named in turn.
            let named = device.states.compactMap { state -> ModuleType? in
                if case .moving(let kind) = state { kind } else { nil }
            }
            XCTAssertEqual(Set(named), every)
            XCTAssertEqual(device.settled, 1)
        }
    }

    func testAnEmptyStoreOpensWithNothingSaid() async throws {
        for syncOn in [nil, source] {
            let device = await Device(try UserModulesFixture.empty(in: self), syncOn: syncOn)
            // Nor does it wait to be in front.
            device.inBackground = true
            // A claim is all it takes, and one look at the library for them all.
            let looks = OSAllocatedUnfairLock(initialState: 0)
            device.job.hook = { step in
                XCTAssertTrue([.listed, .beforeFlip, .beforeCommit].contains(step), "\(step)")
                if step == .listed { looks.withLock { $0 += 1 } }
            }
            // What makes a file editable looks again. It isn't due yet.
            await ModuleDatabase.$beforeNotesListing.withValue({ XCTFail("Looked for files to make editable") }) {
                await device.gate.pass()
            }
            XCTAssertEqual(looks.withLock { $0 }, 1)
            XCTAssertFalse(fm.fileExists(atPath: device.job.noteURL.path))
            XCTAssertFalse(fm.fileExists(atPath: device.store.setAsidePlace.path))
            XCTAssertEqual(device.states, [.opening, .open])
            XCTAssertEqual(device.settled, 0)
            XCTAssertEqual(device.store.claimedKinds, every)
            XCTAssertNil(LibraryExceptions.untold(device.suite.defaults))

            // Nor does one look that fails bring back the work of a full one.
            let blinking = await Device(try UserModulesFixture.empty(in: self), syncOn: syncOn)
            let blinked = OSAllocatedUnfairLock(initialState: false)
            blinking.job.hook = { step in
                XCTAssertTrue([.listed, .beforeFlip, .beforeCommit].contains(step), "\(step)")
                guard step == .listed, !blinked.withLock({ $0 }) else { return }
                blinked.withLock { $0 = true }
                throw POSIXError(.EIO)
            }
            await blinking.gate.pass()
            XCTAssertTrue(blinked.withLock { $0 })
            XCTAssertEqual(blinking.gate.state, .open)
            XCTAssertEqual(blinking.store.claimedKinds, every)
            XCTAssertFalse(fm.fileExists(atPath: blinking.job.noteURL.path))

            // A claim that can't be made stops no one with nothing to lose.
            let failing = await Device(try UserModulesFixture.empty(in: self), syncOn: syncOn)
            failing.job.hook = { if $0 == .beforeCommit { throw POSIXError(.ENOSPC) } }
            await failing.gate.pass()
            XCTAssertEqual(failing.states, [.opening, .open])
            XCTAssertEqual(failing.store.claimedKinds, [])
        }
    }

    /// With nothing left of it in the store, what the store had half moved
    /// isn't the library's own.
    func testAnEmptiedKindIsNotClaimedWithItsStage() async throws {
        let store = try full()
        let device = await Device(store)
        device.job.kinds = [.notes]
        device.job.hook = { if $0 == .personalStaged { throw Killed() } }
        _ = await device.gate.start()
        let staged = try await store.phone.library.verseNotes()
        XCTAssertFalse(staged.isEmpty)
        try store.write { db in
            try db.execute(sql: """
                DELETE FROM note_entries; DELETE FROM modules WHERE type = 'notes';
                DELETE FROM personal_sync_ledger WHERE kind = 'note';
                DELETE FROM sync_file_records; DELETE FROM sync_pending_manifest_changes
                """)
            XCTAssertTrue(try ConversionInventory.isEmpty(.notes, in: db))
        }
        let next = try await device.relaunched()
        next.job.kinds = [.notes]
        await next.gate.pass()
        XCTAssertTrue(next.store.isClaimed(.notes))
        let left = try await next.store.phone.library.verseNotes()
        XCTAssertEqual(left.map(\.id), [])
    }

    /// Nor are the pictures of a stage, with only the note to say so.
    func testAnEmptiedKindIsNotClaimedWithTheNoteOfItsStage() async throws {
        let store = try full()
        let device = await Device(store)
        device.job.kinds = [.notes]
        device.job.hook = { if $0 == .personalStaged { throw Killed() } }
        _ = await device.gate.start()
        let library = store.phone.library, media = library.rootURL.appendingPathComponent("Media")
        func placed() throws -> [String] {
            try fm.subpathsOfDirectory(atPath: media.path).filter { $0.hasSuffix(".png") }
        }
        XCTAssertFalse(try placed().isEmpty)
        try await PictureSparingFileManager.$spared.withValue(media) {
            _ = try await store.phone.conversionLibrary.erasePersonalData(
                kinds: [.notes], includingLedger: true, keepingModules: false
            )
        }
        try await library.clearPendingErasure(library.pendingErasure())
        XCTAssertFalse(try placed().isEmpty)
        XCTAssertFalse(try PersonalConversion(database: store, library: library).hasPersonalRows(.notes))
        try store.write { db in
            try db.execute(sql: """
                DELETE FROM note_entries; DELETE FROM modules WHERE type = 'notes';
                DELETE FROM personal_sync_ledger WHERE kind = 'note';
                DELETE FROM sync_file_records; DELETE FROM sync_pending_manifest_changes
                """)
            XCTAssertTrue(try ConversionInventory.isEmpty(.notes, in: db))
        }
        let next = try await device.relaunched()
        next.job.kinds = [.notes]
        await next.gate.pass()
        XCTAssertTrue(next.store.isClaimed(.notes))
        XCTAssertEqual(try placed(), [])
    }

    // MARK: What the log says

    /// The line at the opening, without how long it took.
    private func opening(_ device: Device, file: StaticString = #filePath, line: UInt = #line) throws -> String {
        let said = try XCTUnwrap(device.lines.first, file: file, line: line)
        return try XCTUnwrap(said.wholeMatch(of: /LIBRARY MOVE gate wait ms=\d+ (.*)/), said, file: file, line: line).1.description
    }

    func testTheOpeningSaysWhatIsUnclaimed() async throws {
        let moved = await Device(try full())
        await moved.gate.pass()
        XCTAssertEqual(try opening(moved), "stopped=false unclaimed=none sync=claimed")
        // Nor does one with nothing left to do go without it.
        let again = try await moved.relaunched()
        await again.gate.pass()
        XCTAssertEqual(try opening(again), "stopped=false unclaimed=none sync=claimed")

        // Nothing to lose, so it opens without the claims.
        let failing = await Device(try UserModulesFixture.empty(in: self))
        failing.job.hook = { if $0 == .beforeCommit { throw POSIXError(.ENOSPC) } }
        await failing.gate.pass()
        XCTAssertEqual(failing.store.claimedKinds, [])
        XCTAssertEqual(try opening(failing), "stopped=false unclaimed="
            + "book,commentary,devotional,dictionary,highlights,notes,plan,quiz,translation sync=unclaimed")

        // Set aside, then with one claim that still can't be made.
        for refuses in [false, true] {
            let device = await Device(try full())
            device.job.hook = { if $0 == .personalStaged { throw Killed() } }
            let state = await device.gate.start()
            guard case .stopped = state else { return XCTFail("\(state)") }
            XCTAssertEqual(device.lines, [])
            let store = device.store
            device.job.hook = { step in
                if refuses, step == .beforeCommit, store.claimedKinds.count == 8 { throw POSIXError(.ENOSPC) }
            }
            device.gate.openWithout()
            let end = await next(device.gate)
            XCTAssertEqual(end, .open)
            let left = every.subtracting(store.claimedKinds).map(\.rawValue)
            XCTAssertEqual(left.count, refuses ? 1 : 0)
            XCTAssertEqual(try opening(device), "stopped=true unclaimed=\(left.first ?? "none") sync=\(refuses ? "unclaimed" : "claimed")")
        }
    }

    /// The old store is there until the next launch. What the screens list,
    /// open, take in, remove and save goes by the library alone, though every
    /// kind still has rows under other names.
    func testNothingAPersonDoesReadsAMovedStore() async throws {
        let device = await Device(try full())
        await device.gate.pass()
        let store = device.store, manager = device.manager
        XCTAssertEqual(store.claimedKinds, every)
        XCTAssertTrue(store.isSyncClaimed)
        XCTAssertFalse(store.isRetired)
        let files = try moduleFiles()
        let user = await Task.detached { store.userDatabase }.value
        await store.refreshNotesList()
        await store.refreshWritingList()

        let said = OSAllocatedUnfairLock(initialState: [String]())
        let names = try await Task.detached {
            let names = try store.read { try String.fetchAll($0, sql: "SELECT name FROM sqlite_master WHERE type = 'table'") }
            try store.writeWithoutTransaction { db in db.trace { event in said.withLock { $0.append("\(event)") } } }
            return names
        }.value
        let old = names.filter { $0 != "library_claims" && !$0.hasPrefix("sync_") && !$0.hasPrefix("sqlite_") }
        XCTAssertTrue(old.contains("modules") && old.contains("note_entries") && old.contains("highlight_sets"))
        /// The statements since it was last asked that name one.
        func reads() throws -> [String] {
            let statements = said.withLock { said in defer { said = [] }; return said }
            return try statements.filter { try $0.firstMatch(of: Regex("\\b(?:\(old.joined(separator: "|")))\\b")) != nil }
        }

        func look() async throws {
            let modules = try await Task.detached {
                let registry = store.registry
                let modules = try registry.getAllModules()
                _ = try ModuleType.allCases.map { try registry.getAllModules(type: $0) }
                _ = try registry.allIDs()
                for id in modules.map(\.id) + ["missing"] { _ = try (registry.contains(id: id), registry.getModule(id: id)) }
                _ = try (store.plans.getAllPlans(), store.quizzes.getAllQuizModules(), store.books.getBookModules())
                _ = try (store.commentaries.getAllCommentaryBooks(), TranslationDatabase(userDb: store).getAllTranslations())
                _ = try (store.moduleIDs(otherThan: .book), manager.translationImportLibrary())
                for module in modules { _ = ModuleInfo.read(DisplayModule(from: module), storage: nil, database: store) }
                _ = ModuleSearch(database: store).getSearchableModules()
                return modules
            }.value
            XCTAssertFalse(modules.isEmpty)
            _ = await ModuleManagerView.readLibrary(database: store)
            _ = await SettingsView.libraryModuleCount(database: store)
            _ = try await HighlightStore(database: store).listing()
            _ = try await WritingStore(database: store, manager: manager).modules()
            _ = try await NotesStore(database: store, manager: manager).all(moduleId: "notes")
            for id in modules.map(\.id) { _ = manager.existingModuleName(id: id) }
            _ = try await ModuleSearch(database: store).searchByKind(query: "light")
        }
        try await look()
        XCTAssertEqual(try reads(), [], "Listing")

        for kind in LibraryConversion.order {
            let (id, file) = try XCTUnwrap(files[kind])
            try await manager.takeIn(file, id: id, type: kind)
            XCTAssertEqual(try reads(), [], "Taking in \(kind)")
            let landed = try await isInLibrary(id, kind, store)
            XCTAssertTrue(landed, "\(kind)")
            if kind == .plan {
                // `ModuleDeletion` takes one from the app's own store.
                try await ReadingPlanLibrary.delete(planId: id, database: store)
            } else {
                try await ModuleDeletion(type: kind, moduleID: id, name: id, since: store.personalWrites.count)
                    .perform(in: store, settings: user, defaults: device.suite.defaults, removed: { _ in })
            }
            XCTAssertEqual(try reads(), [], "Removing \(kind)")
        }

        let notes = NotesStore(database: store, manager: manager), scope = NotesScope(moduleId: "notes", book: 1, chapter: 3)
        _ = try await notes.saveChapter([.verse(3, content: "Saved")], base: [], in: scope)
        _ = try await notes.chapter(scope)
        let writing = WritingStore(database: store, manager: manager)
        _ = try await writing.saveNew(Devotional(meta: DevotionalMeta(id: "walk", title: "A walk"), markdownContent: "Out early."),
                                      moduleId: WritingCollection.id)
        try await writing.delete(id: "walk", moduleId: WritingCollection.id)
        let highlights = HighlightStore(database: store)
        let set = try await highlights.makeSet(name: "Marks", description: nil, translationId: "DEMO")
        try await highlights.writeLibrary(.add(HighlightEntry(setId: set.id, ref: 1_001_001, sc: 0, ec: 3)))
        try await highlights.deleteSet(id: set.id)
        XCTAssertEqual(try reads(), [], "Saving")
        try await look()
        XCTAssertEqual(try reads(), [], "Listing again")

        // It would have been heard.
        _ = try await Task.detached { try store.registry.oldModules(excluding: []) }.value
        XCTAssertEqual(try reads().count, 1)
    }

    /// Nothing at launch opens the old store again, to write to its own
    /// indexes or only to read. This process launched the app, whose store no
    /// test opens.
    func testTheLaunchOpensTheOldStoreOnceToWrite() async throws {
        await until("the app is open") { LibraryOpening.isOpen }
        try await Task.sleep(for: .seconds(2))
        XCTAssertEqual(ModuleDatabase.opens(of: ModuleDatabase.shared.fileURL), [false])
    }

    // MARK: A kind left unclaimed

    func testAFullStoreWhoseClaimsAllFailStopsAtTheScreen() async throws {
        for syncOn in [nil, source] {
            let device = await Device(try full(), syncOn: syncOn)
            device.job.hook = { if $0 == .beforeCommit { throw POSIXError(.ENOSPC) } }
            let state = await device.gate.start()
            guard case .stopped(let stop) = state else { return XCTFail("\(state)") }
            XCTAssertEqual(Set(stop.kinds), every)
            XCTAssertFalse(device.states.contains(.open))
            XCTAssertEqual(device.store.claimedKinds, [])
        }
    }

    /// Which is why nothing need read the old store for one. A test's host
    /// opens with its kinds unclaimed too, whatever its own store has.
    func testAKindLeftUnclaimedHasNothingInTheOldStore() async throws {
        // Every claim refused, then only the last.
        for (isFull, made) in [(false, 0), (false, 8), (true, 0), (true, 8)] {
            let label = "full=\(isFull) made=\(made)"
            let device = await Device(isFull ? try full() : try UserModulesFixture.empty(in: self)), store = device.store
            device.job.hook = { if $0 == .beforeCommit, store.claimedKinds.count == made { throw POSIXError(.ENOSPC) } }
            var state = await device.gate.start()
            if case .stopped = state {
                XCTAssertTrue(isFull, label)
                device.gate.openWithout()
                state = await next(device.gate)
            }
            XCTAssertEqual(state, .open, label)
            let left = every.subtracting(store.claimedKinds)
            XCTAssertEqual(left.count, every.count - made, label)
            for kind in left {
                XCTAssertTrue(try store.read { try ConversionInventory.isEmpty(kind, in: $0) }, "\(label) \(kind)")
            }
        }
    }

    func testAKindLeftUnclaimedTakesNothingUntilItsClaim() async throws {
        let modules = try moduleFiles()
        XCTAssertEqual(Set(modules.keys), every)
        for kind in LibraryConversion.order {
            let (id, file) = try XCTUnwrap(modules[kind])
            let device = try await opened(leaving: kind), store = device.store
            let user = await Task.detached { store.userDatabase }.value
            func remove(_ removed: (String) async -> Void) async throws {
                try await ModuleDeletion(type: kind, moduleID: id, name: id, since: store.personalWrites.count)
                    .perform(in: store, settings: user, defaults: device.suite.defaults, removed: removed)
            }
            func assertRefused(_ what: String, _ work: () async throws -> Void) async throws {
                let before = try contents(of: store)
                let said = await hearing {
                    do {
                        try await work()
                        XCTFail("\(what) went on: \(kind)")
                    } catch { XCTAssertEqual(error as? ModuleDatabase.KindNotReady, .init(kind: kind), "\(what): \(error)") }
                }
                XCTAssertEqual(said, [], "\(what) \(kind)")
                XCTAssertEqual(try contents(of: store), before, "\(what) \(kind)")
                XCTAssertEqual(store.personalWrites.insideCount, 0, "\(what) \(kind)")
            }
            device.manager.beforeInstall = { XCTFail("Began to take in \(kind)") }
            try await assertRefused("Import") { try await device.manager.takeIn(file, id: id, type: kind) }
            try await assertRefused("Removal") { try await remove { XCTFail("Recorded a removal of \($0)") } }
            // As after a tap, where the library can have some already.
            if !personal.contains(kind) {
                try await install(file, id: id, in: store)
                try await assertRefused("Import over") { try await device.manager.takeIn(file, id: id, type: kind) }
                try await assertRefused("Removal from the library") { try await remove { XCTFail("Recorded a removal of \($0)") } }
                try await store.phone.conversionLibrary.remove(moduleID: id)
            }

            // Neither was left open: its claim can be made.
            device.job.hook = { _ in }
            try await device.job.recoverClaims(source: nil, orEmpty: true)
            XCTAssertTrue(store.isClaimed(kind), "\(kind)")
            device.manager.beforeInstall = nil
            let rows = try contents(of: store).rows
            try await device.manager.takeIn(file, id: id, type: kind)
            let landed = try await isInLibrary(id, kind, store)
            XCTAssertTrue(landed, "\(kind)")
            XCTAssertEqual(try contents(of: store).rows, rows, "\(kind)")
        }
    }

    /// A module of `source`'s JSON, or an empty database, with `change` made to
    /// it, as the file it is shared as.
    private func file(_ id: String, source: String? = nil, _ change: (Database) throws -> Void) throws -> Data {
        let folder = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try fm.createDirectory(at: folder, withIntermediateDirectories: false)
        defer { try? fm.removeItem(at: folder) }
        let archive = folder.appendingPathComponent("\(id).lamp"), database = folder.appendingPathComponent("\(id).sqlite")
        if let source {
            _ = try LampModuleCompiler().compile(data: Data(source.utf8), sourceFilename: "\(id).json", destinationURL: archive)
            try LampZlib.decompress(fileAt: archive, to: database)
            try fm.removeItem(at: archive)
        }
        let queue = try DatabaseQueue(path: database.path)
        try queue.write(change)
        try queue.close()
        try LampZlib.compress(fileAt: database, to: archive)
        return try Data(contentsOf: archive)
    }

    private func book(_ id: String) -> String {
        #"""
        {"meta": {"schemaVersion": "1.0", "id": "\#(id)", "type": "book", "title": "Study", "language": "en"},
         "sections": [{"id": "one", "type": "chapter", "title": "One",
           "content": [{"type": "paragraph", "content": {"text": "T."}}]}],
         "media": [{"id": "map", "type": "image", "filename": "map.png", "mimeType": "image/png"}]}
        """#
    }

    /// The import asks for the claim of the kind it reads a file as, and core
    /// writes the kind that it does. The file here is one to the first and
    /// `other`, unclaimed, to the second. `folders` may stay, empty.
    private func assertRefused(
        _ file: Data, id: String, as kind: ModuleType, orAs other: ModuleType, on device: Device, saying: String,
        folders: [String] = [], line: UInt = #line
    ) async throws {
        let store = device.store, library = store.phone.library
        func held() async throws -> [String] {
            let modules = try await library.checkedModuleFiles()
            var all = try modules.map { "\($0.module) \(LibrarySyncPass.digest(try Data(contentsOf: $0.fileURL)))" }
            all += try await library.highlightSets().map { "\($0)" }
            all += try await library.verseNotes().map { "\($0)" }
            all += try await library.editableModules().map { "\($0)" }
            return all
        }
        XCTAssertTrue(store.isClaimed(kind), line: line)
        XCTAssertFalse(store.isClaimed(other), line: line)
        let before = try contents(of: store), had = try await held()
        XCTAssertFalse(had.isEmpty, line: line)
        let heard = await hearing {
            do {
                try await device.manager.takeIn(file, id: id, type: kind)
                XCTFail("It went in", line: line)
            } catch { XCTAssertEqual(error.localizedDescription, saying, line: line) }
        }
        XCTAssertEqual(heard, [], line: line)
        let after = try contents(of: store)
        XCTAssertEqual(after.files.filter { !folders.contains($0) }, before.files, line: line)
        XCTAssertEqual(after.rows, before.rows, line: line)
        let has = try await held()
        XCTAssertEqual(has, had, line: line)
        XCTAssertEqual(store.personalWrites.insideCount, 0, line: line)
    }

    func testABookThatCoreReadsAsACommentaryIsRefused() async throws {
        let device = try await opened(leaving: .commentary), picture = Data("a map".utf8)
        try await device.manager.takeIn(file("kept", source: book("kept")) { _ in }, id: "kept", type: .book)
        let study = try file("study", source: book("study")) { db in
            try db.execute(sql: """
                DROP TABLE module_format;
                CREATE TABLE series_meta (id TEXT, name TEXT, abbreviation TEXT);
                INSERT INTO series_meta VALUES ('study', 'Study', 'S');
                CREATE TABLE module_media (path TEXT NOT NULL PRIMARY KEY, size INTEGER NOT NULL,
                    sha256 TEXT NOT NULL, bytes BLOB NOT NULL);
                """)
            let sha = SHA256.hash(data: picture).map { String(format: "%02x", $0) }.joined()
            try db.execute(sql: "INSERT INTO module_media VALUES ('map.png', ?, ?, ?)", arguments: [picture.count, sha, picture])
        }
        let folders = ModuleMediaStorage(database: device.store).bookFolders(for: "study")
        let placed = OSAllocatedUnfairLock(initialState: false)
        try await ModuleSyncManager.$afterPlacingMedia.withValue({
            placed.withLock { $0 = LampBookMediaFiles.url(for: "map.png", in: folders) != nil }
        }) {
            try await assertRefused(
                study, id: "study", as: .book, orAs: .commentary, on: device,
                saying: "Import failed: study.lamp isn't a module Lamp Bible can read: it could be a Book module or a Commentary module.",
                folders: ["ModuleMediaCache", "ModuleMediaCache/study"]
            )
        }
        XCTAssertTrue(placed.withLock { $0 })
        XCTAssertNil(LampBookMediaFiles.url(for: "map.png", in: folders))
    }

    func testHighlightsThatCoreReadsAsNotesAreRefused() async throws {
        let device = try await opened(leaving: .notes)
        try await device.store.phone.library.saveHighlightSet(
            .init(id: "kept", name: "Kept", description: nil, translationID: "BSBs")
        )
        let marks = try file("marks") { db in
            try db.execute(sql: """
                CREATE TABLE module_meta (id TEXT, name TEXT);
                INSERT INTO module_meta VALUES ('marks', 'Marks');
                CREATE TABLE highlight_sets (id TEXT PRIMARY KEY, module_id TEXT, name TEXT, description TEXT,
                    translation_id TEXT, created INTEGER, last_modified INTEGER);
                INSERT INTO highlight_sets VALUES ('set', 'marks', 'Marks', NULL, 'BSBs', 1700000000, 1700000000);
                CREATE TABLE highlights (id INTEGER PRIMARY KEY, set_id TEXT, ref INTEGER, sc INTEGER, ec INTEGER,
                    style INTEGER, color TEXT);
                INSERT INTO highlights VALUES (1, 'set', 1001001, 0, 5, 0, '#FFCC00');
                CREATE VIEW note_entries AS SELECT 'marks:1001001' AS id, 'marks' AS module_id, 1001001 AS verse_id,
                    1 AS book, 1 AS chapter, 1 AS verse, 'Note' AS title, 'Daybreak' AS content,
                    NULL AS verse_refs_json, 1700000000 AS last_modified, NULL AS footnotes_json;
                """)
        }
        try await assertRefused(
            marks, id: "marks", as: .highlights, orAs: .notes, on: device,
            saying: "Import failed: marks.lamp isn't a module Lamp Bible can read: it could be a Highlights module or a Notes module."
        )
    }

    func testAPlanInTheAppsOwnUnclaimedStoreIsNotRemoved() async throws {
        let store = ModuleDatabase.shared
        XCTAssertFalse(store.claimedKinds.contains(.plan))
        let user = UserDatabase.shared, id = "unready-\(UUID().uuidString)"
        try user.updateSettings { $0.addPlan(id) }
        defer { try? user.updateSettings { $0.removePlan(id) } }
        do {
            try await ReadingPlanLibrary.delete(planId: id)
            XCTFail("Went on")
        } catch { XCTAssertEqual(error as? ModuleDatabase.KindNotReady, .init(kind: .plan), "\(error)") }
        XCTAssertTrue(user.getSettings().isPlanSelected(id))
    }

    func testWhatARefusalSays() {
        let names = [
            "quizzes", "reading plans", "dictionaries", "books", "commentaries", "translations", "highlights", "notes", "writing"
        ]
        XCTAssertEqual(LibraryConversion.order.map { ModuleDatabase.KindNotReady(kind: $0).localizedDescription }, names.map {
            "Lamp hasn’t finished setting up your \($0). Close Lamp and open it again."
        })
    }

    /// Module Manager lists nothing of such a kind, and says so.
    func testTheModuleListNamesTheKindsLeftOut() async throws {
        let device = try await opened(leaving: .book), store = device.store
        let left = await ModuleManagerView.readLibrary(database: store).notice
        XCTAssertEqual(left, "Lamp hasn’t finished setting up your books. Close Lamp and open it again.")
        device.job.hook = { _ in }
        try await device.job.recoverClaims(source: nil, orEmpty: true)
        let after = await ModuleManagerView.readLibrary(database: store).notice
        XCTAssertNil(after)
        let none = try await ModuleManagerView.readLibrary(database: UserModulesFixture.empty(in: self)).notice
        let things = ["notes", "writing", "highlights", "quizzes", "reading plans", "dictionaries", "books", "commentaries",
                      "translations"].formatted(.list(type: .and))
        XCTAssertEqual(none, "Lamp hasn’t finished setting up your \(things). Close Lamp and open it again.")
    }

    /// `beginEdit` in the store asks for the claim, where the conversion's
    /// gate doesn't. Each way a module is put in or taken out asks it.
    func testEveryImportAndDeletionAsksTheStoreFirst() throws {
        let app = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("Lamp Bible")
        let files = try XCTUnwrap(fm.enumerator(at: app, includingPropertiesForKeys: nil)).compactMap { $0 as? URL }
        let asking = try files.filter { $0.pathExtension == "swift" }.filter {
            try String(contentsOf: $0, encoding: .utf8).contains(/conversionGate\s*\??\s*\.\s*(begin|end)Edit\b/)
        }
        XCTAssertEqual(asking.map(\.lastPathComponent), ["ModuleDatabase.swift"])

        for (file, name) in [
            ("Data/ModuleSyncManager.swift", "importModule(\n        fromDatabaseAt"), ("Data/ModuleSyncManager.swift", "importLamp("),
            ("Data/ReadingPlanLibrary.swift", "delete("), ("View/ModuleManagerView.swift", "perform(\n"),
        ] {
            let parts = try String(contentsOf: app.appendingPathComponent(file), encoding: .utf8).components(separatedBy: "func " + name)
            XCTAssertEqual(parts.count, 2, "\(file) has one \(name)")
            let body = try XCTUnwrap(parts.last?.components(separatedBy: "\n    }\n").first)
            XCTAssertTrue(body.contains(/\n        try database\.beginEdit\((.+)\)\n        defer \{ database\.endEdit\(\1\) \}\n/), "\(file) \(name)")
        }
    }

    /// An empty store opened with only `kind` unclaimed.
    private func opened(leaving kind: ModuleType) async throws -> Device {
        let device = await Device(try UserModulesFixture.empty(in: self)), store = device.store
        device.job.kinds = LibraryConversion.order.filter { $0 != kind } + [kind]
        device.job.hook = { if $0 == .beforeCommit, store.claimedKinds.count == 8 { throw POSIXError(.ENOSPC) } }
        await device.gate.pass()
        XCTAssertEqual(device.gate.state, .open)
        XCTAssertEqual(every.subtracting(store.claimedKinds), [kind])
        return device
    }

    /// One module of each kind, as the file it is shared as.
    private func moduleFiles() throws -> [ModuleType: (id: String, file: Data)] {
        var files: [ModuleType: (id: String, file: Data)] = [:]
        _ = try UserModulesFixture.settled(in: self, editableBook: false) {
            files[$0.kind] = ($0.moduleID, try Data(contentsOf: $0.outputURL))
        }
        let (store, _) = try UserModulesFixture.personal(in: self)
        for (kind, id) in [(ModuleType.notes, "group"), (.devotional, "journal"), (.highlights, "verbs")] {
            var shelf = ModuleShelf(manager: .forPass(in: store), moduleID: id, moduleType: kind)
            try shelf.publish()
            files[kind] = (id, try XCTUnwrap(shelf.file))
        }
        return files
    }

    private struct Contents: Equatable {
        let files: [String]
        let rows: [String: Int]
    }

    /// The name of every file a device keeps, and how much each table of its old store has.
    private func contents(of store: ModuleDatabase) throws -> Contents {
        let files = try fm.subpathsOfDirectory(atPath: store.documentsURL.path).filter { !$0.hasSuffix("-wal") && !$0.hasSuffix("-shm") }
        let rows = try store.read { db in
            let tables = try String.fetchAll(db, sql: "SELECT name FROM sqlite_master WHERE type = 'table'")
            return try Dictionary(uniqueKeysWithValues: tables.map {
                ($0, try Int.fetchOne(db, sql: "SELECT COUNT(*) FROM \($0.quotedDatabaseIdentifier)") ?? 0)
            })
        }
        return Contents(files: files.sorted(), rows: rows)
    }

    private func install(_ file: Data, id: String, in store: ModuleDatabase) async throws {
        let url = fm.temporaryDirectory.appendingPathComponent("\(UUID().uuidString)/\(id).lamp")
        try fm.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: false)
        defer { try? fm.removeItem(at: url.deletingLastPathComponent()) }
        try file.write(to: url)
        try await store.phone.conversionLibrary.installReporting(from: url)
    }

    private func isInLibrary(_ id: String, _ kind: ModuleType, _ store: ModuleDatabase) async throws -> Bool {
        let library = store.phone.library
        if kind == .highlights { return try await library.highlightSets().contains { $0.moduleID == id } }
        if personal.contains(kind) { return try await library.editableModules().contains { $0.id == id && $0.kind == kind } }
        return try await library.checkedModuleFiles().contains { $0.module.id == id && $0.module.kind == kind }
    }

    // MARK: Pictures left in the older folder

    /// A store whose writing has its pictures in an older version's folder.
    private func leftBehind() throws -> (store: ModuleDatabase, old: URL) {
        let store = try full(), old = store.documentsURL.appendingPathComponent("DevotionalMedia")
        let image = try UserModulesFixture.picture(in: store, path: LampSyncFolderLayout.devotionalMediaPath(
            moduleID: WritingCollection.id, devotionalID: "walk", filename: "map.png"
        ))
        _ = try store.saveNewDevotionalEntry(DevotionalEntry(from: Devotional(
            meta: DevotionalMeta(id: "walk", title: "A walk"), media: [image], markdownContent: "![Map](media/map)"
        ), moduleId: WritingCollection.id))
        try fm.moveItem(at: store.documentsURL.appendingPathComponent("WritingMedia"), to: old)
        addTeardownBlock { try? FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: old.path) }
        return (store, old)
    }

    private func allow(_ permissions: Int, at folder: URL) throws {
        try fm.setAttributes([.posixPermissions: permissions], ofItemAtPath: folder.path)
    }

    /// The store can't say it failed to take them along as it opened.
    func testAWritingWaitsForPicturesItsStoreCouldNotTakeAlong() async throws {
        for syncOn in [nil, source] {
            let (store, old) = try leftBehind()
            let picture = store.phone.library.rootURL.appendingPathComponent("Media/Devotionals/walk/map.png")
            try allow(0, at: old)
            let device = await Device(try await Task.detached { try ModuleDatabase(at: store.fileURL) }.value, syncOn: syncOn)
            let state = await device.gate.start()
            guard case .stopped(let stop) = state else { return XCTFail("\(state)") }
            XCTAssertEqual(stop.kinds, [.devotional])
            XCTAssertFalse(device.store.isClaimed(.devotional))
            XCTAssertEqual(try device.exceptions.items.filter { $0.kind == .devotional }.map(\.name), [])

            try allow(0o755, at: old)
            // One no writing names comes along, and one whose name is taken
            // stays. Neither holds anything up.
            try Data("loose".utf8).write(to: old.appendingPathComponent("writing/loose.png"))
            let taken = old.appendingPathComponent("taken")
            try Data("taken".utf8).write(to: taken)
            let documents = store.documentsURL.appendingPathComponent("WritingMedia")
            try fm.createDirectory(at: documents.appendingPathComponent("taken"), withIntermediateDirectories: true)
            device.gate.tryAgain()
            let end = await next(device.gate)
            XCTAssertEqual(end, .open)
            XCTAssertTrue(device.store.isClaimed(.devotional))
            XCTAssertFalse(try device.exceptions.items.contains { $0.name == "A walk" })
            XCTAssertTrue(fm.fileExists(atPath: picture.path))
            XCTAssertEqual(try Data(contentsOf: documents.appendingPathComponent("writing/loose.png")), Data("loose".utf8))
            XCTAssertEqual(try Data(contentsOf: taken), Data("taken".utf8))
        }
    }

    /// If they never can be, the tap still opens the app. The whole store
    /// goes, with the older folder.
    func testOpenWithoutKeepsPicturesThatCannotBeTakenAlong() async throws {
        for syncOn in [nil, source] {
            let (store, old) = try leftBehind()
            // Read, but not taken out.
            try allow(0o555, at: old)
            let device = await Device(try await Task.detached { try ModuleDatabase(at: store.fileURL) }.value, syncOn: syncOn)
            let state = await device.gate.start()
            guard case .stopped = state else { return XCTFail("\(state)") }
            device.gate.openWithout()
            let end = await next(device.gate)
            XCTAssertEqual(end, .open)
            let folder = try XCTUnwrap(try setAside(store).first { $0.hasPrefix(store.setAsideName) })
            let copy = store.setAsidePlace.appendingPathComponent(folder).appendingPathComponent(old.lastPathComponent)
            XCTAssertEqual(try fm.subpathsOfDirectory(atPath: copy.path).sorted(), try fm.subpathsOfDirectory(atPath: old.path).sorted())
            XCTAssertTrue(try fm.subpathsOfDirectory(atPath: copy.path).contains { $0.hasSuffix("/map.png") })
            XCTAssertTrue(device.store.isClaimed(.devotional))
            try allow(0o755, at: copy)
        }
    }

    func testAMovedDeviceAsksNothing() async throws {
        let device = await Device(try full())
        await device.gate.pass()
        XCTAssertTrue(device.store.isSyncClaimed)
        let next = try await device.relaunched()
        next.job.isSyncOff = { XCTFail("Read the settings"); return true }
        await next.gate.pass()
        XCTAssertEqual(next.states, [.opening, .open])
        XCTAssertEqual(next.settled, 0)
    }

    func testAProviderWithNoAddressStillMovesWhatIsTheirs() async throws {
        let device = await Device(try full(), syncOn: source)
        device.checks.moveSource.withLock { $0 = nil }
        await device.gate.pass()
        XCTAssertEqual(device.store.claimedKinds, every)
    }

    // MARK: Stopping

    func testAStopAtEachStepEndsMovedOrAtTheScreen() async throws {
        let steps = OSAllocatedUnfairLock(initialState: [String]())
        let name: @Sendable (Step) -> String = { String(String(describing: $0).prefix { $0 != "(" }) }
        let first = await Device(try full())
        first.job.hook = { [name] step in steps.withLock { if !$0.contains(name(step)) { $0.append(name(step)) } } }
        await first.gate.pass()
        let all = steps.withLock { $0 }
        XCTAssertGreaterThan(all.count, 12, "\(all)")
        struct Left { weak var store: ModuleDatabase? }
        var left: [Left] = []
        defer { XCTAssertEqual(left.filter { $0.store != nil }.count, 0, "A store kept open") }
        for (step, syncOn) in all.flatMap({ [($0, nil), ($0, source)] }) as [(String, String?)] {
            let store = try full()
            left.append(.init(store: store))
            let notes = try stamp(.notes, in: store)
            let device = await Device(store, syncOn: syncOn)
            let stopped = OSAllocatedUnfairLock(initialState: false)
            device.job.hook = { [name] in
                guard name($0) == step, !stopped.withLock({ $0 }) else { return }
                stopped.withLock { $0 = true }
                throw Killed()
            }
            let state = await device.gate.start()
            // After its claim a kind has moved, whatever stops then.
            if case .stopped(let stop) = state {
                XCTAssertEqual(stop.reason, .other, step)
                XCTAssertEqual(Set(stop.kinds), every.subtracting(store.claimedKinds), step)
            } else { XCTAssertTrue(["committed", "notified"].contains(step), step) }
            XCTAssertTrue(stopped.withLock { $0 }, step)
            let next = try await device.relaunched(syncOn: syncOn)
            let end = await next.gate.start()
            XCTAssertEqual(end, .open, step)
            XCTAssertEqual(next.store.claimedKinds, every, step)
            XCTAssertTrue(next.store.isSyncClaimed, step)
            XCTAssertEqual(try next.exceptions.items.filter { $0.whole == true }.map(\.name), [], step)
            XCTAssertNil(try next.exceptions.store, step)
            XCTAssertGreaterThan(notes.counts["note_entries"] ?? 0, 0)
            let moved = try await next.store.phone.library.verseNotes()
            XCTAssertFalse(moved.isEmpty, step)
            // Each file is still listed for a pass to copy before it replaces it.
            let kept = try await libraryFiles(next.store)
            XCTAssertFalse(kept.isEmpty, step)
            let listed = try every.flatMap { try next.exceptions.standIns(of: $0) }
            XCTAssertEqual(Set(listed.map(\.id)), Set(kept.keys), step)
            for file in listed {
                XCTAssertEqual(file.digest, try LampSyncContentRevision.digest(for: XCTUnwrap(kept[file.id])), "\(step) \(file.path)")
            }
        }
    }

    func testLowSpaceStopsUntilThereIsRoom() async throws {
        let device = await Device(try full())
        let free = OSAllocatedUnfairLock(initialState: Int64(1 << 20))
        device.job.availableBytes = { _ in free.withLock { $0 } }
        device.job.kinds = LibraryConversionPreflight.kinds
        let start = await device.gate.start()
        guard case .stopped(let stop) = start, case .lowSpace(let needed?) = stop.reason else { return XCTFail("\(device.gate.state)") }
        XCTAssertEqual(Set(stop.kinds), Set(LibraryConversionPreflight.kinds))
        XCTAssertTrue(stop.sentence.contains(needed.formatted(.byteCount(style: .file))), stop.sentence)
        XCTAssertEqual(device.store.claimedKinds, [])

        // Its rest isn't over, and nothing but the person cuts it short.
        func comeBack() async -> Bool {
            let before = device.states.count
            device.gate.cameToForeground()
            await Task.yield()
            return device.states.count > before
        }
        let early = await comeBack()
        XCTAssertFalse(early)
        let now = ContinuousClock.now + .seconds(4000)
        device.job.clock = { now }
        device.gate.cameToForeground()
        let again = await next(device.gate)
        XCTAssertEqual(again, .stopped(stop))
        XCTAssertEqual(try setAside(device.store), [])
        XCTAssertNil(try device.exceptions.store)

        // What it says is needed is enough, and a tap waits for no rest.
        free.withLock { $0 = needed }
        let resting = await comeBack()
        XCTAssertFalse(resting)
        device.gate.tryAgain()
        let end = await next(device.gate)
        XCTAssertEqual(end, .open)
        XCTAssertEqual(device.store.claimedKinds, Set(LibraryConversionPreflight.kinds))
        XCTAssertEqual(try device.exceptions.items.map(\.name), [])
    }

    /// The state it ends in after leaving the one it is in.
    private func next(_ gate: LibraryLaunchGate) async -> LibraryLaunchGate.State {
        guard gate.state != .open else { return .open }
        return await gate.settledState(leaving: true)
    }

    func testSomethingPassingIsWaitedFor() async throws {
        let device = await Device(try full())
        try device.store.conversionGate.beginEdit(.notes)
        let opened = Task { await device.gate.start() }
        while device.sleeps < 3, !device.gate.hasStopped { await Task.yield() }
        XCTAssertFalse(device.store.isClaimed(.notes))
        device.store.conversionGate.endEdit(.notes)
        let state = await opened.value
        XCTAssertEqual(state, .open)
        XCTAssertFalse(device.gate.hasStopped)
        XCTAssertEqual(device.store.claimedKinds, every)

        // One that doesn't end is no reason to wait for good.
        let held = await Device(try full())
        try held.store.conversionGate.beginEdit(.notes)
        let end = await held.gate.start()
        XCTAssertEqual(end, .stopped(.init(reason: .other, kinds: [.notes])))
        XCTAssertEqual(held.store.claimedKinds, every.subtracting([.notes]))
    }

    func testAnUnfinishedChangeOfServer() async throws {
        let device = await Device(try full())
        func holdSwitch(_ held: Bool) throws {
            if held { try UserModulesFixture.legacySwitch(in: device.store, previous: .default) }
            else { try device.store.write { try $0.execute(sql: "DELETE FROM sync_backend_transition") } }
        }
        try holdSwitch(true)
        let state = await device.gate.start()
        guard case .stopped(let stop) = state else { return XCTFail("\(state)") }
        XCTAssertEqual(stop.reason, .serverChange)
        XCTAssertEqual(try setAside(device.store), [])
        try holdSwitch(false)
        device.gate.tryAgain()
        let end = await next(device.gate)
        XCTAssertEqual(end, .open)
        XCTAssertEqual(device.store.claimedKinds, every)
    }

    // MARK: Background and scenes

    func testNothingMovesInTheBackground() async throws {
        let device = await Device(try full())
        device.inBackground = true
        device.job.hook = { XCTFail("Began \($0)") }
        let opened = Task { await device.gate.pass() }
        for _ in 0..<200 { await Task.yield() }
        try await Task.sleep(for: .milliseconds(200))
        XCTAssertEqual(device.states, [.opening])
        XCTAssertEqual(device.store.claimedKinds, [])
        device.inBackground = false
        device.job.hook = { _ in }
        device.gate.cameToForeground()
        await opened.value
        XCTAssertEqual(device.store.claimedKinds, every)
        XCTAssertFalse(device.gate.hasStopped)
    }

    func testAMoveCutShortInTheBackgroundGoesOnInFront() async throws {
        let device = await Device(try full())
        let cut = OSAllocatedUnfairLock(initialState: false)
        device.job.hook = { step in
            guard step == .personalStaged, !cut.withLock({ $0 }) else { return }
            cut.withLock { $0 = true }
            DispatchQueue.main.sync {
                MainActor.assumeIsolated {
                    device.inBackground = true
                    device.gate.outOfTime()
                }
            }
        }
        let opened = Task { await device.gate.pass() }
        while device.sleeps == 0, device.gate.state != .open { try await Task.sleep(for: .milliseconds(5)) }
        try await Task.sleep(for: .milliseconds(200))
        XCTAssertNotEqual(device.gate.state, .open)
        XCTAssertFalse(device.gate.hasStopped)
        let claims = device.store.claimedKinds
        XCTAssertTrue(claims.isDisjoint(with: personal), "\(claims)")
        device.inBackground = false
        device.gate.cameToForeground()
        await opened.value
        XCTAssertEqual(device.store.claimedKinds, every)
        XCTAssertEqual(try device.exceptions.items.filter { $0.whole == true }.count, 0)
    }

    func testScenesShareOneGateAndOneScreen() async throws {
        let device = await Device(try full())
        let claims = OSAllocatedUnfairLock(initialState: 0), fails = OSAllocatedUnfairLock(initialState: true)
        device.job.hook = { step in
            if step == .beforeCommit { claims.withLock { $0 += 1 } }
            if step == .personalStaged, fails.withLock({ $0 }) { throw Killed() }
        }
        let scenes = [Task { await device.gate.pass() }, Task { await device.gate.pass() }]
        let state = await device.gate.start()
        guard case .stopped = state else { return XCTFail("\(state)") }
        fails.withLock { $0 = false }
        // Both scenes show it. The first tap is the one that counts.
        device.gate.tryAgain()
        device.gate.openWithout()
        for scene in scenes { await scene.value }
        // One move that stopped, and one more.
        XCTAssertEqual(device.settled, 2)
        XCTAssertEqual(claims.withLock { $0 }, every.count)
        XCTAssertEqual(try device.exceptions.items.filter { $0.whole == true }.count, 0)
        XCTAssertNil(try device.exceptions.store)
    }

    func testThePhoneStaysAwakeOnlyWhileAMoveIsShown() async throws {
        let device = await Device(try full()), here = UUID(), there = UUID(), app = UIApplication.shared
        defer { app.isIdleTimerDisabled = false }
        let moving = OSAllocatedUnfairLock(initialState: [Bool]()), aside = OSAllocatedUnfairLock(initialState: Set<Bool>())
        device.job.hook = { step in
            DispatchQueue.main.sync {
                MainActor.assumeIsolated {
                    let gate = device.gate
                    if gate.state == .settingAside { aside.withLock { _ = $0.insert(app.isIdleTimerDisabled) } }
                    guard case .moving = gate.state, step == .personalStaged else { return }
                    var seen = [app.isIdleTimerDisabled]
                    for (scene, isInFront) in [(there, true), (here, false), (there, false), (here, true)] {
                        gate.scene(scene, isInFront: isInFront)
                        seen.append(app.isIdleTimerDisabled)
                    }
                    moving.withLock { $0 = seen }
                }
            }
            if step == .personalStaged { throw Killed() }
        }
        device.gate.scene(here, isInFront: true)
        XCTAssertFalse(app.isIdleTimerDisabled)
        let state = await device.gate.start()
        guard case .stopped = state else { return XCTFail("\(state)") }
        XCTAssertEqual(moving.withLock { $0 }, [true, true, true, false, true])
        XCTAssertFalse(app.isIdleTimerDisabled)
        device.gate.openWithout()
        let end = await next(device.gate)
        XCTAssertEqual(end, .open)
        XCTAssertEqual(aside.withLock { $0 }, [true])
        XCTAssertFalse(app.isIdleTimerDisabled)
    }

    // MARK: Form

    private enum Server: CaseIterable { case none, agreed, unrecorded }

    /// What a person's store can have that the library has no place for, or
    /// has once. All of it moves, and what a server has of it is the same.
    func testWhatTheLibraryKeepsLessOfMovesOnce() async throws {
        let paths = ["Writing/writing.lamp", "Notes/notes.lamp", "Highlights/marks.lamp"], verse = UserModulesFixture.verse
        let values = ["advent": "series_id = 'advent-2026', series_name = 'Advent', series_order = 2", "unnamed": "series_id = 'lent'",
                      "linked": "related_ids = 'advent'", "followed": "subscription_id = 'feed', is_read_only = 1",
                      "tagged": "record_change_tag = 'tag'", "plain": "series_id = 'Easter', series_name = 'Easter'"]
        for way in Server.allCases {
            let label = "\(way)", server = LibraryServer()
            let store = try UserModulesFixture.empty(in: self)
            for (id, kind) in [("writing", ModuleType.devotional), ("notes", .notes), ("marks", .highlights)] {
                try store.saveModule(Module(id: id, type: kind, name: id, filePath: "\(id).lamp", isEditable: true))
            }
            for (id, assignment) in values {
                _ = try store.saveNewDevotionalEntry(DevotionalEntry(id: id, moduleId: "writing", title: id, content: "Read.", lastModified: 1_730_000_000))
                try store.write { try $0.execute(sql: "UPDATE devotional_entries SET \(assignment) WHERE id = ?", arguments: [id]) }
            }
            try store.write { db in
                for id in ["notes:\(verse)", NoteEntry.panelID(moduleId: "notes", verseId: verse)] {
                    try NoteEntry(id: id, moduleId: "notes", verseId: verse, content: "Once.", lastModified: 1_730_000_000).insert(db)
                }
            }
            try store.saveHighlightSet(HighlightSet(id: "marks", moduleId: "marks", name: "Marks", translationId: "HEB1"))
            for color in [HighlightColor.yellow, .yellow, nil, nil] {
                try store.saveHighlight(HighlightEntry(setId: "marks", ref: verse, sc: 0, ec: 6, color: color))
            }
            var device = await Device(store, syncOn: way == .none ? nil : source)
            var settings = LampSyncSettingsBundle()
            if way != .none {
                let exporter = device.manager
                let files = try await Task.detached {
                    func module(_ id: String) throws -> Module { try XCTUnwrap(store.registry.oldModule(id: id, excluding: [])) }
                    return try [exporter.exportDevotionalModuleToSQLite(module("writing")),
                                exporter.exportNoteModuleToSQLite(module("notes")), exporter.exportHighlightModuleToSQLite(module("marks"))]
                }.value
                for (path, data) in zip(paths, files) {
                    let revision = await server.seed(path, data)
                    settings.manifest = try settings.manifest.recordingWrite(path, revision: revision, replacing: nil, at: 1)
                    guard way == .agreed else { continue }
                    let record = SyncFileRecord(source: source, path: path, lastRevision: revision,
                                                uploadedDigest: LampSyncContentRevision.digest(for: data), updatedAt: 1, pendingRevision: nil)
                    try store.write { try record.insert($0) }
                }
            }
            await server.seed(LampSyncSettingsStore.path, try settings.encoded())

            let library = store.phone.library
            func check(_ label: String) async throws {
                let writings = try await library.personalDevotionals()
                XCTAssertEqual(writings.map(\.id).sorted(), values.keys.sorted(), label)
                XCTAssertEqual(writings.first { $0.id == "advent" }?.seriesName, "Advent", label)
                XCTAssertEqual(writings.first { $0.id == "advent" }?.seriesOrder, 2, label)
                let notes = try await library.verseNotes(reference: verse)
                XCTAssertEqual(notes.map(\.content), ["Once."], label)
                let marks = try await library.verseHighlights(translationID: "HEB1", reference: verse)
                XCTAssertEqual(marks.map(\.color).sorted { ($0 ?? "") < ($1 ?? "") }, [nil, "FFCC00"], label)
                for kind in [LampSyncConflict.Kind.note, .devotional] {
                    let conflicts = try await library.pendingSyncConflicts(kind: kind)
                    XCTAssertEqual(conflicts.map(\.itemKey), [], label)
                }
            }
            let state = await device.job.launch(manager: device.manager, checks: device.checks)
            XCTAssertEqual(state, .open, label)
            XCTAssertTrue(store.isSyncClaimed, label)
            try await check(label)
            let said = try device.exceptions
            XCTAssertEqual(said.items.map(\.name), [], label)
            XCTAssertEqual(said.form?.names.sorted(), ["advent", "linked", "unnamed"], label)

            device = try await device.relaunched(syncOn: source)
            var pass = LibrarySyncPass(storage: LibraryServerStorage(server: server), source: source,
                                       database: device.store, defaults: device.suite.defaults)
            pass.coordinator = device.checks
            pass.noticeManager = device.manager
            pass.patience = .immediate
            for round in 1...3 {
                await server.resetLog()
                let outcome = try await LibrarySyncPass.withPassGate(device.manager, schedule: {}) { [job = device.job] in
                    try await pass.runIfMigrated(conversion: job, knownArchiveRevision: nil)
                }
                guard case .synced(_, let report) = outcome else { return XCTFail("\(label) \(outcome)") }
                try await check("\(label) pass \(round)")
                if round > 1 { XCTAssertEqual(report.line, "nothing to do", "\(label) pass \(round)") }
                XCTAssertEqual(try device.exceptions.items.map(\.name), [], label)
            }
        }
    }

    // MARK: Open Lamp without it

    func testOpenWithoutKeepsEveryRow() async throws {
        for syncOn in [nil, source] {
            let device = await Device(try full(), syncOn: syncOn)
            let store = device.store
            let stamps = try Dictionary(uniqueKeysWithValues: every.map { ($0, try stamp($0, in: store)) })
            let found = store.documentsURL.appendingPathComponent("found.lamp")
            _ = try await Task.detached {
                try LampModuleCompiler().compile(data: Data(UserModulesFixture.quiz.replacingOccurrences(of: "review", with: "found").utf8),
                                                 sourceFilename: "found.json", destinationURL: found)
            }.value
            _ = try await store.phone.library.installReporting(from: found)
            device.job.hook = { if [.pruned, .exported].contains($0) || $0 == .preflight { throw Killed() } }
            let state = await device.gate.start()
            guard case .stopped(let stop) = state else { return XCTFail("\(state)") }
            XCTAssertEqual(Set(stop.kinds), every)
            // An hour at the screen sets nothing aside.
            XCTAssertEqual(try device.exceptions.items.count, 0)
            XCTAssertNil(store.setAsideFolder)
            device.gate.openWithout()
            let end = await next(device.gate)
            XCTAssertEqual(end, .open)
            XCTAssertEqual(store.claimedKinds, every)
            XCTAssertNil(store.setAsideFolder)
            for (kind, stamp) in stamps {
                XCTAssertEqual(try self.stamp(kind, in: store), stamp, "\(kind)")
                // What had been staged of the content stays.
                let held = try await store.phone.library.installedModuleFiles().contains { $0.module.kind == kind }
                try assertKept(kind, as: stamp, by: device, libraryHeld: held ? true : nil)
            }
            // It stays with no more said for it than for what was rebuilt.
            let kept = try await libraryFiles(store)
            XCTAssertEqual(kept.keys.sorted(), ["found"])
            let listed = try every.flatMap { try device.exceptions.standIns(of: $0) }
            XCTAssertEqual(Set(listed.map(\.id)), Set(kept.keys))
            let book = try device.exceptions.items.first { $0.kind == .book }
            if let book {
                let pictures = store.setAsidePlace.appendingPathComponent("Not moved/book/\(book.folder)/Pictures")
                XCTAssertTrue(fm.fileExists(atPath: pictures.path))
            }
            // No screen at the next launch, and nothing said twice.
            let next = try await device.relaunched(syncOn: syncOn)
            await next.gate.pass()
            XCTAssertEqual(next.states, [.opening, .open])
        }
    }

    /// Rows that no model can read, each kind of them alone.
    func testOpenWithoutReadsNoModel() async throws {
        let rows: [(String, ModuleType, String)] = [
            ("no header", .quiz, "INSERT INTO modules (id, type, name, file_path) VALUES ('alone', 'quiz', 'Alone', 'alone.lamp')"),
            ("NUL twins", .dictionary, """
                INSERT INTO modules (id, type, name, file_path) VALUES
                ('twin', 'dictionary', 'Twin', 'twin.lamp'), (CAST(x'7477696E0061' AS TEXT), 'dictionary', 'Twin', 'twin2.lamp')
                """),
            ("not UTF-8", .commentary, """
                INSERT INTO modules (id, type, name, file_path) VALUES (CAST(x'62FF64' AS TEXT), 'commentary', 'Bad', 'bad.lamp')
                """),
            ("not UTF-8", .notes, """
                INSERT INTO modules (id, type, name, file_path) VALUES (CAST(x'62FF64' AS TEXT), 'notes', 'Bad', 'bad.lamp')
                """)
        ]
        for (label, kind, sql) in rows {
            let label = "\(label) \(kind)"
            let store = try full()
            try store.write { try $0.execute(sql: sql) }
            let stamp = try stamp(kind, in: store)
            let device = await Device(store)
            // Whatever the move makes of them, here it can't.
            device.job.hook = { if [.pruned, .exported].contains($0) { throw Killed() } }
            device.job.kinds = [kind]
            let state = await device.gate.start()
            guard case .stopped = state else { XCTFail("\(label) \(state)"); continue }
            device.job.hook = { _ in }
            device.job.fingerprint = { _, _, _ in XCTFail(label); throw Killed() }
            device.gate.openWithout()
            let end = await next(device.gate)
            XCTAssertEqual(end, .open, label)
            XCTAssertEqual(store.claimedKinds, [kind], label)
            // By itself, with no need of the whole store.
            XCTAssertNil(store.setAsideFolder, label)
            let held = try await store.phone.library.installedModuleFiles().contains { $0.module.kind == kind }
            try assertKept(kind, as: stamp, by: device, libraryHeld: held ? true : nil)
        }
    }

    /// No room for a copy. The store goes whole, and what had moved is
    /// claimed again just as the library has it.
    func testOpenWithoutOnAFullDisk() async throws {
        for syncOn in [nil, source] {
            for killed in [false, true] {
                let label = "\(syncOn ?? "off") \(killed)"
                let store = try full()
                var device = await Device(store, syncOn: syncOn)
                // Moved before, as by a pass.
                var moved = device.job
                moved.kinds = [.quiz, .highlights]
                moved.isSyncOff = { true }
                try await LibrarySyncPass.withPassGate(device.manager, schedule: {}) { [moved] in _ = await moved.run(nil) }
                XCTAssertEqual(store.claimedKinds, [.quiz, .highlights])
                let files = try await libraryFiles(store)
                let sets = try await store.phone.library.highlightSets().map(\.id)
                XCTAssertFalse(files.isEmpty || sets.isEmpty)

                device.job.hook = { if [.pruned, .exported].contains($0) { throw POSIXError(.ENOSPC) } }
                let state = await device.gate.start()
                guard case .stopped(let stop) = state, case .lowSpace = stop.reason else { return XCTFail("\(label) \(state)") }
                let old = try Dictionary(uniqueKeysWithValues: every.map { ($0, try stamp($0, in: store)) })
                device.job.fileDigest = { _ in throw POSIXError(.ENOSPC) }
                device.job.hook = { if killed, $0 == .storeAside { throw Killed() } }
                device.gate.openWithout()
                let end = await next(device.gate)
                if killed {
                    // The rename was made and its line in Settings not yet.
                    guard case .stopped(let stop) = end else { return XCTFail("\(label) \(end)") }
                    XCTAssertEqual(stop.reason, .notSetAside)
                    XCTAssertNil(try device.exceptions.store)
                    device = try await device.relaunched(syncOn: syncOn)
                    await device.gate.pass()
                } else { XCTAssertEqual(end, .open, label) }

                let folder = try XCTUnwrap(try setAside(store).first { $0.hasPrefix(store.setAsideName) }, label)
                let file = store.setAsidePlace.appendingPathComponent(folder).appendingPathComponent(store.fileURL.lastPathComponent)
                let kinds = every
                let went = try await DatabaseQueue(path: file.path).read { db in
                    try Dictionary(uniqueKeysWithValues: kinds.map { ($0, try ConversionInventory.Selection.everything(of: $0).stamp(in: db)) })
                }
                XCTAssertEqual(went, old, label)
                XCTAssertEqual(try device.exceptions.store.map(Set.init), every.subtracting([.quiz, .highlights]), label)
                XCTAssertEqual(try device.exceptions.items.filter { $0.whole == true }.count, 0, label)
                let claimed = device.store.claimedKinds
                XCTAssertTrue(claimed.isSuperset(of: killed ? personal : personal.union([.quiz])), "\(label) \(claimed)")
                if syncOn == nil { XCTAssertEqual(claimed, every, label) }
                let after = try await libraryFiles(device.store)
                for (id, data) in files { XCTAssertEqual(after[id], data, "\(label) \(id)") }
                let kept = try await device.store.phone.library.highlightSets().map(\.id)
                XCTAssertEqual(kept, sets, label)

                let next = try await device.relaunched(syncOn: syncOn)
                await next.gate.pass()
                XCTAssertEqual(next.states, [.opening, .open], label)
            }
        }
    }

    /// The pictures are outside the database, and go with it. Cut off
    /// anywhere, it leaves the store as it was or a whole copy.
    func testOpenWithoutOnAFullDiskKeepsEveryPicture() async throws {
        let steps = [nil, "ModuleMediaCache", "WritingMedia", "usermodules.db", ModuleDatabase.gatheringName, "storeAside"]
        for syncOn in [nil, source] {
            for step in steps {
                let label = "\(syncOn ?? "off") \(step ?? "not killed")"
                let store = try full(), documents = store.documentsURL
                let term = documents.appendingPathComponent("DictionaryMediaCache/terms/scroll.png")
                try fm.createDirectory(at: term.deletingLastPathComponent(), withIntermediateDirectories: true)
                try Data("Scroll".utf8).write(to: term)
                var device = await Device(store, syncOn: syncOn)
                // Moved before. Its pictures are still to be handed on.
                var moved = device.job
                moved.kinds = [.quiz, .book]
                moved.isSyncOff = { true }
                try await LibrarySyncPass.withPassGate(device.manager, schedule: {}) { [moved] in _ = await moved.run(nil) }
                XCTAssertEqual(store.claimedKinds, [.quiz, .book], label)
                let before = try pictures(in: documents)
                XCTAssertEqual(Set(before.keys.map { $0.prefix { $0 != "/" } }), Set(Self.pictureFolders.map { $0[...] }))

                let isFull = OSAllocatedUnfairLock(initialState: false), restore = OSAllocatedUnfairLock<(() throws -> Void)?>(uncheckedState: nil)
                let stopHere: @Sendable (String) throws -> Void = { name in
                    guard name == step, isFull.withLock({ $0 }) else { return }
                    let back = try Self.kill(store)
                    restore.withLockUnchecked { $0 = back }
                    throw Killed()
                }
                device.job.hook = {
                    if [.pruned, .exported].contains($0) { throw POSIXError(.ENOSPC) }
                    if $0 == .storeAside { try stopHere("storeAside") }
                }
                let end = try await ModuleDatabase.$settingStoreAside.withValue({ try stopHere($0.lastPathComponent) }) {
                    let state = await device.gate.start()
                    guard case .stopped(let stop) = state, case .lowSpace = stop.reason else { throw Killed() }
                    isFull.withLock { $0 = true }
                    device.job.fileDigest = { _ in throw POSIXError(.ENOSPC) }
                    device.gate.openWithout()
                    return await next(device.gate)
                }
                if step != nil {
                    guard case .stopped = end else { return XCTFail("\(label) \(end)") }
                    try XCTUnwrap(restore.withLockUnchecked { $0 }, label)()
                    device = try await device.relaunched(syncOn: syncOn)
                    await device.gate.pass()
                }
                XCTAssertEqual(device.gate.state, .open, label)
                XCTAssertFalse(fm.fileExists(atPath: store.setAsidePlace.appendingPathComponent(ModuleDatabase.gatheringName).path), label)
                XCTAssertEqual(try pictures(in: documents), before, label)
                let folders = try setAside(store).filter { $0.hasPrefix(store.setAsideName) }
                if [nil, ModuleDatabase.gatheringName, "storeAside"].contains(step) {
                    XCTAssertEqual(folders.count, 1, label)
                    let copy = store.setAsidePlace.appendingPathComponent(try XCTUnwrap(folders.first, label))
                    XCTAssertTrue(fm.fileExists(atPath: copy.appendingPathComponent(store.fileURL.lastPathComponent).path), label)
                    XCTAssertEqual(try pictures(in: copy), before, label)
                    XCTAssertEqual(try device.exceptions.store.map(Set.init), every.subtracting([.quiz, .book]), label)
                } else {
                    // The store never went, so it moved at the next launch.
                    XCTAssertEqual(folders, [], label)
                    XCTAssertNil(try device.exceptions.store, label)
                    XCTAssertTrue(device.store.claimedKinds.isSuperset(of: personal), label)
                }
                guard syncOn == nil else { continue }
                let next = try await device.relaunched()
                await next.job.launch(manager: next.manager, checks: next.checks)
                XCTAssertTrue(next.store.isSyncClaimed, label)
                let handedOn = next.store.phone.library.rootURL.appendingPathComponent("Media/Books/guide/map.png")
                XCTAssertEqual(try Data(contentsOf: handedOn), before["ModuleMediaCache/guide/map.png"], label)
                // The modules that had been put in the library get their
                // pictures. The rest are saved again, as the move doesn't
                // look in the store's own copy.
                let media = next.store.phone.library.rootURL.appendingPathComponent("Media")
                let held = try Set(fm.subpathsOfDirectory(atPath: media.path).compactMap { fm.contents(atPath: media.appendingPathComponent($0).path) })
                var saved = Set<String>()
                for (path, bytes) in before {
                    let kind = switch path.prefix(while: { $0 != "/" }) {
                    case "ModuleMediaCache": "book"
                    case "CommentaryMediaCache": "commentary"
                    case "DictionaryMediaCache": "dictionary"
                    case "NoteMedia": "notes"
                    default: "devotional"
                    }
                    let copy = store.setAsidePlace.appendingPathComponent("Not moved/\(kind)/Older files/\(path)")
                    if fm.contents(atPath: copy.path) == bytes { saved.insert(kind) } else { XCTAssertTrue(held.contains(bytes), "\(label) \(path)") }
                }
                XCTAssertEqual(saved, folders.isEmpty ? [] : ["notes", "devotional"], label)
                let lines = try next.exceptions.items.filter { $0.folder == OldStoreRemoval.setAsideFolder }.map(\.kind.rawValue)
                XCTAssertEqual(lines.sorted(), saved.sorted(), label)
                guard let kept = folders.first else { continue }
                // A wipe tells of the copy, and leaves it whole.
                let leftovers = WipeLeftovers(database: next.store, defaults: next.suite.defaults)
                let found = await leftovers.find()
                XCTAssertEqual(found.databases, 1, label)
                XCTAssertTrue(found.keepsPersonal, label)
                _ = await leftovers.remove()
                XCTAssertEqual(try pictures(in: store.setAsidePlace.appendingPathComponent(kept)), before, label)
            }
        }
    }

    /// The claim and its line in Settings are written to two places. A kill
    /// between them, with nothing left here to move, still gets it listed.
    func testALineCutOffIsListedAtTheNextLaunch() async throws {
        for (whole, last) in [(false, Step.committed), (false, .notified), (true, .committed)] {
            let store = try full()
            let device = await Device(store, syncOn: source)
            let defaults = device.suite.defaults
            let listed = OSAllocatedUnfairLock(initialState: Data?.none), wanted = OSAllocatedUnfairLock(initialState: Data?.none)
            let fails = OSAllocatedUnfairLock(initialState: whole), restore = OSAllocatedUnfairLock<(() throws -> Void)?>(uncheckedState: nil)
            device.job.hook = { [every] step in
                if fails.withLock({ $0 }), step == .preflight { throw Killed() }
                if step == .beforeCommit { listed.withLock { $0 = defaults.data(forKey: LibraryExceptions.key) } }
                guard step == last, store.claimedKinds == every else { return }
                wanted.withLock { $0 = defaults.data(forKey: LibraryExceptions.key) }
                let back = try Self.kill(store)
                restore.withLockUnchecked { $0 = back }
                throw Killed()
            }
            // With its process gone, nothing more is read or claimed.
            device.job.readNote = { [read = device.job.readNote] in
                if restore.withLockUnchecked({ $0 != nil }) { throw Killed() }
                return try read($0)
            }
            _ = await device.gate.start()
            if whole {
                fails.withLock { $0 = false }
                device.gate.openWithout()
                _ = await next(device.gate)
            }
            try XCTUnwrap(restore.withLockUnchecked { $0 })()
            let line = try XCTUnwrap(wanted.withLock { $0 }), old = listed.withLock { $0 }
            XCTAssertNotEqual(line, old)
            defaults.set(old, forKey: LibraryExceptions.key)

            // One that can't be read now holds no one up, and keeps.
            let unread = try await device.relaunched(syncOn: source)
            XCTAssertEqual(unread.store.claimedKinds, every)
            unread.job.readNote = { _ in throw POSIXError(.EIO) }
            await unread.gate.pass()
            XCTAssertEqual(unread.states, [.opening, .open])
            XCTAssertEqual(defaults.data(forKey: LibraryExceptions.key), old)

            let next = try await device.relaunched(syncOn: source)
            await next.gate.pass()
            XCTAssertEqual(next.states, [.opening, .open])
            XCTAssertEqual(defaults.data(forKey: LibraryExceptions.key), line)
            XCTAssertTrue(try next.exceptions.items.contains { $0.kind == .devotional && ($0.whole == true) == whole })
            XCTAssertEqual(LibraryExceptions.untold(defaults) != nil, whole)
            let note = String(decoding: try Data(contentsOf: next.job.noteURL), as: UTF8.self)
            XCTAssertFalse(note.contains("\"publication\":"))
        }
    }

    /// What asks for them again meanwhile, as the end of a wipe does, gets an
    /// answer at once. The gate may be waiting for it.
    func testConflictsAreFirstReadOnceTheLibraryIsOpen() async throws {
        for wiped in [false, true] {
            let store = try UserModulesFixture.make(in: self, editableBook: false)
            // Notes moved at an earlier opening, and have a choice waiting.
            try await store.write { try store.recordClaim(.notes, in: $0) }
            func note(_ text: String, _ time: TimeInterval) -> LampVerseNote {
                .init(id: "personal-notes:1001001", reference: 1_001_001, content: text, lastModified: Date(timeIntervalSince1970: time))
            }
            try await store.phone.library.saveVerseNote(note("Here", 1), preserveLastModified: true)
            let file = store.documentsURL.appendingPathComponent("notes.lamp")
            try LampPersonalNotesFile.archive([note("There", 2)], moduleID: "notes").write(to: file)
            let waiting = try await store.phone.library.setAsideSyncConflicts(from: file)
            XCTAssertEqual(waiting.setAside, ["personal-notes:1001001"])
            let device = await Device(store)
            device.job.hook = { _ in throw Killed() }
            let manager = ModuleSyncManager(database: store, readsConflicts: false)
            let gate = LibraryLaunchGate(
                conversion: { [job = device.job] in job }, manager: { manager }, checks: { [checks = device.checks] in checks },
                settled: {}, isInBackground: { false }, sleep: { _ in }, schedule: {}
            )
            let state = await gate.start()
            guard case .stopped = state else { return XCTFail("\(state)") }
            try await manager.reloadPendingModuleConflicts()
            if wiped { try await SyncCoordinator.finishWipe(in: store, manager: manager) }
            XCTAssertNil(manager.initialConflictLoad)
            XCTAssertEqual(manager.noteConflictState, .loading)
            XCTAssertEqual(manager.devotionalConflictState, .loading)

            manager.startReadingConflicts()
            await manager.initialConflictLoad?.value
            XCTAssertEqual(manager.noteConflictState, wiped ? .empty : .pending)
            let shown = manager.pendingConflicts.count
            try await manager.reloadPendingModuleConflicts()
            XCTAssertEqual(manager.pendingConflicts.count, shown)
        }
    }

    /// The search upkeep hasn't run when a library moves, and has nothing to
    /// do once it has.
    func testACommentaryFromBeforeFootnotesWereSearchedMoves() async throws {
        let store = try full()
        try store.write { db in
            try db.execute(sql: """
                UPDATE commentary_units SET footnotes_text = NULL, footnotes_json = '[{"id":"1","content":{"text":"See Zuntz"}}]'
                """)
        }
        func waiting(_ store: ModuleDatabase) throws -> Int {
            try store.read { try Int.fetchOne($0, sql: "SELECT count(*) FROM commentary_units WHERE footnotes_text IS NULL") } ?? 0
        }
        let before = try waiting(store)
        let device = await Device(store)
        // Shut, with the commentaries made but not yet claimed.
        device.job.hook = { if $0 == .staged("origins") { throw Killed() } }
        let state = await device.gate.start()
        guard case .stopped = state else { return XCTFail("\(state)") }
        XCTAssertEqual(try waiting(store), before)

        let next = try await device.relaunched()
        let end = await next.job.launch(manager: next.manager, checks: next.checks)
        XCTAssertEqual(end, .open)
        XCTAssertTrue(next.store.isSyncClaimed)
        XCTAssertEqual(try next.exceptions.items.filter { $0.kind == .commentary }.map(\.name), [])
        try await Task.detached { [phone = next.store.phone] in
            for id in ["beginnings", "origins"] {
                try phone.read(moduleID: id, kind: .commentary) { db in
                    let hits = try LampModuleSearch.commentary(
                        in: db, modules: [.init(id: id, name: id)], query: LampSearchQuery("Zuntz"), limit: 5
                    )
                    XCTAssertFalse(hits.isEmpty, id)
                }
            }
        }.value
    }

    /// The tap always ends at an open app, even with no claim to be had.
    func testOpenWithoutDuringAChangeOfServer() async throws {
        let device = await Device(try full())
        // As the record in user.db holds it, which goes with no store.
        let user = await Task.detached { [store = device.store] in store.userDatabase }.value
        try await Task.detached { try user.prepareBackendTransition(previousSettings: .default, phase: nil) }.value
        let state = await device.gate.start()
        guard case .stopped(let stop) = state else { return XCTFail("\(state)") }
        XCTAssertEqual(stop.reason, .serverChange)
        device.gate.openWithout()
        let end = await next(device.gate)
        XCTAssertEqual(end, .open)
        XCTAssertNotNil(try device.exceptions.store ?? device.exceptions.items.first?.whole.map { _ in [] })
        let next = try await device.relaunched()
        await next.gate.pass()
        XCTAssertEqual(next.states, [.opening, .open])
        XCTAssertEqual(next.store.claimedKinds, every)
    }

    /// The kinds of the store already in the library keep what is there.
    func testOpenWithoutTakesBackOnlyItsOwnStage() async throws {
        let store = try full()
        let device = await Device(store)
        device.job.kinds = [.notes]
        let stamp = try stamp(.notes, in: store)
        device.job.hook = { if $0 == .personalStaged { throw Killed() } }
        _ = await device.gate.start()
        let staged = try await store.phone.library.verseNotes()
        XCTAssertFalse(staged.isEmpty)
        device.gate.openWithout()
        let end = await next(device.gate)
        XCTAssertEqual(end, .open)
        let left = try await store.phone.library.verseNotes()
        XCTAssertTrue(left.isEmpty)
        try assertKept(.notes, as: stamp, by: device)
    }

    /// One another store staged may be all there is of it.
    func testOpenWithoutLeavesTheStageOfAnotherStore() async throws {
        let store = try full()
        let first = await Device(store)
        first.job.kinds = [.notes]
        first.job.hook = { if $0 == .personalStaged { throw Killed() } }
        _ = await first.gate.start()
        let staged = try await store.phone.library.verseNotes().map(\.id)
        XCTAssertFalse(staged.isEmpty)

        // The same rows in another file, as a restored backup is.
        for path in ["", "-wal", "-shm"].map({ store.fileURL.path + $0 }) where fm.fileExists(atPath: path) {
            try fm.copyItem(atPath: path, toPath: path + "-copy")
            try fm.removeItem(atPath: path)
            try fm.moveItem(atPath: path + "-copy", toPath: path)
        }
        let device = try await first.relaunched()
        device.job.kinds = [.notes]
        let stamp = try stamp(.notes, in: device.store)
        let fails = OSAllocatedUnfairLock(initialState: true)
        device.job.hook = { if $0 == .keptKind, fails.withLock({ $0 }) { throw Killed() } }
        let state = await device.gate.start()
        guard case .stopped = state else { return XCTFail("\(state)") }
        fails.withLock { $0 = false }
        device.gate.openWithout()
        let end = await next(device.gate)
        XCTAssertEqual(end, .open)
        let left = try await device.store.phone.library.verseNotes().map(\.id)
        XCTAssertEqual(left, staged)
        try assertKept(.notes, as: stamp, by: device, libraryHeld: true)
    }

    func testOpenWithoutHoldsBackQueuedRemovals() async throws {
        let store = try full()
        let paths = ["Quizzes/gone.lamp", "Notes/gone.lamp", "Books/gone.lamp"]
        try store.write { db in
            for path in paths {
                try db.execute(sql: """
                    INSERT INTO sync_pending_manifest_changes (source, path, change, at) VALUES (?, ?, 'delete', 1)
                    """, arguments: [UserModulesFixture.otherSource, path])
            }
        }
        let device = await Device(store)
        device.job.kinds = [.quiz, .notes]
        device.job.hook = { if [.pruned, .exported].contains($0) { throw Killed() } }
        _ = await device.gate.start()
        device.gate.openWithout()
        let end = await next(device.gate)
        XCTAssertEqual(end, .open)
        let held = try device.exceptions.excludedRemovals(UserModulesFixture.otherSource)
        XCTAssertTrue(held.isSuperset(of: paths.prefix(2).map(LampExactID.init)), "\(held)")
        XCTAssertFalse(held.contains(LampExactID(paths[2])))
    }

    // MARK: Telling

    func testWhatWentWholeIsToldOnce() throws {
        let suite = TemporaryDefaults()
        XCTAssertNil(LibraryExceptions.untold(suite.defaults))
        var state = LibraryExceptions()
        state.items = [
            .init(name: "Guide", kind: .book, folder: "Guide 1"),
            .init(name: "Notes", kind: .notes, folder: "Notes 1", whole: true),
            .init(name: "Writing", kind: .devotional, folder: "Writing 1", whole: true),
            .init(name: "Highlights", kind: .highlights, folder: "Highlights 1", whole: true, libraryHeld: true)
        ]
        try state.save(suite.defaults)
        let first = try XCTUnwrap(LibraryExceptions.untold(suite.defaults))
        XCTAssertEqual(first.message, """
            Lamp couldn’t move your notes and writing, so your library started without them. Everything that was here is in Set Aside.

            Your library already had highlights, so Lamp kept what was there. The highlights still to move went to Set Aside.

            Settings has this too.
            """)
        // Until it is read, as Lamp can quit with it up.
        XCTAssertNotNil(LibraryExceptions.untold(suite.defaults))
        first.told()
        XCTAssertNil(LibraryExceptions.untold(suite.defaults))
        state.store = [.commentary]
        try state.save(suite.defaults)
        let second = try XCTUnwrap(LibraryExceptions.untold(suite.defaults))
        XCTAssertEqual(second.message, "Lamp couldn’t move the commentaries from your old library. "
            + "All of the old library is in Files, under Lamp › Set Aside.\n\nSettings has this too.")
        second.told()
        XCTAssertNil(LibraryExceptions.untold(suite.defaults))
        XCTAssertEqual(try LibraryExceptions.load(suite.defaults).items.count, 4)
    }

    func testWhatTheScreenSays() {
        XCTAssertEqual(Stop(reason: .other, kinds: [.devotional]).consequence,
                       "Lamp will open without your writing. Everything stays in Set Aside, in Files. Nothing is deleted.")
        XCTAssertEqual(Stop(reason: .lowSpace(needed: nil), kinds: [.highlights, .notes]).consequence,
                       "Lamp will open without your notes and highlights. Everything stays in Set Aside, in Files. Nothing is deleted.")
        // Only the library has something, so there is nothing to open without.
        XCTAssertFalse(Stop(reason: .other, kinds: []).consequence.contains("without"))
    }

    // MARK: Notes the move leaves

    func testTheStagingNoteGoesOnceEveryKindIsClaimed() async throws {
        let device = await Device(try full())
        device.job.hook = { if $0 == .personalStaged { throw Killed() } }
        _ = await device.gate.start()
        XCTAssertTrue(fm.fileExists(atPath: device.job.noteURL.path))
        // Killed between the last claim and the list it would add to.
        let next = try await device.relaunched()
        await next.gate.pass()
        XCTAssertTrue(next.store.isSyncClaimed)
        XCTAssertFalse(fm.fileExists(atPath: next.job.noteURL.path))
        // And one a device has kept since before that.
        try Data("{}".utf8).write(to: next.job.noteURL)
        await next.job.runAtLaunch(manager: next.manager, schedule: {})
        XCTAssertFalse(fm.fileExists(atPath: next.job.noteURL.path))
    }

    func testAWipeTakesTheStagingNotes() async throws {
        for moved in [false, true] {
            let device = await Device(try full())
            device.job.kinds = moved ? LibraryConversion.order : [.quiz, .notes]
            device.job.hook = { if $0 == .checked && !moved || $0 == .personalStaged { throw Killed() } }
            _ = await device.gate.start()
            let note = device.job.noteURL
            let damaged = note.deletingLastPathComponent().appendingPathComponent(LibraryConversion.damagedNotePrefix + "1.json")
            try Data("{\"name\":\"Group\"}".utf8).write(to: damaged)
            if moved {
                try device.store.write { db in
                    for kind in self.every.subtracting(device.store.claimedKinds) { try device.store.recordClaim(kind, in: db) }
                }
            }
            let before = String(decoding: try Data(contentsOf: note), as: UTF8.self)
            XCTAssertTrue(before.contains(moved ? "notes" : "review"), before)
            _ = await WipeLeftovers(database: device.store, defaults: device.suite.defaults).remove()
            XCTAssertFalse(fm.fileExists(atPath: damaged.path))
            XCTAssertEqual(fm.fileExists(atPath: note.path), !moved)
            guard !moved else { continue }
            // What it says of a module that a wipe leaves still holds.
            let after = try JSONSerialization.jsonObject(with: Data(contentsOf: note)) as? [String: Any]
            XCTAssertNotNil((after?["entries"] as? [String: Any])?["quiz"])
            XCTAssertNil((after?["personal"] as? [String: Any])?["notes"])
        }
    }
}

/// A hand import under an ID that a module of a kind left unclaimed has. The
/// phone's own check asks only about claimed kinds, and the file can be the
/// only copy, so core's refusal is what keeps it.
final class UnclaimedModuleIDTests: XCTestCase {
    private static let content: [ModuleType] = [.quiz, .plan, .dictionary, .book, .commentary, .translation]
    private static let archives = content + [.notes, .devotional]

    private func archive(_ kind: ModuleType, id: String, in store: ModuleDatabase) throws -> URL {
        let folder = store.documentsURL.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
        let url = folder.appendingPathComponent("\(id).lamp")
        let sources: [ModuleType: (json: String, id: String)] = [
            .quiz: (UserModulesFixture.practice, "practice"), .plan: (UserModulesFixture.plan, "start"),
            .dictionary: (UserModulesFixture.terms, "terms"), .book: (UserModulesFixture.book, "guide"),
            .commentary: (UserModulesFixture.volume, "beginnings"), .translation: (UserModulesFixture.translation, "HEB1"),
        ]
        if let source = sources[kind] {
            let json = source.json.replacingOccurrences(of: #""id":"\#(source.id)""#, with: #""id":"\#(id)""#)
            _ = try LampModuleCompiler().compile(data: Data(json.utf8), sourceFilename: "\(id).json", destinationURL: url)
        } else if kind == .notes {
            try UserModulesFixture.readOnlyNotes(id: id).write(to: url)
        } else {
            try LampPersonalFile.archive(
                kind: .devotional, moduleID: id, schema: LampPersonalFile.metaSchema + LampPersonalWritingFile.schema
            ) { db in
                try db.execute(sql: "INSERT INTO module_meta (id, name, is_editable) VALUES (?, ?, 0)", arguments: [id, id])
                try DevotionalEntry(id: "morning", moduleId: id, title: "Morning", content: "Read Genesis.", lastModified: 1).insert(db)
            }.write(to: url)
        }
        return url
    }

    /// The module's archive and its database, which the readers use.
    private func files(_ id: String, in store: ModuleDatabase) throws -> [URL] {
        let library = store.phone.library
        return [LibraryConversion.archive(of: id, in: library.rootURL), try XCTUnwrap(library.installedDatabaseURL(moduleID: id))]
    }

    private func importing(_ kind: ModuleType, id: String, into store: ModuleDatabase) async throws -> Error? {
        let file = try archive(kind, id: id, in: store)
        do {
            try await ModuleSyncManager.forPass(in: store).importModuleFromFile(url: file, moduleType: kind)
            return nil
        } catch { return error }
    }

    func testAnImportLeavesAnUnclaimedKindsModuleAsItWas() async throws {
        for held in Self.archives {
            let store = try await UserModulesFixture.claimed(in: self, except: [held])
            _ = try await store.phone.conversionLibrary.install(from: archive(held, id: "shared", in: store))
            try await store.phone.load()
            XCTAssertFalse(store.claimedKinds.contains(held))
            let urls = try files("shared", in: store), before = try urls.map { try Data(contentsOf: $0) }
            for incoming in Self.archives where incoming != held {
                let error = try await importing(incoming, id: "shared", into: store)
                XCTAssertNotNil(error, "\(incoming) over \(held)")
                XCTAssertEqual(try urls.map { try Data(contentsOf: $0) }, before, "\(incoming) over \(held)")
            }
            try await store.phone.load()
            XCTAssertEqual(try store.phone.installedModules().map(\.module.kind.rawValue), [held.rawValue])
        }
    }

    func testAnImportLeavesAnUnclaimedEditableModuleAsItWas() async throws {
        for held in [ModuleType.notes, .devotional] {
            for id in ["shared", "Shared"] {
                let store = try await UserModulesFixture.claimed(in: self, except: [held])
                let library = store.phone.library
                _ = try await library.createEditableModule(kind: XCTUnwrap(LampModuleKind(rawValue: held.rawValue)), name: "Shared", id: "shared")
                for incoming in Self.archives where incoming != held {
                    let error = try await importing(incoming, id: id, into: store)
                    XCTAssertNotNil(error, "\(incoming) over \(held)")
                }
                let modules = try await library.editableModules()
                XCTAssertEqual(modules.map(\.id), ["shared"])
                try await store.phone.load()
                XCTAssertEqual(try store.phone.installedModules().count, 0)
            }
        }
    }
}

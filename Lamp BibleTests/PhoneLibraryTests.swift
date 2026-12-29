import Foundation
import GRDB
import LampCore
import LampModuleKit
import OSLog
import SQLite3
import SwiftUI
import XCTest
import os
@testable import Lamp_Bible

/// These suites exercise claims on fixtures only. Check disk as well as
/// the in-memory owners so a leaked install cannot hide behind an old listing.
func assertSharedLibraryIsEmpty(file: StaticString = #filePath, line: UInt = #line) {
    let store = ModuleDatabase.shared
    XCTAssertEqual(try store.read { try Int.fetchOne($0, sql: "SELECT COUNT(*) FROM library_claims") },
                   0, file: file, line: line)
    XCTAssertFalse(ModuleType.allCases.contains { store.isClaimed($0) }, file: file, line: line)
    for name in ["Modules", "Databases"] {
        let folder = PhoneLibrary.shared.library.rootURL.appendingPathComponent(name)
        if FileManager.default.fileExists(atPath: folder.path) {
            XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: folder.path), [], name,
                           file: file, line: line)
        }
    }
}

/// How the app's listing met an archive that core didn't list.
struct ListingLooks: Equatable {
    var again = 0
    var said: [String] = []
}

extension XCTestCase {
    /// `each` runs before each second look, with how many there have been.
    nonisolated func watchListing(
        _ library: LampLibrary, _ each: @escaping @Sendable (Int) throws -> Void = { _ in }
    ) -> OSAllocatedUnfairLock<ListingLooks> {
        let looks = OSAllocatedUnfairLock(initialState: ListingLooks()), place = library.rootURL.path
        LampLibrary.Unlisted.watch.withLock {
            $0[place] = { step in
                switch step {
                case .again: try each(looks.withLock { $0.again += 1; return $0.again })
                case .left(let line): looks.withLock { $0.said.append(line) }
                }
            }
        }
        addTeardownBlock { LampLibrary.Unlisted.watch.withLock { $0[place] = nil } }
        return looks
    }
}

final class PhoneLibraryTests: XCTestCase {
    private func makeLibrary(loadNotes: PhoneLibrary.NotesLoad? = nil,
                             onNotesWait: @escaping @Sendable () -> Void = {},
                             isMainThread: @escaping @Sendable () -> Bool = { Thread.isMainThread }) throws -> PhoneLibrary {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        addTeardownBlock { assertSharedLibraryIsEmpty() }
        addTeardownBlock { try FileManager.default.removeItem(at: folder) }
        return PhoneLibrary(rootURL: folder.appendingPathComponent("Library"), capacity: 2,
                            loadNotes: loadNotes, onNotesWait: onNotesWait, isMainThread: isMainThread)
    }

    private func install(_ id: String, title: String? = nil, in phone: PhoneLibrary) async throws {
        let name = title ?? "Plan \(id)"
        let json = """
            {"meta":{"schemaVersion":"1.0","id":"\(id)","type":"plan","name":"\(name)",
              "description":"Genesis","author":"J. Smith","fullDescription":"Read the opening verse.",
              "source":"Study guide","license":"CC0"},
             "days":[{"day":1,"readings":[{"sv":1001001,"ev":1001001}]}]}
            """
        try await installJSON(json, id: id, in: phone)
    }

    private func installJSON(_ json: String, id: String, in phone: PhoneLibrary) async throws {
        let folder = phone.library.rootURL.deletingLastPathComponent().appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let result = try LampModuleCompiler().compile(
            data: Data(json.utf8), sourceFilename: "\(id).json",
            destinationURL: folder.appendingPathComponent("\(id).lamp")
        )
        _ = try await phone.conversionLibrary.install(from: result.outputURL)
    }

    private func listed(_ phone: PhoneLibrary) -> [String]? { phone.installedModuleFiles?.map(\.module.id).sorted() }

    /// Core leaves out what it can't read, and says nothing.
    func testAFileOneLookMissedIsStillLoaded() async throws {
        let phone = try makeLibrary()
        for id in ["one", "two"] { try await install(id, in: phone) }
        let database = try XCTUnwrap(phone.library.installedDatabaseURL(moduleID: "one"))
        let kept = database.appendingPathExtension("kept")
        let looks = watchListing(phone.library) { _ in try FileManager.default.moveItem(at: kept, to: database) }
        try FileManager.default.moveItem(at: database, to: kept)
        try await phone.load()
        XCTAssertEqual(listed(phone), ["one", "two"])
        XCTAssertEqual(looks.withLock { $0 }, .init(again: 1))
        // As for a load, so for what asks for the modules by themselves.
        try FileManager.default.moveItem(at: database, to: kept)
        let modules = try await phone.library.checkedModules().map(\.id).sorted()
        XCTAssertEqual(modules, ["one", "two"])
        XCTAssertEqual(looks.withLock { $0 }, .init(again: 2))
    }

    /// Loads are frequent, and one damaged for good makes none of the rest
    /// look twice or say so. Nor does it hide another that is missed.
    func testAFileDamagedForGoodIsLookedForTwiceOnce() async throws {
        let phone = try makeLibrary()
        for id in ["one", "two"] { try await install(id, in: phone) }
        let one = try XCTUnwrap(phone.library.installedDatabaseURL(moduleID: "one"))
        let two = try XCTUnwrap(phone.library.installedDatabaseURL(moduleID: "two"))
        let kept = two.appendingPathExtension("kept"), line = "Library can't list every file: withoutDatabase=0 unreadable=1"
        let started = Date()
        let looks = watchListing(phone.library) { if $0 == 2 { try FileManager.default.moveItem(at: kept, to: two) } }
        try Data("damaged".utf8).write(to: one)
        for _ in 0..<3 {
            try await phone.load()
            XCTAssertEqual(listed(phone), ["two"])
        }
        XCTAssertEqual(looks.withLock { $0 }, .init(again: 1, said: [line]))

        try FileManager.default.moveItem(at: two, to: kept)
        try await phone.load()
        XCTAssertEqual(listed(phone), ["two"])
        XCTAssertEqual(looks.withLock { $0 }, .init(again: 2, said: [line]))

        // It is another file once it is written again.
        try Data("damaged again".utf8).write(to: one)
        for _ in 0..<2 { try await phone.load() }
        XCTAssertEqual(looks.withLock { $0 }, .init(again: 3, said: [line, line]))
        // The app's own log has it as often as the test was told.
        // A busy machine can be behind with it.
        var logged: [OSLogEntryLog] = []
        for _ in 0..<50 {
            let log = try OSLogStore(scope: .currentProcessIdentifier)
            logged = try log.getEntries(at: log.position(date: started), matching: NSPredicate(format: "composedMessage == %@", line))
                .compactMap { $0 as? OSLogEntryLog }
                // The position is only near, and other tests log this too.
                .filter { $0.date >= started }
            if logged.count >= 2 { break }
            try await Task.sleep(for: .milliseconds(100))
        }
        XCTAssertEqual(logged.map(\.level), [.error, .error])

        // So is one whose archive alone has changed, as the database is no
        // easier to read for it.
        let archive = LibraryConversion.archive(of: "one", in: phone.library.rootURL)
        try Data(contentsOf: archive).write(to: archive)
        for _ in 0..<2 { try await phone.load() }
        XCTAssertEqual(looks.withLock { $0 }, .init(again: 4, said: [line, line, line]))

        try await install("one", in: phone)
        try await phone.load()
        XCTAssertEqual(listed(phone), ["one", "two"])
        XCTAssertEqual(looks.withLock { $0.again }, 4)

        // Once it has been listed, the same miss is looked for afresh.
        let away = one.appendingPathExtension("kept")
        for look in [5, 6] {
            try FileManager.default.moveItem(at: one, to: away)
            try await phone.load()
            XCTAssertEqual(looks.withLock { $0.again }, look)
            try FileManager.default.moveItem(at: away, to: one)
            try await phone.load()
            XCTAssertEqual(listed(phone), ["one", "two"])
        }
    }

    private func name(_ id: String, in phone: PhoneLibrary) throws -> String? {
        try phone.read(moduleID: id, kind: .plan) { db in
            XCTAssertEqual(sqlite3_db_readonly(db.sqliteConnection, "main"), 1)
            return try String.fetchOne(db, sql: "SELECT name FROM plans WHERE id = ?", arguments: [id])
        }
    }

    private func registryStore(_ claims: Set<ModuleType>, phone: PhoneLibrary? = nil) throws -> ModuleDatabase {
        let phone = try phone ?? makeLibrary()
        let url = phone.library.rootURL.deletingLastPathComponent().appendingPathComponent("modules.db")
        let store = try ModuleDatabase(at: url, phone: phone)
        try store.write { db in
            for kind in claims { try store.recordClaim(kind, in: db) }
        }
        XCTAssertNil(phone.editableNotes)
        return store
    }

    @concurrent func testHighlightSetBeforeFirstNotesListing() async throws {
        let store = try registryStore([.notes, .highlights])
        try await store.phone.library.createEditableModule(kind: .notes, name: "Demo Highlights")
        let set = try await HighlightStore(database: store).makeSet(
            name: "Marks", description: nil, translationId: "DEMO"
        )
        XCTAssertEqual(set.moduleId, "")
        let sets = try await store.phone.library.highlightSets()
        XCTAssertNil(try XCTUnwrap(sets.first { $0.id == set.id }).moduleID)
    }

    @concurrent func testTranslationImportBeforeFirstNotesListing() async throws {
        let store = try registryStore([.notes, .translation])
        try await store.phone.library.createEditableModule(kind: .notes, name: "Study")
        try await store.phone.load()
        XCTAssertNil(store.phone.editableNotes)
        let inventory = try ModuleSyncManager(database: store).translationImportLibrary()
        XCTAssertTrue(inventory.otherModuleIDs.contains("study"))
    }

    @concurrent func testClaimedNotesDraftLeavesIDToCore() async throws {
        let store = try registryStore([.notes])
        try await store.phone.library.createEditableModule(kind: .notes, name: "Study")
        let draft = CreateModuleView.Draft(type: .notes, name: "Study", description: "")
        XCTAssertEqual(draft.module.id, "study")
        let created = try await store.createNotesModule(draft.module)
        XCTAssertNotEqual(created, "study")
        XCTAssertEqual(try store.registry.getModule(id: created)?.name, "Study")
    }

    @concurrent func testColdRegistryRefusesSynchronousMainThreadLookups() async throws {
        let store = try registryStore([.notes])
        try await MainActor.run {
            let registry = store.registry
            let check: (Error) -> Void = {
                XCTAssertEqual($0 as? PhoneLibrary.ReadError, .notesNotLoaded)
            }
            XCTAssertThrowsError(try registry.getModule(id: "study")) { check($0) }
            XCTAssertThrowsError(try registry.contains(id: "study")) { check($0) }
            XCTAssertThrowsError(try registry.allIDs()) { check($0) }
            XCTAssertNil(store.phone.editableNotes)
        }
    }

    @concurrent func testLoadedRegistryRejectsMainThreadLookupsBeforeReading() async throws {
        let store = try registryStore([.notes])
        try await store.phone.refreshEditableNotes()
        _ = try store.phone.installedModules()
        let registry = store.registry
        XCTAssertFalse(try registry.contains(id: "missing"))
        try await MainActor.run {
            let check: (Error) -> Void = {
                XCTAssertEqual($0 as? PhoneLibrary.ReadError, .mainThread)
            }
            XCTAssertThrowsError(try registry.getModule(id: LampSyncLocalDeletion.notesCollectionID)) { check($0) }
            XCTAssertThrowsError(try registry.contains(id: "missing")) { check($0) }
            XCTAssertThrowsError(try registry.allIDs()) { check($0) }
        }
    }

    private final class ListingStore: ModuleDatabase {
        @MainActor var posts = 0
        @MainActor var onPost: (() -> Void)?
        @MainActor override func notifyNotesListChanged() {
            posts += 1
            onPost?()
        }
    }

    @concurrent private func listingStore() async throws -> ListingStore {
        // Claim after opening so the automatic launch listing cannot race the test.
        let phone = try makeLibrary()
        let url = phone.library.rootURL.deletingLastPathComponent().appendingPathComponent("modules.db")
        let store = try ListingStore(at: url, phone: phone)
        try store.write { try store.recordClaim(.notes, in: $0) }
        return store
    }

    @MainActor func testNotesListPostsOnlyOnChange() async throws {
        let store = try await listingStore()
        await store.refreshNotesList()
        await store.refreshNotesList()
        XCTAssertEqual(store.posts, 1)
        try await store.phone.library.createEditableModule(kind: .notes, name: "Study")
        await store.refreshNotesList()
        await store.refreshNotesList()
        XCTAssertEqual(store.posts, 2)
    }

    @MainActor func testFirstNotesLookupPostsItsListing() async throws {
        let store = try await listingStore()
        let posted = expectation(description: "The cold lookup notified the picker")
        store.onPost = { posted.fulfill() }
        let found = try await Task.detached { try store.registry.contains(id: "notes") }.value
        XCTAssertTrue(found)
        await fulfillment(of: [posted], timeout: 5)
        XCTAssertEqual(store.posts, 1)
    }

    @MainActor func testPickerWaitsForListingThenFallsBackOnlyForMissingSelection() async throws {
        let store = try await listingStore()
        let module = try await store.phone.library.createEditableModule(kind: .notes, name: "Study")
        var selected = module.id
        let selection = Binding(get: { selected }, set: { selected = $0 })
        let pane = NotesPane()
        await pane.loadModules(from: store, selection: selection)
        XCTAssertTrue(pane.modules.isEmpty)
        XCTAssertEqual(selected, module.id)
        XCTAssertEqual(store.posts, 1)
        await pane.loadModules(from: store, selection: selection)
        XCTAssertEqual(pane.modules.map(\.name), ["My Notes", "Study"])
        XCTAssertEqual(selected, module.id)
        selected = "gone"
        await pane.loadModules(from: store, selection: selection)
        XCTAssertEqual(selected, LampSyncLocalDeletion.notesCollectionID)
        let accented = NotesModulePicker(rows: [("notes", "My Notes"), ("café", "Study")])
        XCTAssertEqual(accented.fallback(for: "cafe\u{301}"), "notes")
    }

    @concurrent func testConcurrentContainsSharesFirstNotesLoad() async throws {
        let count = 8
        let waiting = DispatchGroup()
        for _ in 0..<count { waiting.enter() }
        let loads = OSAllocatedUnfairLock(initialState: 0)
        let phone = try makeLibrary(loadNotes: {
            loads.withLock { $0 += 1 }
            // Keep the snapshot cold until every caller has chosen its refresh.
            XCTAssertEqual(waiting.wait(timeout: .now() + 5), .success)
            return []
        }, onNotesWait: { waiting.leave() })
        let store = try registryStore([.notes], phone: phone)
        _ = try phone.installedModules()
        let finished = expectation(description: "All lookups returned")
        finished.expectedFulfillmentCount = count
        for _ in 0..<count {
            // These synchronous waits must not exhaust the cooperative pool.
            Thread.detachNewThread {
                defer { finished.fulfill() }
                do {
                    let found = try store.registry.contains(id: LampSyncLocalDeletion.notesCollectionID)
                    XCTAssertTrue(found)
                } catch {
                    XCTFail("Lookup failed: \(error)")
                }
            }
        }
        await fulfillment(of: [finished], timeout: 10)
        XCTAssertEqual(loads.withLock { $0 }, 1)
    }

    @concurrent func testFailedFirstNotesListingRejectsLookup() async throws {
        let store = try registryStore([.notes])
        let file = store.phone.library.rootURL.appendingPathComponent("UserData.sqlite")
        try FileManager.default.createDirectory(at: file, withIntermediateDirectories: true)
        XCTAssertThrowsError(try store.registry.allIDs()) {
            XCTAssertEqual($0 as? PhoneLibrary.ReadError, .notesNotLoaded)
        }
        XCTAssertNil(store.phone.editableNotes)
        try FileManager.default.removeItem(at: file)
        XCTAssertTrue(try store.registry.allIDs().contains(LampSyncLocalDeletion.notesCollectionID))
    }

    /// They are shown once notes have moved. Their IDs are taken already.
    @concurrent func testUnclaimedRegistryShowsNoLibraryNotesButCountsTheirIDs() async throws {
        let store = try registryStore([])
        let registry = store.registry
        XCTAssertFalse(try registry.contains(id: "study"))
        try await store.phone.library.createEditableModule(kind: .notes, name: "Study")
        try await store.phone.library.createEditableModule(kind: .devotional, name: "Journal")
        for id in ["study", "journal", LampSyncLocalDeletion.notesCollectionID, WritingCollection.id] {
            XCTAssertTrue(try registry.contains(id: id), id)
            XCTAssertNil(try registry.getModule(id: id), id)
        }
        XCTAssertEqual(try registry.getAllModules().map(\.id), [])
        for type in ModuleType.allCases { XCTAssertEqual(try registry.getAllModules(type: type).map(\.id), [], "\(type)") }
        // A list from before the claim could hide what the claim brings.
        XCTAssertNil(store.phone.editableNotes)
        XCTAssertNil(store.phone.editableWriting)
        try await MainActor.run {
            XCTAssertThrowsError(try registry.contains(id: "study")) { XCTAssertEqual($0 as? PhoneLibrary.ReadError, .mainThread) }
        }
    }

    /// An ID that can't be looked for is never free.
    @concurrent func testUnreadableUnclaimedNotesFreeNoID() async throws {
        let store = try registryStore([])
        let file = store.phone.library.rootURL.appendingPathComponent("UserData.sqlite")
        try FileManager.default.createDirectory(at: file, withIntermediateDirectories: true)
        XCTAssertThrowsError(try store.registry.contains(id: "study"))
        XCTAssertThrowsError(try store.registry.allIDs())
        try FileManager.default.removeItem(at: file)
        XCTAssertFalse(try store.registry.contains(id: "study"))
    }

    /// Core puts one Bible over another by its ID, so a Bible's own is never
    /// another module's to avoid.
    @concurrent func testBibleImportAvoidsEveryOtherKindsFiles() async throws {
        let store = try registryStore([.translation])
        for (json, id) in [(UserModulesFixture.practice, "practice"), (UserModulesFixture.translation, "HEB1")] {
            let url = store.phone.library.rootURL.deletingLastPathComponent().appendingPathComponent("\(id).lamp")
            _ = try LampModuleCompiler().compile(data: Data(json.utf8), sourceFilename: "\(id).json", destinationURL: url)
            _ = try await store.phone.conversionLibrary.install(from: url)
        }
        try await store.phone.load()
        let inventory = try ModuleSyncManager(database: store).translationImportLibrary()
        XCTAssertTrue(inventory.otherModuleIDs.contains("practice"))
        XCTAssertFalse(inventory.otherModuleIDs.contains("HEB1"))
        XCTAssertTrue(inventory.replaceableTranslationIDs.contains("HEB1"))
    }

    /// A Bible replaces only the one it's said to. An ID made up as its own
    /// is held by something else is no other Bible's.
    func testAnImportedBibleNeverTakesAnotherBiblesID() {
        func chosen(_ bibles: Set<String>, _ others: Set<String>) -> LampTranslationImportDestination {
            ModuleSyncManager.TranslationImportLibrary(
                replaceableTranslationIDs: bibles, otherModuleIDs: others, abbreviationsByTranslationID: [:], namesByTranslationID: [:]
            ).destination(abbreviation: "ABC")
        }
        let own = chosen([], []).moduleID
        let second = chosen([], [own]).moduleID
        XCTAssertNotEqual(second, own)
        let third = chosen([second], [own])
        XCTAssertFalse([own, second].contains(third.moduleID), third.moduleID)
        XCTAssertNil(third.replacedModuleID)
        // Its own earlier import is replaced, and said to be.
        XCTAssertEqual(chosen([own, second], []).replacedModuleID, own)
    }

    func testOnlySuccessfulNotesRefreshSupersedesAnOlderLoad() async throws {
        let phone = try makeLibrary()
        let first = try await phone.refreshEditableNotes {
            do {
                try await phone.refreshEditableNotes { throw CocoaError(.fileReadUnknown) }
                XCTFail("Expected the newer listing to fail")
            } catch CocoaError.fileReadUnknown {}
            XCTAssertNil(phone.editableNotes)
            return []
        }
        XCTAssertTrue(first)
        XCTAssertEqual(phone.editableNotes, [])
        let module = try await phone.library.createEditableModule(kind: .notes, name: "Study")
        let stale = try await phone.refreshEditableNotes {
            let unchanged = try await phone.refreshEditableNotes { [] }
            XCTAssertFalse(unchanged)
            return [module]
        }
        XCTAssertFalse(stale)
        XCTAssertEqual(phone.editableNotes, [])
    }

    func testLoadMissingRoot() async throws {
        let phone = try makeLibrary()
        XCTAssertNil(phone.installedModuleFiles)
        let root = phone.library.rootURL
        XCTAssertFalse(FileManager.default.fileExists(atPath: root.path))
        try await phone.load()
        XCTAssertEqual(phone.installedModuleFiles, [])
        let children = try FileManager.default.contentsOfDirectory(atPath: root.path)
        XCTAssertEqual(children.sorted(), ["Databases", "Modules"])
    }

    func testRemoveRefusesSameIDOfAnotherKind() async throws {
        let phone = try makeLibrary()
        try await install("start", in: phone)
        try await phone.load()
        let file = try XCTUnwrap(phone.installedModuleFiles?.first)
        do {
            try await phone.remove(moduleID: "start", kind: .quiz)
            XCTFail("Removed a plan as a quiz")
        } catch LampLibraryError.moduleNotFound("start") {}
        XCTAssertTrue(FileManager.default.fileExists(atPath: file.fileURL.path))
        XCTAssertEqual(try name("start", in: phone), "Plan start")
    }

    func testReadCompiledPlan() async throws {
        let phone = try makeLibrary()
        XCTAssertFalse(phone.library === phone.conversionLibrary)
        try await install("start", in: phone)
        try await phone.load()
        XCTAssertEqual(phone.installedModuleFiles?.map { $0.module.id }, ["start"])
        XCTAssertEqual(try name("start", in: phone), "Plan start")
        XCTAssertThrowsError(try phone.read(moduleID: "start", kind: .quiz) { _ in XCTFail() })
    }

    func testReadRefusesMainThread() async throws {
        let phone = try makeLibrary(isMainThread: { true })
        try await install("start", in: phone)
        try await phone.load()
        XCTAssertThrowsError(try phone.installedModules()) {
            XCTAssertEqual($0 as? PhoneLibrary.ReadError, .mainThread)
        }
        XCTAssertThrowsError(try phone.read(moduleID: "start", kind: .plan) { _ in XCTFail() }) {
            XCTAssertEqual($0 as? PhoneLibrary.ReadError, .mainThread)
        }
        XCTAssertThrowsError(try phone.readForListing(moduleID: "start", kind: .plan, { _ in () }, ifUnavailable: {})) {
            XCTAssertEqual($0 as? PhoneLibrary.ReadError, .mainThread)
        }
    }

    func testInstalledModulesStartsFirstLoad() async throws {
        let phone = try makeLibrary()
        try await install("start", in: phone)
        XCTAssertNil(phone.installedModuleFiles)
        XCTAssertEqual(try phone.installedModules().map { $0.module.id }, ["start"])
        XCTAssertEqual(phone.installedModuleFiles?.map { $0.module.id }, ["start"])
    }

    func testReadStartsFirstLoad() async throws {
        let phone = try makeLibrary()
        try await install("start", in: phone)
        XCTAssertEqual(try name("start", in: phone), "Plan start")
    }

    func testDatabaseURLMatchesCoreInstall() async throws {
        let phone = try makeLibrary()
        try await install("start", in: phone)
        let files = try await phone.library.installedModuleFiles()
        let file = try XCTUnwrap(files.first)
        let databases = phone.library.rootURL.appendingPathComponent("Databases")
        let urls = try FileManager.default.contentsOfDirectory(at: databases, includingPropertiesForKeys: nil)
        let paths = urls.filter { $0.pathExtension == "sqlite" }.map { $0.standardizedFileURL.path }
        XCTAssertEqual(paths, [try XCTUnwrap(phone.library.installedDatabaseURL(moduleID: file.module.id)).standardizedFileURL.path])
    }

    func testLoadOnlyStatsListedFiles() async throws {
        let phone = try makeLibrary()
        try await install("start", in: phone)
        let files = try await phone.library.installedModuleFiles()
        let file = try XCTUnwrap(files.first)
        let database = try XCTUnwrap(phone.library.installedDatabaseURL(moduleID: file.module.id))
        for url in [file.fileURL, database] {
            try FileManager.default.setAttributes([.posixPermissions: 0], ofItemAtPath: url.path)
            XCTAssertThrowsError(try FileHandle(forReadingFrom: url))
        }
        try await phone.load { files }
        XCTAssertEqual(phone.installedModuleFiles, files)
        #if DEBUG
        XCTAssertTrue(phone.cachedModuleIDs.isEmpty)
        #endif
    }

    func testOutsideArchiveIsSkippedAndDatabaseStaysUnderRoot() async throws {
        let phone = try makeLibrary()
        let other = try makeLibrary()
        for library in [phone, other] { try await install("start", in: library) }
        let files = try await other.library.installedModuleFiles()
        let file = try XCTUnwrap(files.first)
        let database = try XCTUnwrap(phone.library.installedDatabaseURL(moduleID: file.module.id))
        XCTAssertEqual(database.deletingLastPathComponent().standardizedFileURL.path,
                       phone.library.rootURL.appendingPathComponent("Databases").standardizedFileURL.path)
        try await phone.load { files }
        XCTAssertEqual(phone.installedModuleFiles, [])
    }

    func testPartialLoadKeepsGoodModule() async throws {
        let phone = try makeLibrary()
        for id in ["bad", "good"] { try await install(id, in: phone) }
        let files = try await phone.library.installedModuleFiles()
        let bad = try XCTUnwrap(files.first { $0.module.id == "bad" })
        try FileManager.default.removeItem(at: try XCTUnwrap(phone.library.installedDatabaseURL(moduleID: bad.module.id)))
        try await phone.load { files }
        XCTAssertEqual(phone.installedModuleFiles?.map { $0.module.id }, ["good"])
        XCTAssertEqual(try name("good", in: phone), "Plan good")
    }

    func testNewerFailureDoesNotSuppressOlderSuccess() async throws {
        let phone = try makeLibrary()
        try await install("start", in: phone)
        try await phone.load {
            let files = try await phone.library.installedModuleFiles()
            do {
                try await phone.load { throw CocoaError(.fileReadNoPermission) }
                XCTFail("The newer load should fail")
            } catch let error as CocoaError {
                XCTAssertEqual(error.code, .fileReadNoPermission)
            }
            return files
        }
        XCTAssertEqual(phone.installedModuleFiles?.map { $0.module.id }, ["start"])
    }

    func testNewerSuccessSupersedesOlderListing() async throws {
        let phone = try makeLibrary()
        try await install("start", in: phone)
        try await phone.load {
            let files = try await phone.library.installedModuleFiles()
            try await phone.load { [] }
            return files
        }
        XCTAssertEqual(phone.installedModuleFiles, [])
    }

    func testReinstallReadsReplacementWithoutReload() async throws {
        let phone = try makeLibrary()
        try await install("start", in: phone)
        try await phone.load()
        XCTAssertEqual(try name("start", in: phone), "Plan start")
        try await install("start", title: "Revised", in: phone)
        XCTAssertEqual(try name("start", in: phone), "Revised")
        XCTAssertEqual(try name("start", in: phone), "Revised")
    }

    func testReplacementOfDifferentKindRefusesStalePlanRead() async throws {
        let phone = try makeLibrary()
        try await install("start", in: phone)
        XCTAssertEqual(try name("start", in: phone), "Plan start")
        let plans = try phone.installedModules()
        try await phone.conversionLibrary.remove(moduleID: "start")
        let quiz = """
            {"meta":{"schemaVersion":"1.0","id":"start","type":"quiz","planId":"P","name":"Quiz",
                     "ageGroups":[{"id":"adult","label":"Adult","ageRange":"18+"}]},
             "days":[{"day":1,"readings":[{"sv":1001001,"ev":1001999,"quizzes":{"adult":[{
               "question":{"text":"Who?"},"answer":"God.","theme":"doctrine","christFocused":false,"references":[1001001]
             }]}}]}]}
            """
        try await installJSON(quiz, id: "start", in: phone)
        XCTAssertThrowsError(try phone.read(moduleID: "start", kind: .plan) { _ in XCTFail() }) {
            XCTAssertEqual($0 as? LampLibraryError, .moduleNotFound("start"))
        }
        // Simulate replacement between fetching the metadata and statting the files.
        try await phone.load { plans }
        XCTAssertEqual(phone.installedModuleFiles, plans)
        XCTAssertThrowsError(try phone.read(moduleID: "start", kind: .plan) { _ in XCTFail() }) {
            XCTAssertEqual($0 as? LampLibraryError, .moduleNotFound("start"))
        }
        try await phone.load()
        try phone.read(moduleID: "start", kind: .quiz) { _ in }
    }

    #if DEBUG
    func testConcurrentReadsShareOneConnectionPerModule() async throws {
        let phone = try makeLibrary()
        for id in ["first", "second"] { try await install(id, in: phone) }
        try await withThrowingTaskGroup(of: Void.self) { group in
            for index in 0..<24 {
                let id = index.isMultiple(of: 2) ? "first" : "second"
                group.addTask {
                    let value = try phone.read(moduleID: id, kind: .plan) { db in
                        try String.fetchOne(db, sql: "SELECT name FROM plans")
                    }
                    XCTAssertEqual(value, "Plan \(id)")
                }
            }
            try await group.waitForAll()
        }
        XCTAssertEqual(phone.openCount, 2)
    }

    func testReloadKeepsOnlySurvivingReaders() async throws {
        let phone = try makeLibrary()
        for id in ["first", "second"] { try await install(id, in: phone) }
        for id in ["first", "second"] { _ = try name(id, in: phone) }
        try await phone.conversionLibrary.remove(moduleID: "second")
        try await phone.load()
        XCTAssertEqual(phone.cachedModuleIDs, ["first"])
        XCTAssertEqual(try name("first", in: phone), "Plan first")
        XCTAssertEqual(phone.openCount, 2)
    }

    func testCannotOpenReplacementDropsReader() async throws {
        let phone = try makeLibrary()
        try await install("start", in: phone)
        _ = try name("start", in: phone)
        let file = try XCTUnwrap(phone.installedModuleFiles?.first)
        let database = try XCTUnwrap(phone.library.installedDatabaseURL(moduleID: file.module.id))
        try FileManager.default.setAttributes([.posixPermissions: 0], ofItemAtPath: database.path)
        XCTAssertThrowsError(try name("start", in: phone)) {
            XCTAssertEqual($0 as? LampLibraryError, .moduleNotFound("start"))
        }
        XCTAssertTrue(phone.cachedModuleIDs.isEmpty)
    }

    func testRemovalDuringOpenDropsReader() async throws {
        let phone = try makeLibrary()
        try await install("start", in: phone)
        _ = try name("start", in: phone)
        let file = try XCTUnwrap(phone.installedModuleFiles?.first)
        try await install("start", title: "Revised", in: phone)
        phone.afterOpen.withLock { hook in
            hook = { try FileManager.default.removeItem(at: file.fileURL) }
        }
        XCTAssertThrowsError(try name("start", in: phone)) {
            XCTAssertEqual($0 as? LampLibraryError, .moduleNotFound("start"))
        }
        XCTAssertTrue(phone.cachedModuleIDs.isEmpty)
    }
    #endif

    func testLogCaseOmitsFilePath() {
        let error = NSError(domain: NSPOSIXErrorDomain, code: Int(ENOENT),
                            userInfo: [NSFilePathErrorKey: "/private/example"])
        XCTAssertEqual(PhoneLibrary.errorCase(error), "POSIX \(ENOENT)")
        XCTAssertEqual(PhoneLibrary.errorCase(LampLibraryError.moduleNotFound("/private/example")),
                       "LampLibraryError.moduleNotFound")
    }

    #if DEBUG
    func testEvictsLeastRecentlyUsedAndReopens() async throws {
        let phone = try makeLibrary()
        for id in ["first", "second", "third"] { try await install(id, in: phone) }
        try await phone.load()
        for id in ["first", "second", "first", "third"] {
            XCTAssertEqual(try name(id, in: phone), "Plan \(id)")
        }
        XCTAssertEqual(phone.cachedModuleIDs, ["first", "third"])
        XCTAssertEqual(try name("second", in: phone), "Plan second")
        XCTAssertEqual(phone.cachedModuleIDs, ["third", "second"])
    }

    func testRemovalDropsOpenReader() async throws {
        let phone = try makeLibrary()
        try await install("start", in: phone)
        try await phone.load()
        XCTAssertEqual(try name("start", in: phone), "Plan start")
        XCTAssertEqual(phone.cachedModuleIDs, ["start"])
        try await phone.conversionLibrary.remove(moduleID: "start")
        XCTAssertThrowsError(try name("start", in: phone)) {
            XCTAssertEqual($0 as? LampLibraryError, .moduleNotFound("start"))
        }
        XCTAssertTrue(phone.cachedModuleIDs.isEmpty)
        try await phone.load()
        XCTAssertEqual(phone.installedModuleFiles, [])
        XCTAssertThrowsError(try name("start", in: phone))
    }
    #endif
}

import AVFoundation
import UIKit
import GRDB
import LampCore
import LampModuleKit
import XCTest
import os
@testable import Lamp_Bible

final class WritingStoreTests: XCTestCase {
    private let exports = OSAllocatedUnfairLock(initialState: [Task<Void, Never>]())

    private func finishExports() async {
        for task in exports.withLock({ $0 }) { await task.value }
    }

    private func fixture() throws -> WritingStore {
        let database = try UserModulesFixture.empty(in: self)
        try database.saveModule(Module(id: "journal", type: .devotional, name: "Journal",
                                       filePath: "journal.lamp", isEditable: true))
        let manager = ModuleSyncManager(database: database)
        addTeardownBlock { [load = manager.initialConflictLoad] in await load?.value }
        addTeardownBlock { [self] in await finishExports() }
        var store = WritingStore(database: database, manager: manager)
        store.didScheduleExport = { [exports] task in exports.withLock { $0.append(task) } }
        return store
    }

    @discardableResult
    private func insert(
        _ id: String, in store: WritingStore, title: String = "Morning", date: String? = nil, second: Int? = 42
    ) throws -> DevotionalEntry {
        var row = DevotionalEntry(id: id, moduleId: "journal", monthDay: date, tags: ["quiet", "day"],
                                  title: title, content: "One alpha beta gamma three.", lastModified: second)
        row.lastModified = second
        row.category = "Study"
        try store.database.write { try row.insert($0) }
        return row
    }

    @MainActor private func operations(_ store: WritingStore) -> [(String, @MainActor () async throws -> Void)] {
        [
            ("writing", { _ = try await store.writing(id: "abc", in: "journal") }),
            ("held", { _ = try await store.held(spelled: "ABC") }),
            ("storedSecond", { _ = try await store.storedSecond(id: "abc") }),
            ("titles", { _ = try await store.titles() }),
            ("list", { _ = try await store.list(moduleId: "journal", sort: .titleAZ) }),
            ("all", { _ = try await store.all(moduleId: "journal") }),
            ("usedCategories", { _ = try await store.usedCategories() }),
            ("ensureMyWriting", { try await store.ensureMyWriting() }),
        ]
    }

    @MainActor func testEveryReadRunsOffMain() async throws {
        var store = try fixture()
        await store.manager.initialConflictLoad?.value
        let threads = OSAllocatedUnfairLock(initialState: [Bool]())
        let probes = OSAllocatedUnfairLock(initialState: 0)
        store.afterRead = { probes.withLock { $0 += 1 } }
        try store.database.write { db in
            db.trace { _ in threads.withLock { $0.append(Thread.isMainThread) } }
        }
        defer { try? store.database.write { $0.trace() } }
        for (name, read) in operations(store) {
            threads.withLock { $0.removeAll() }
            probes.withLock { $0 = 0 }
            try await read()
            let calls = threads.withLock { $0 }
            XCTAssertFalse(calls.isEmpty, name)
            XCTAssertFalse(calls.contains(true), name)
            XCTAssertEqual(probes.withLock { $0 }, 1, name)
        }
    }

    @MainActor func testClaimRefusesEveryReadWithoutCommitting() async throws {
        let store = try fixture()
        await store.manager.initialConflictLoad?.value
        try insert("abc", in: store)
        try store.database.write { try store.database.recordClaim(.devotional, in: $0) }
        let observer = try DatabaseQueue(path: store.database.fileURL.path)
        func version() throws -> Int {
            try observer.read { try XCTUnwrap(Int.fetchOne($0, sql: "PRAGMA data_version")) }
        }
        let before = try version()
        for (name, read) in operations(store) {
            do {
                try await read()
                XCTFail("Allowed \(name)")
            } catch {
                XCTAssertEqual(error as? ModuleDatabase.PersonalWriteError, .claimed(.devotional), name)
            }
            XCTAssertEqual(try version(), before, name)
        }
    }

    func testHeldAndLinkedWritingPreferExactSpelling() async throws {
        let store = try fixture()
        try insert("abc", in: store)
        let lower = try await store.held(spelled: "ABC")
        XCTAssertEqual(lower?.id, "abc")
        let link = await LinkedWriting.load(id: "ABC", opensAssistant: true, store: store)
        XCTAssertEqual(link?.id, "abc")
        XCTAssertEqual(link?.moduleId, "journal")
        XCTAssertEqual(link?.opensAssistant, true)
        try insert("ABC", in: store)
        let exact = try await store.held(spelled: "abc")
        let upper = try await store.held(spelled: "Abc")
        let absent = try await store.held(spelled: "gone")
        XCTAssertEqual(exact?.id, "abc")
        XCTAssertEqual(upper?.id, "ABC")
        XCTAssertNil(absent)
    }

    func testNullSecondStaysNil() async throws {
        let store = try fixture()
        try insert("abc", in: store, second: nil)
        let row = try await store.writing(id: "abc", in: "another")
        XCTAssertEqual(row?.id, "abc")
        let second = try await store.storedSecond(id: "abc")
        XCTAssertNil(second)
    }

    func testTitlesAndDecksWhenTitlesFail() async throws {
        let store = try fixture()
        try insert("abc", in: store)
        let titles = try await store.titles()
        XCTAssertEqual(titles, ["ABC": "Morning"])
        let decks = PresentationDeckStorage(documentsURL: store.database.documentsURL)
        for id in ["abc", "gone"] {
            var deck = LampPresentationDeck.starter(title: id, source: .init(kind: .devotional, id: id))
            deck.id = id
            try decks.syncedStore.save(deck)
        }
        let listed = await DeckLibraryView.listing(decks, store: store)
        XCTAssertEqual(listed.entries.map(\.id), ["abc"])
        try store.database.write { try store.database.recordClaim(.devotional, in: $0) }
        let fallback = await DeckLibraryView.listing(decks, store: store)
        XCTAssertEqual(Set(fallback.entries.map(\.id)), ["abc", "gone"])
        XCTAssertNil(fallback.titles)
    }

    func testListMatchesStorageForEverySort() async throws {
        let store = try fixture()
        try insert("a", in: store, title: "Zulu", date: "2025-01-01")
        try insert("b", in: store, title: "Alpha", date: "2025-01-01", second: 44)
        try insert("c", in: store, title: "Middle", second: 43)
        let storage = DevotionalStorage(database: store.database)
        // Block IDs are fresh on each decode and aren't part of the stored writing.
        let encoder = JSONEncoder()
        encoder.outputFormatting = .sortedKeys
        for sort in DevotionalSortOption.allCases {
            let list = try await store.list(moduleId: "journal", sort: sort)
            let expected = try storage.getDevotionalsForList(moduleId: "journal", sort: sort)
            XCTAssertEqual(try encoder.encode(list.writings), try encoder.encode(expected), sort.rawValue)
            XCTAssertEqual(list.tags, try storage.getAllTags(moduleId: "journal"))
            XCTAssertEqual(list.categories, try storage.getUsedCategories(moduleId: "journal"))
        }
        let rows = try await store.all(moduleId: "journal")
        XCTAssertEqual(rows.map(\.id), ["c", "b", "a"])
        let categories = try await store.usedCategories()
        XCTAssertEqual(categories, try storage.getUsedCategories())
    }

    @MainActor func testAgentStampAndUnreadableSend() async throws {
        let store = try fixture()
        let row = try insert("abc", in: store)
        let stamp = await AgentRemoteWritingStamp.current(writingID: "abc", store: store)
        XCTAssertEqual(stamp?.revision, 42)
        XCTAssertEqual(stamp?.digest, LampAgentRemoteWritingRevision.digest(of: row.writingFileRow(moduleID: "journal")))
        let missing = await AgentRemoteWritingStamp.current(writingID: "gone", store: store)
        XCTAssertNil(missing)
        let sent = await AgentRemoteWritingStamp.sendIfReadable(writingID: "gone", store: store) { _, _ in
            XCTFail("Sent without a stamp")
            return true
        }
        XCTAssertNil(sent)
    }

    @MainActor func testCarryRejectsAMovedSecond() async throws {
        let store = try fixture()
        let id = UUID().uuidString
        try insert(id, in: store)
        let marks = LampWritingReviewStore(rootURL: store.database.documentsURL)
        let previous = "One alpha beta gamma three."
        try marks.save(LampWritingReview(writingID: id).markingAssistantChange(from: "One two three.", to: previous))
        let before = try marks.review(writingID: id)
        try store.database.write {
            try $0.execute(sql: "UPDATE devotional_entries SET last_modified = 43 WHERE id = ?", arguments: [id])
        }
        let carry = WritingReviewMarks.saves.reserveCarry(for: id)
        WritingReviewMarks.carry(
            carry, for: id, from: previous, to: "One alpha mine beta gamma three.", savedAs: 42, in: marks,
            storedRevision: WritingReviewMarks.revisionReader(store),
            onWrite: { XCTFail("Carried over a newer version") }
        )
        await WritingReviewMarks.work.drained()
        XCTAssertEqual(try marks.review(writingID: id), before)
    }

    private func draft(_ title: String = "Edited", id: String = "abc") -> Devotional {
        Devotional(meta: DevotionalMeta(id: id, title: title, created: 1, lastModified: 42),
                   markdownContent: "Text of \(title)")
    }

    func testAppMediaFolderKeepsTheDocumentsLayout() {
        let documents = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
        let folder = WritingStore.shared.mediaFolder(writingId: "morning", moduleId: "journal")
        XCTAssertEqual(folder.standardizedFileURL.path,
                       documents.appendingPathComponent("WritingMedia/journal/morning").standardizedFileURL.path)
    }

    func testMediaUsesOnlyFixtureDocumentsBeforeAndAfterClaim() async throws {
        let store = try fixture()
        await store.manager.initialConflictLoad?.value
        let root = store.database.documentsURL
        let id = "media-" + UUID().uuidString
        let folder = root.appendingPathComponent("WritingMedia/journal/\(id)")
        let real = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("WritingMedia/journal/\(id)")
        defer { XCTAssertFalse(FileManager.default.fileExists(atPath: real.path)) }
        guard store.mediaFolder(writingId: id, moduleId: "journal").standardizedFileURL.path
                == folder.standardizedFileURL.path else { return XCTFail("Wrong fixture media root") }
        try store.ensureMediaFolder(writingId: id, moduleId: "journal")
        XCTAssertTrue(FileManager.default.fileExists(atPath: folder.path))
        let image = UIGraphicsImageRenderer(size: CGSize(width: 2, height: 2)).image { _ in }
        let picture = try store.saveImage(image, id: "pic", writingId: id, moduleId: "journal")
        let file = folder.appendingPathComponent(picture.filename)
        XCTAssertNotNil(UIImage(contentsOfFile: file.path))
        XCTAssertEqual(store.mediaURL(for: picture, writingId: id, moduleId: "journal"), file)

        try insert(id, in: store)
        let importer = try await store.importStore(newWritingsInto: "journal")
        let name = try importer.storeImportedMedia(from: file, writingID: id)
        let imported = folder.appendingPathComponent(name)
        XCTAssertEqual(try Data(contentsOf: imported), try Data(contentsOf: file))
        try importer.removeImportedMedia(writingID: id, filename: name)
        XCTAssertFalse(FileManager.default.fileExists(atPath: imported.path))

        try store.database.write { try store.database.recordClaim(.devotional, in: $0) }
        XCTAssertEqual(store.mediaURL(for: picture, writingId: id, moduleId: "journal"), file)
        let source = root.appendingPathComponent("source.wav")
        do {
            let format = try XCTUnwrap(AVAudioFormat(standardFormatWithSampleRate: 8000, channels: 1))
            let buffer = try XCTUnwrap(AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 800))
            buffer.frameLength = 800
            buffer.floatChannelData?[0].update(repeating: 0, count: 800)
            try AVAudioFile(forWriting: source, settings: format.settings).write(from: buffer)
        }
        let audio = try store.saveAudio(from: source, id: "clip", writingId: id, moduleId: "journal")
        let ref = try await audio.withMetadata()
        XCTAssertEqual(ref.waveform?.count, 100)
        XCTAssertGreaterThan(try XCTUnwrap(ref.duration), 0)
        let clip = folder.appendingPathComponent("clip.wav")
        XCTAssertEqual(store.mediaURL(for: ref, writingId: id, moduleId: "journal"), clip)
        XCTAssertEqual(try Data(contentsOf: clip), try Data(contentsOf: source))
        try FileManager.default.removeItem(at: clip)
        XCTAssertNil(store.mediaURL(for: ref, writingId: id, moduleId: "journal"))
    }

    func testKeptCopyTakesBackOnlyAddedMediaWhenSaveRefused() async throws {
        var store = try fixture()
        let edits = draft(id: UUID().uuidString)
        let module = "journal"
        let source = store.mediaFolder(writingId: edits.meta.id, moduleId: module)
        let expected = store.database.documentsURL.appendingPathComponent("WritingMedia/journal/\(edits.meta.id)")
        guard source.standardizedFileURL.path == expected.standardizedFileURL.path else {
            return XCTFail("Wrong kept-copy media root")
        }
        try store.ensureMediaFolder(writingId: edits.meta.id, moduleId: module)
        try Data([1]).write(to: source.appendingPathComponent("one.jpg"))
        let kept = await DevotionalView.keepAsCopy(edits, moduleId: module, publishing: false, store: store)
        let first = try XCTUnwrap(kept)
        let folder = store.mediaFolder(writingId: first.id, moduleId: module)
        let original = folder.appendingPathComponent("one.jpg")
        XCTAssertEqual(try Data(contentsOf: original), Data([1]))
        try Data([2]).write(to: source.appendingPathComponent("two.jpg"))
        let added = folder.appendingPathComponent("two.jpg")
        // Move the revision after the early check, while the new picture is in place.
        let writes = OSAllocatedUnfairLock(initialState: 0)
        store.beforeWrite = { [database = store.database] in
            guard writes.withLock({ $0 += 1; return $0 }) == 1 else { return }
            XCTAssertEqual(try Data(contentsOf: added), Data([2]))
            try database.write {
                try $0.execute(sql: "UPDATE devotional_entries SET last_modified = ? WHERE id = ?",
                               arguments: [first.second + 1, first.id])
            }
        }
        let retry = await DevotionalView.keepAsCopy(edits, moduleId: module, over: first, publishing: false, store: store)
        let next = try XCTUnwrap(retry)
        XCTAssertEqual(writes.withLock { $0 }, 2)
        XCTAssertNotEqual(next.id, first.id)
        XCTAssertFalse(FileManager.default.fileExists(atPath: added.path))
        XCTAssertEqual(try Data(contentsOf: original), Data([1]))
        let fresh = store.mediaFolder(writingId: next.id, moduleId: module)
        XCTAssertEqual(try Data(contentsOf: fresh.appendingPathComponent("two.jpg")), Data([2]))
    }

    func testHeldSaveOverItsBaseANewerCopyAndBothKindsOfDeletion() async throws {
        let store = try fixture()
        try insert("abc", in: store)
        let saved = try await store.saveHeld(draft(), moduleId: "journal", over: 42)
        guard case .saved(let second) = saved else { return XCTFail("Expected a save, got \(saved)") }
        XCTAssertGreaterThan(second, 42)
        XCTAssertEqual(try store.database.getDevotionalEntry(id: "abc")?.lastModified, second)
        let stale = try await store.saveHeld(draft("Stale"), moduleId: "journal", over: 42)
        XCTAssertEqual(stale, .newer)
        XCTAssertEqual(try store.database.getDevotionalEntry(id: "abc")?.title, "Edited")

        try store.database.write { db in
            try db.execute(sql: "DELETE FROM devotional_entries WHERE id = 'abc'")
            try ModuleDatabase.recordPersonalDeletion(db, .devotional, "abc", at: Int64(second + 10) * 1_000)
        }
        let restored = try await store.saveHeld(draft("Back"), moduleId: "journal", over: second)
        guard case .putBack(let back) = restored else { return XCTFail("Expected put back, got \(restored)") }
        XCTAssertGreaterThan(back, second + 10)
        XCTAssertEqual(try store.database.getDevotionalEntry(id: "abc")?.title, "Back")

        try await store.delete(id: "abc", moduleId: "journal", copySavedAt: back)
        let deletion = try store.database.personalDeletionLedger().entry(.devotional, "abc")
        let refused = try await store.saveHeld(draft(), moduleId: "journal", over: back)
        XCTAssertEqual(refused, .notStored)
        XCTAssertNil(try store.database.getDevotionalEntry(id: "abc"))
        XCTAssertEqual(try store.database.personalDeletionLedger().entry(.devotional, "abc"), deletion)
    }

    func testChangedKeptCopyIsLeftAloneAndNewSaveFollowsDeletion() async throws {
        let store = try fixture()
        let ahead = 4_000_000_000
        try insert("abc", in: store, second: ahead)
        let refused = try await store.saveKeptCopy(draft(), moduleId: "journal", over: 42)
        XCTAssertNil(refused)
        XCTAssertEqual(try store.database.getDevotionalEntry(id: "abc")?.title, "Morning")
        try await store.delete(id: "abc", moduleId: "journal", copySavedAt: ahead)
        let deletion = try XCTUnwrap(store.database.personalDeletionLedger().entry(.devotional, "abc")?.deletedAt)
        let second = try await store.saveNew(draft(), moduleId: "journal", publishing: false)
        XCTAssertGreaterThan(Int64(second) * 1_000, deletion)
        XCTAssertEqual(try store.database.getDevotionalEntry(id: "abc")?.lastModified, second)
    }

    func testDeleteAfterSyncRemovedTheRowStillNotesTheDisplayedSecond() async throws {
        let store = try fixture()
        try insert("abc", in: store)
        try store.database.write { try $0.execute(sql: "DELETE FROM devotional_entries WHERE id = 'abc'") }
        try await store.delete(id: "abc", moduleId: "journal", copySavedAt: 42)
        let refused = try await store.saveHeld(draft(), moduleId: "journal", over: 42)
        XCTAssertEqual(refused, .notStored)
        XCTAssertNil(try store.database.getDevotionalEntry(id: "abc"))
        let later = try await store.saveHeld(draft(), moduleId: "journal", over: 43)
        guard case .putBack = later else { return XCTFail("Deletion also blocked a later copy") }
    }

    @MainActor private func writes(_ store: WritingStore) -> [(String, @MainActor () async throws -> Void)] {
        let edit = draft()
        let copy = draft(id: "copy")
        let new = draft(id: "new")
        return [
            ("saveHeld", { _ = try await store.saveHeld(edit, moduleId: "journal", over: 42) }),
            ("saveKeptCopy", { _ = try await store.saveKeptCopy(copy, moduleId: "journal", over: 42) }),
            ("saveNew", { _ = try await store.saveNew(new, moduleId: "journal") }),
            ("delete", { try await store.delete(id: "abc", moduleId: "journal", copySavedAt: 42) }),
            ("publish", { try await store.publish(moduleId: "journal") }),
        ]
    }

    @MainActor func testEveryWriteRunsOffMain() async throws {
        var store = try fixture()
        await store.manager.initialConflictLoad?.value
        try insert("abc", in: store)
        try insert("copy", in: store)
        let threads = OSAllocatedUnfairLock(initialState: [Bool]())
        let probes = OSAllocatedUnfairLock(initialState: [Bool]())
        store.beforeWrite = { probes.withLock { $0.append(Thread.isMainThread) } }
        try store.database.write { db in
            db.trace { _ in threads.withLock { $0.append(Thread.isMainThread) } }
        }
        defer { try? store.database.write { $0.trace() } }
        for (name, write) in writes(store) {
            threads.withLock { $0.removeAll() }
            probes.withLock { $0.removeAll() }
            try await write()
            await finishExports()
            let calls = threads.withLock { $0 }
            XCTAssertFalse(calls.isEmpty, name)
            XCTAssertFalse(calls.contains(true), name)
            XCTAssertEqual(probes.withLock { $0 }, [false], name)
        }
    }

    @MainActor func testClaimRefusesEveryWriteBeforeTheProbeWithoutCommitting() async throws {
        var store = try fixture()
        await store.manager.initialConflictLoad?.value
        try insert("abc", in: store)
        try insert("copy", in: store)
        try store.database.write { try store.database.recordClaim(.devotional, in: $0) }
        store.beforeWrite = { XCTFail("Reached the write after the claim") }
        let observer = try DatabaseQueue(path: store.database.fileURL.path)
        func version() throws -> Int {
            try observer.read { try XCTUnwrap(Int.fetchOne($0, sql: "PRAGMA data_version")) }
        }
        let before = try version()
        for (name, write) in writes(store) {
            do {
                try await write()
                XCTFail("Allowed \(name)")
            } catch {
                XCTAssertEqual(error as? ModuleDatabase.PersonalWriteError, .claimed(.devotional), name)
            }
            await finishExports()
            XCTAssertEqual(try version(), before, name)
        }
    }

    private func trackPublications(_ store: WritingStore) throws {
        // The real queue replaces an existing mark. Count each insertion,
        // including duplicates, on the fixture's writer connection.
        try store.database.write { db in
            try db.execute(sql: """
                CREATE TEMP TABLE marks (module_id TEXT);
                CREATE TEMP TRIGGER mark AFTER INSERT ON sync_pending_module_publications
                BEGIN INSERT INTO marks VALUES (NEW.module_id); END;
                """)
        }
    }

    private func publications(_ store: WritingStore) throws -> [String] {
        try store.database.write { try String.fetchAll($0, sql: "SELECT module_id FROM marks") }
    }

    @MainActor func testEachWritePublishesOnceOnlyWhenRequestedAndStored() async throws {
        let store = try fixture()
        await store.manager.initialConflictLoad?.value
        try insert("abc", in: store)
        try insert("copy", in: store)
        try trackPublications(store)
        func check(_ name: String, _ expected: [String]) async throws {
            await finishExports()
            let marks = try store.database.write { db in
                let ids = try String.fetchAll(db, sql: "SELECT module_id FROM marks")
                try db.execute(sql: "DELETE FROM marks")
                return ids
            }
            XCTAssertEqual(marks, expected, name)
        }
        for (name, write) in writes(store) {
            try await write()
            try await check(name, ["journal"])
        }
        _ = try await store.saveHeld(draft(), moduleId: "journal", over: 42)
        _ = try await store.saveHeld(draft(id: "copy"), moduleId: "journal", over: 42)
        _ = try await store.saveKeptCopy(draft(id: "copy"), moduleId: "journal", over: 42)
        let new = try await store.saveNew(draft(), moduleId: "journal", publishing: false)
        let kept = try await store.saveKeptCopy(draft(), moduleId: "journal", over: new, publishing: false)
        XCTAssertNotNil(kept)
        try await check("refusals and unpublished copies", [])
        _ = try await store.saveHeld(draft(id: "absent"), moduleId: "journal", over: 42)
        try await check("put back", ["journal"])
    }

    func testClaimRefusesImportFactory() async throws {
        let store = try fixture()
        await store.manager.initialConflictLoad?.value
        try store.database.write { try store.database.recordClaim(.devotional, in: $0) }
        do {
            _ = try await store.importStore(newWritingsInto: "journal")
            XCTFail("Built an old import store after the claim")
        } catch {
            XCTAssertEqual(error as? ModuleDatabase.PersonalWriteError, .claimed(.devotional))
        }
    }

    func testMarkdownDatesEachDraftAndPublishesOnce() async throws {
        let store = try fixture()
        await store.manager.initialConflictLoad?.value
        try trackPublications(store)
        let markdown = "# Journal\n\n---\n\n## First\n\nOne.\n\n---\n\n## Second\n\nTwo.\n\n---\n\n"
        let before = Int(Date().timeIntervalSince1970)
        let count = try await MarkdownConverter.importDevotionalsFromMarkdown(markdown, moduleId: "journal", store: store)
        await finishExports()
        XCTAssertEqual(count, 2)
        XCTAssertEqual(try publications(store), ["journal"])
        let rows = try await store.all(moduleId: "journal")
        XCTAssertEqual(rows.count, 2)
        let ledger = try store.database.personalDeletionLedger()
        for row in rows {
            let second = try XCTUnwrap(row.lastModified)
            XCTAssertGreaterThanOrEqual(second, before)
            let presence = try XCTUnwrap(ledger.entry(.devotional, row.id)?.presentSince)
            XCTAssertGreaterThanOrEqual(presence, Int64(second) * 1_000)
        }
        let exported = try await MarkdownConverter.exportDevotionalsToMarkdown(moduleId: "journal", store: store)
        XCTAssertEqual(exported, markdown)
    }

    @MainActor func testResetRecordsEachDeletionHereOffMainAndKeepsModule() async throws {
        var store = try fixture()
        await store.manager.initialConflictLoad?.value
        let ids = ["a", "b"]
        for id in ids { try insert(id, in: store) }
        let threads = OSAllocatedUnfairLock(initialState: [Bool]())
        store.beforeWrite = { threads.withLock { $0.append(Thread.isMainThread) } }
        try store.database.write { db in
            db.trace { _ in threads.withLock { $0.append(Thread.isMainThread) } }
        }
        threads.withLock { $0.removeAll() }
        try await store.reset(moduleId: "journal")
        let calls = threads.withLock { $0 }
        try store.database.write { $0.trace() }
        XCTAssertGreaterThan(calls.count, 1)
        XCTAssertFalse(calls.contains(true))
        XCTAssertNotNil(try store.database.registry.getModule(id: "journal"))
        let ledger = try store.database.personalDeletionLedger()
        for id in ids {
            XCTAssertNil(try store.database.getDevotionalEntry(id: id))
            XCTAssertNotNil(ledger.entry(.devotional, id)?.deletedAt)
            let outcome = try await store.saveHeld(draft(id: id), moduleId: "journal", over: 42)
            XCTAssertEqual(outcome, .notStored)
        }
    }

    @MainActor func testOpenWaitsForWholeWriting() async throws {
        var store = try fixture()
        await store.manager.initialConflictLoad?.value
        let rich = Devotional(meta: DevotionalMeta(id: "a", title: "Full"), summary: .plain("Summary"),
                              footnotes: [DevotionalFootnote(id: "one", content: .plain("Note"))],
                              markdownContent: "Body")
        try await store.saveNew(rich, moduleId: "journal", publishing: false)
        let list = try await store.list(moduleId: "journal", sort: .titleAZ)
        let row = try XCTUnwrap(list.writings.first)
        XCTAssertNil(row.footnotes)
        let events = OSAllocatedUnfairLock(initialState: [String]())
        store.afterRead = { events.withLock { $0.append("read") } }
        func show(_ writing: Devotional) {
            events.withLock { $0.append(writing.footnotes?.first?.plainText ?? "row") }
        }
        await DevotionalPickerView.open(row, in: "journal", store: store,
                                        missing: { XCTFail() }, failed: { XCTFail("\($0)") }, show: show)
        XCTAssertEqual(events.withLock { $0 }, ["read", "Note"])
    }

    @MainActor func testMissingWritingRefreshesWithoutOpeningListCopy() async throws {
        let store = try fixture()
        await store.manager.initialConflictLoad?.value
        var refreshed = false
        await DevotionalPickerView.open(draft(), in: "journal", store: store,
                                        missing: { refreshed = true }, failed: { XCTFail("\($0)") },
                                        show: { _ in XCTFail("Opened the list copy") })
        XCTAssertTrue(refreshed)
    }

    @MainActor func testFailedWritingReadReportsErrorWithoutOpeningListCopy() async throws {
        let store = try fixture()
        await store.manager.initialConflictLoad?.value
        try store.database.write { try store.database.recordClaim(.devotional, in: $0) }
        var failure: Error?
        await DevotionalPickerView.open(draft(), in: "journal", store: store,
                                        missing: { XCTFail() }, failed: { failure = $0 },
                                        show: { _ in XCTFail("Opened the list copy") })
        XCTAssertEqual(failure as? ModuleDatabase.PersonalWriteError, .claimed(.devotional))
    }

    @discardableResult
    private func pending(_ ids: [String], in store: WritingStore) throws -> [DevotionalConflict] {
        let conflicts = try ids.map { id in
            let local = draft("Here \(id)", id: id)
            try store.database.saveDevotionalEntry(DevotionalEntry(from: local, moduleId: "journal"))
            return DevotionalConflict(id: id, localEntry: local, cloudEntry: draft("There \(id)", id: id))
        }
        try store.database.replacePendingModuleConflicts(moduleId: "journal", type: .devotional,
                                                         conflicts: conflicts, key: { $0.id })
        return conflicts
    }

    func testWritingConflictsMatchFirstPendingModule() async throws {
        let store = try fixture()
        await store.manager.initialConflictLoad?.value
        try pending(["z", "a"], in: store)
        let expected = try XCTUnwrap(store.database.firstPendingModuleConflicts(type: .devotional, as: DevotionalConflict.self))
        let result = try await store.conflicts(droppingSettled: false)
        let list = try XCTUnwrap(result)
        XCTAssertEqual(list.moduleId, expected.moduleId)
        XCTAssertEqual(list.conflicts.map(\.id), expected.conflicts.map(\.id))
        XCTAssertEqual(list.conflicts.map(\.localEntry), expected.conflicts.map(\.localEntry))
        XCTAssertEqual(list.conflicts.map(\.cloudEntry), expected.conflicts.map(\.cloudEntry))
    }

    @MainActor func testStaleChoiceLeavesNewConflictAndWritingUntouched() async throws {
        let store = try fixture()
        let manager = store.manager
        await manager.initialConflictLoad?.value
        let old = try pending(["a"], in: store)[0]
        try await manager.reloadPendingModuleConflicts()
        let before = try store.database.getDevotionalEntry(id: "a")
        var cloud = draft("New cloud", id: "a")
        cloud.meta.lastModified = 43
        let newer = DevotionalConflict(id: "a", localEntry: old.localEntry, cloudEntry: cloud)
        try store.database.replacePendingModuleConflicts(moduleId: "journal", type: .devotional,
                                                         conflicts: [newer], key: { $0.id })

        manager.resolveDevotionalConflict(old, resolution: .keepCloud)
        try await manager.conflictTask?.value
        XCTAssertEqual(try store.database.getDevotionalEntry(id: "a")?.title, before?.title)
        XCTAssertEqual(try store.database.getDevotionalEntry(id: "a")?.lastModified, before?.lastModified)
        XCTAssertEqual(manager.pendingDevotionalConflicts.map(\.cloudEntry), [cloud])
        XCTAssertTrue(try store.database.pendingModulePublications(type: .devotional).isEmpty)
    }

    @MainActor func testEachChoicePublishesOnLastConflictAndCannotBeRepeated() async throws {
        for choice in [DevotionalConflictResolution.keepLocal, .keepCloud, .keepBoth] {
            let store = try fixture()
            let manager = store.manager
            await manager.initialConflictLoad?.value
            let conflicts = try pending(["a", "b"], in: store)
            try trackPublications(store)
            try await manager.reloadPendingModuleConflicts()
            manager.resolveDevotionalConflict(conflicts[0], resolution: choice)
            try await manager.conflictTask?.value
            XCTAssertEqual(try publications(store), [])
            XCTAssertEqual(manager.pendingDevotionalConflicts.map(\.id), ["b"])
            manager.resolveDevotionalConflict(conflicts[1], resolution: choice)
            try await manager.conflictTask?.value
            XCTAssertTrue(manager.pendingDevotionalConflicts.isEmpty)
            // Removal durably marks the module, then export queues it for sync.
            XCTAssertEqual(try publications(store), ["journal", "journal"])
            let rows = try await store.all(moduleId: "journal")
            for id in ["a", "b"] {
                let original = try XCTUnwrap(rows.first { $0.id == id })
                XCTAssertEqual(original.title, choice == .keepCloud ? "There \(id)" : "Here \(id)")
                XCTAssertGreaterThan(try XCTUnwrap(original.lastModified), 42)
                if choice == .keepBoth {
                    XCTAssertTrue(rows.contains { $0.title == "[From other device] There \(id)" })
                }
            }
            XCTAssertEqual(rows.count, choice == .keepBoth ? 4 : 2)
            let again = try await store.resolve(conflicts[1], in: "journal", keeping: .keepBoth)
            XCTAssertFalse(again)
            let after = try await store.all(moduleId: "journal")
            XCTAssertEqual(after.map(\.id), rows.map(\.id))
            XCTAssertEqual(after.map(\.lastModified), rows.map(\.lastModified))
            XCTAssertEqual(try publications(store), ["journal", "journal"])
        }
    }

    @MainActor func testRefusedChoiceReturnsAfterImmediateRemoval() async throws {
        let store = try fixture()
        let manager = store.manager
        await manager.initialConflictLoad?.value
        let conflict = try pending(["a"], in: store)[0]
        try await manager.reloadPendingModuleConflicts()
        try store.database.write { try $0.execute(sql: "DELETE FROM devotional_entries") }
        // Keeping a missing local copy fails. A second refusal also blocks the reload.
        for claimed in [false, true] {
            if claimed { try store.database.write { try store.database.recordClaim(.devotional, in: $0) } }
            manager.resolveDevotionalConflict(conflict, resolution: .keepLocal)
            XCTAssertTrue(manager.pendingDevotionalConflicts.isEmpty)
            try await manager.conflictTask?.value
            XCTAssertEqual(manager.pendingDevotionalConflicts.map(\.id), ["a"])
        }
    }

    @MainActor func testResolveAllFollowsListOrder() async throws {
        let store = try fixture()
        let manager = store.manager
        await manager.initialConflictLoad?.value
        try pending(["c", "a", "b"], in: store)
        try store.database.write { db in
            try db.execute(sql: """
                CREATE TEMP TABLE choices (id TEXT);
                CREATE TEMP TRIGGER choice AFTER DELETE ON sync_pending_module_conflicts
                BEGIN INSERT INTO choices VALUES (OLD.entry_key); END;
                """)
        }
        try await manager.reloadPendingModuleConflicts()
        let order = manager.pendingDevotionalConflicts.map(\.id)
        XCTAssertEqual(order, ["a", "b", "c"])
        manager.resolveAllDevotionalConflicts(resolution: .keepCloud)
        XCTAssertTrue(manager.pendingDevotionalConflicts.isEmpty)
        try await manager.conflictTask?.value
        let choices = try store.database.write { try String.fetchAll($0, sql: "SELECT id FROM choices ORDER BY rowid") }
        XCTAssertEqual(choices, order)
    }

    @MainActor func testOneUnreadableConflictListStillPublishesTheOther() async throws {
        for failed in [ModuleType.notes, .devotional] {
            let store = try fixture()
            let manager = store.manager
            await manager.initialConflictLoad?.value
            try pending(["a"], in: store)
            let verse = UserModulesFixture.verse
            let note = NoteEntry(id: "n", moduleId: "notes", verseId: verse, title: "Note", content: "Here", lastModified: 1)
            let conflict = NoteConflict(id: String(verse), verseId: verse, localEntry: note, cloudEntry: note)
            try store.database.replacePendingModuleConflicts(moduleId: "notes", type: .notes,
                                                             conflicts: [conflict], key: { $0.id })
            try store.database.write {
                try $0.execute(sql: "UPDATE sync_pending_module_conflicts SET payload = X'00' WHERE type = ?",
                               arguments: [failed.rawValue])
            }
            do {
                try await manager.reloadPendingModuleConflicts()
                XCTFail("Expected decoding failure")
            } catch is DecodingError {}
            XCTAssertEqual(manager.pendingConflicts.map(\.id), failed == .notes ? [] : [conflict.id])
            XCTAssertEqual(manager.pendingDevotionalConflicts.map(\.id), failed == .devotional ? [] : ["a"])
        }
    }

    @MainActor func testLoadWaitsForAutosaveAndTheSaveAsTheViewGoes() async throws {
        guard #available(iOS 26, *) else { throw XCTSkip("Task.immediate needs iOS 26") }
        var fixture = try fixture()
        let ahead = 4_000_000_000
        try insert("abc", in: fixture, second: ahead)
        let started = AsyncStream<Void>.makeStream()
        let gate = AsyncStream<Void>.makeStream()
        let events = OSAllocatedUnfairLock(initialState: [String]())
        fixture.beforeWrite = {
            let first = events.withLock { log in
                log.append("write")
                return log.count == 1
            }
            if first {
                started.continuation.finish()
                for await _ in gate.stream {}
            }
        }
        fixture.afterRead = { events.withLock { $0.append("load") } }
        let store = fixture
        let line = WritingSaveLine()
        var live = draft("First")
        let text = try XCTUnwrap(live.markdownContent)
        let first = Task.immediate {
            await line.run {
                defer { started.continuation.finish() }
                let edit = WritingSaveLine.Edit(writing: live, markdown: text)
                let result = try? await line.saveHeld(
                    edit, moduleId: "journal", over: line.base(over: ahead),
                    snapshot: line.takeSnapshot(), store: store
                )
                guard case .saved(let revision) = result else { return .failed }
                // The title changed while saving, with identical Markdown.
                XCTAssertNotEqual(edit, .init(writing: live, markdown: text))
                events.withLock { $0.append(edit.writing.meta.title) }
                return .saved(revision)
            }
        }
        for await _ in started.stream {}
        XCTAssertTrue(line.isBusy)
        let load = Task.immediate { await line.load(id: "abc", moduleId: "journal", store: store) }
        // Disappearance cancels the autosave's caller and synchronously
        // queues a value snapshot without waiting for either write.
        first.cancel()
        live.meta.title = "Last"
        let last = live
        let leaving = line.enqueueLeaving(over: ahead, text: text, carry: nil) { base, _, _ in
            guard case .saved(let revision) = try? await store.saveHeld(last, moduleId: "journal", over: base)
            else { return .failed }
            events.withLock { $0.append(last.meta.title) }
            return .saved(revision)
        }
        XCTAssertEqual(events.withLock { $0 }, ["write"])
        gate.continuation.finish()

        let initial = await first.value
        let final = await leaving.value
        let loaded = await load.value
        XCTAssertEqual(initial, .saved(ahead + 1))
        XCTAssertEqual(final, .saved(ahead + 2))
        XCTAssertEqual(line.storedRevision, ahead + 2)
        XCTAssertEqual(loaded?.meta.title, "Last")
        XCTAssertEqual(loaded?.meta.lastModified, ahead + 2)
        XCTAssertEqual(events.withLock { $0 }, ["write", "First", "write", "Last", "load"])
        XCTAssertFalse(line.isBusy)
    }

    @MainActor func testLoadRepeatsWhenASaveFinishesDuringItsRead() async throws {
        var fixture = try fixture()
        try insert("abc", in: fixture)
        let started = AsyncStream<Void>.makeStream()
        let gate = AsyncStream<Void>.makeStream()
        let reads = OSAllocatedUnfairLock(initialState: 0)
        fixture.afterRead = {
            let first = reads.withLock { count in
                count += 1
                return count == 1
            }
            if first {
                started.continuation.finish()
                for await _ in gate.stream {}
            }
        }
        let store = fixture
        let line = WritingSaveLine()
        let load = Task {
            defer { started.continuation.finish() }
            return await line.load(id: "abc", moduleId: "journal", store: store)
        }
        for await _ in started.stream {}
        let edit = WritingSaveLine.Edit(writing: draft(), markdown: "Text of Edited")
        let saved = await line.run {
            let result = try? await line.saveHeld(
                edit, moduleId: "journal", over: 42, snapshot: line.takeSnapshot(), store: store
            )
            guard case .saved(let second) = result else { return .failed }
            return .saved(second)
        }
        gate.continuation.finish()
        let loaded = await load.value
        XCTAssertEqual(reads.withLock { $0 }, 2)
        XCTAssertEqual(loaded?.meta.title, "Edited")
        XCTAssertEqual(saved, loaded?.meta.lastModified.map { .saved($0) })
    }
}

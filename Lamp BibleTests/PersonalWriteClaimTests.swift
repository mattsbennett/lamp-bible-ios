import Foundation
import GRDB
import LampCore
import LampModuleKit
import XCTest
@testable import Lamp_Bible

final class PersonalWriteClaimTests: XCTestCase {
    /// Bypass recordClaim so the reader still says the old store owns the kind.
    /// A second connection's data_version detects any commit, including a
    /// partial save, a cascade or a change to a trigger-maintained counter.
    private func claim(_ kind: ModuleType, in store: ModuleDatabase) throws {
        try store.write { db in
            try db.execute(sql: "INSERT INTO library_claims (kind, claimed_at) VALUES (?, 1)",
                           arguments: [kind.rawValue])
        }
        XCTAssertFalse(store.isClaimed(kind))
        let observer = try DatabaseQueue(path: store.fileURL.path)
        let before = try observer.read { try Int.fetchOne($0, sql: "PRAGMA data_version") }
        XCTAssertNotNil(before)
        addTeardownBlock {
            let after = try observer.read { try Int.fetchOne($0, sql: "PRAGMA data_version") }
            XCTAssertEqual(before, after, "A write committed after the \(kind) claim")
        }
    }

    private func refused<T>(_ kind: ModuleType, _ operation: @autoclosure () throws -> T,
                            file: StaticString = #filePath, line: UInt = #line) {
        XCTAssertThrowsError(try operation(), file: file, line: line) {
            XCTAssertEqual($0 as? ModuleDatabase.PersonalWriteError, .claimed(kind),
                           "Unexpected error: \($0)", file: file, line: line)
        }
    }

    func testClaimErrorExplainsTheMove() {
        for (kind, subject) in [(ModuleType.notes, "notes"), (.devotional, "writing"), (.highlights, "highlights")] {
            let error: Error = ModuleDatabase.PersonalWriteError.claimed(kind)
            XCTAssertTrue(error.localizedDescription.contains(subject))
            XCTAssertTrue(error.localizedDescription.contains("moved to the library"))
        }
    }

    func testHighlightsSetsMarksAndThemes() throws {
        let (store, _) = try UserModulesFixture.personal(in: self)
        let set = try XCTUnwrap(store.getHighlightSet(id: "verbs"))
        let entry = try XCTUnwrap(store.getAllHighlights(setId: set.id).first)
        let id = try XCTUnwrap(entry.id)
        let theme = try XCTUnwrap(store.getHighlightThemes(setId: set.id).first)
        let mark = HighlightEntry(setId: set.id, ref: entry.ref, sc: 10, ec: 12)
        let new = Module(id: "new", type: .highlights, name: "New", filePath: "new.lamp")
        try claim(.highlights, in: store)
        refused(.highlights, try store.createHighlightSet(
            HighlightSet(moduleId: new.id, name: new.name, translationId: "HEB1"), module: new
        ))
        refused(.highlights, try store.saveHighlightSet(set))
        refused(.highlights, try store.renameHighlightSets(forModule: set.moduleId, name: "Rename", description: nil))
        refused(.highlights, try store.updateHighlightSetModified(id: set.id))
        refused(.highlights, try store.deleteHighlightSet(id: set.id))
        refused(.highlights, try store.saveHighlight(mark))
        refused(.highlights, try store.updateHighlight(id: id, sc: 5, ec: 8))
        refused(.highlights, try store.deleteHighlight(id: id))
        refused(.highlights, try store.deleteHighlights(setId: set.id, ref: entry.ref))
        refused(.highlights, try store.deleteHighlight(setId: set.id, ref: entry.ref, sc: entry.sc, ec: entry.ec))
        refused(.highlights, try store.importHighlights([mark]))
        refused(.highlights, try store.write {
            try ModuleSyncManager.copyCompiled("highlights", of: .highlights, from: "main", in: $0)
        })
        refused(.highlights, try store.deleteAllHighlights(setId: set.id))
        refused(.highlights, try store.saveHighlightTheme(theme))
        refused(.highlights, try store.deleteHighlightTheme(id: theme.id))
        refused(.highlights, try store.importHighlightThemes([theme]))
        refused(.highlights, try store.deleteAllHighlightThemes(setId: set.id))
        refused(.highlights, try store.removeHighlightModulesWithoutSets())
    }

    func testNotesChapterImportPictureAndConflict() throws {
        let (store, _) = try UserModulesFixture.personal(in: self)
        let verse = UserModulesFixture.verse
        let note = try XCTUnwrap(store.getNotesForVerse(moduleId: "notes", verseId: verse).first)
        var changed = note
        changed.mediaJson = "[]"
        let conflict = NoteConflict(id: String(verse), verseId: verse, localEntry: note, cloudEntry: changed)
        try store.replacePendingModuleConflicts(moduleId: "notes", type: .notes, conflicts: [conflict], key: { $0.id })
        try claim(.notes, in: store)
        refused(.notes, try store.replacePendingModuleConflicts(moduleId: "notes", type: .devotional,
                                                               conflicts: ["other"], key: { $0 }))
        refused(.notes, try store.removePendingModuleConflict(moduleId: "notes", type: .devotional, key: conflict.id))
        refused(.notes, try store.saveNoteEntry(changed))
        refused(.notes, try store.saveImportedNoteEntry(changed))
        refused(.notes, try store.saveChapterNotes([], base: [note], moduleId: "notes", book: 1, chapter: 1))
        refused(.notes, try store.deleteNoteEntry(id: note.id))
        refused(.notes, try store.resetPersonalModule(moduleId: "notes"))
        refused(.notes, try ModuleSyncManager(database: store).saveNoteChoice(
            conflict, resolution: .keepCloud, moduleId: "notes"
        ))
        refused(.notes, try store.removePendingModuleConflict(moduleId: "notes", type: .notes, key: conflict.id))
    }

    func testWritingsHeldCopiesPictureImportUndoAndConflict() async throws {
        let (store, _) = try UserModulesFixture.personal(in: self)
        let manager = ModuleSyncManager(database: store)
        await manager.initialConflictLoad?.value
        let adapter = try await WritingStore(database: store, manager: manager).importStore(newWritingsInto: "journal")
        let importer = try XCTUnwrap(adapter.legacy)
        let writing = try XCTUnwrap(importer.importableWritings().first { $0.id == "evening" })
        var entry = try XCTUnwrap(store.getDevotionalEntry(id: "evening"))
        let second = try XCTUnwrap(entry.lastModified)
        let local = try XCTUnwrap(entry.toDevotional())
        entry.mediaJson = "[]"
        let conflict = DevotionalConflict(id: entry.id, localEntry: local, cloudEntry: try XCTUnwrap(entry.toDevotional()))
        try store.replacePendingModuleConflicts(moduleId: "journal", type: .devotional, conflicts: [conflict], key: { $0.id })
        try claim(.devotional, in: store)
        refused(.devotional, try store.saveDevotionalEntry(entry))
        refused(.devotional, try store.saveHeldDevotionalEntry(entry, over: second))
        refused(.devotional, try store.saveKeptCopyEntry(entry, over: second))
        refused(.devotional, try store.saveNewDevotionalEntry(entry))
        refused(.devotional, try store.deleteDevotionalEntry(id: entry.id))
        refused(.devotional, try store.resetPersonalModule(moduleId: "journal"))
        refused(.devotional, try store.importDevotionalEntries([entry]))
        refused(.devotional, try DevotionalStorage(database: store).deleteAllDevotionals(moduleId: "journal"))
        refused(.devotional, try store.write { try ModuleDatabase.recordWritingDeletion($0, entry.id) })
        refused(.devotional, try importer.saveImportedWriting(writing, expecting: writing))
        refused(.devotional, try importer.deleteImportedWriting(id: writing.id, expecting: writing))
        refused(.devotional, try ModuleSyncManager(database: store).saveDevotionalChoice(
            conflict, resolution: .keepCloud, moduleId: "journal"
        ))
        refused(.devotional, try store.removePendingModuleConflict(moduleId: "journal", type: .devotional, key: entry.id))
        refused(.devotional, try store.deleteDevotionalsForSubscription(subscriptionId: "feed"))
        refused(.devotional, try store.savePublication(DevotionalPublication(name: "Reading")))
        refused(.devotional, try store.saveSubscription(DevotionalSubscription(
            publicationId: "reading", name: "Feed", url: "https://fixture.invalid", storageType: .webdav
        )))
        refused(.devotional, try store.updateSubscriptionLastSynced(id: "feed", lastSynced: Date(), version: 1))
        refused(.devotional, try store.toggleSubscriptionEnabled(id: "feed", enabled: false))
        refused(.devotional, try store.deleteSubscription(id: "feed"))
        refused(.devotional, try store.deletePublication(id: "reading"))
    }

    func testCollectionRenameRetriedAtLaunchAndSync() throws {
        let store = try UserModulesFixture.empty(in: self)
        try store.saveModule(Module(id: "devotionals", type: .devotional, name: "Old",
                                    filePath: "devotionals.lamp", isEditable: true))
        try claim(.devotional, in: store)
        refused(.devotional, try store.write { try ModuleDatabase.nameWritingCollectionAsFormatFourDoes(in: $0) })
        XCTAssertFalse(store.nameWritingCollectionIfItCan())
    }

    func testModulesPublicationsConflictsAndProviderWipe() async throws {
        for (id, kind) in [("verbs", ModuleType.highlights), ("notes", .notes), ("writing", .devotional)] {
            let (store, _) = try UserModulesFixture.personal(in: self)
            try store.markPendingModulePublication(moduleId: id, type: kind)
            let changes = try store.devotionalCollectionChanges(moduleID: id)
            let new = Module(id: "new", type: kind, name: "New", filePath: "new.lamp")
            try claim(kind, in: store)
            do {
                _ = try await store.insertModule(new)
                XCTFail("Inserted a claimed module")
            } catch {
                XCTAssertEqual(error as? ModuleDatabase.PersonalWriteError, .claimed(kind))
            }
            refused(kind, try store.saveModule(new))
            refused(kind, try store.saveModule(Module(id: id, type: kind, name: "Rename", filePath: "\(id).lamp")))
            refused(kind, try store.saveModule(Module(id: id, type: .book, name: "Replace", filePath: "\(id).lamp")))
            refused(kind, try store.deleteModule(id: id))
            refused(kind, try store.deleteAllEntriesForModule(moduleId: id))
            refused(kind, try store.deleteModuleAndEntries(id: id))
            refused(kind, try store.deleteEditableModule(id: id, ifUnchangedSince: changes))
            refused(kind, try store.replacePendingModuleConflicts(moduleId: id, type: kind, conflicts: ["new"], key: { $0 }))
            refused(kind, try store.markPendingModulePublication(moduleId: id, type: kind))
            refused(kind, try store.clearPendingModulePublication(moduleId: id))

            // Use a separate connection pair: wiping the other kinds commits.
            let (wipe, _) = try UserModulesFixture.personal(in: self)
            try wipe.write { db in
                try db.execute(sql: "INSERT INTO library_claims (kind, claimed_at) VALUES (?, 1)",
                               arguments: [kind.rawValue])
            }
            let tables: [ModuleType: String] = [.notes: "note_entries", .devotional: "devotional_entries",
                                                .highlights: "highlight_sets"]
            func counts() throws -> [ModuleType: Int] {
                try wipe.read { db in
                    try tables.mapValues { try Int.fetchOne(db, sql: "SELECT count(*) FROM \($0)") ?? 0 }
                }
            }
            let before = try counts()
            try wipe.userDatabase.prepareBackendTransition(previousSettings: .default)
            try await wipe.wipeAllSyncableData()
            let after = try counts()
            XCTAssertEqual(after[kind], before[kind])
            XCTAssertTrue(after.allSatisfy { $0.key == kind || $0.value == 0 })
        }
    }

    func testLedgerMergeAndApplication() throws {
        let noteID = NoteEntry.panelID(moduleId: "notes", verseId: UserModulesFixture.verse)
        for item in LampPersonalItemKind.allCases {
            let (store, _) = try UserModulesFixture.personal(in: self)
            let (kind, key): (ModuleType, String)
            switch item {
            case .note: (kind, key) = (.notes, noteID)
            case .devotional: (kind, key) = (.devotional, "evening")
            case .highlightSet: (kind, key) = (.highlights, "verbs")
            case .highlight:
                let mark = try XCTUnwrap(store.getAllHighlights(setId: "verbs").first)
                (kind, key) = (.highlights, ModuleDatabase.ledgerKey(mark))
            case .highlightTheme:
                let theme = try XCTUnwrap(store.getHighlightThemes(setId: "verbs").first)
                (kind, key) = (.highlights, ModuleDatabase.ledgerKey(theme))
            }
            var ledger = LampPersonalDeletionLedger()
            ledger.recordDeletion(item, key, at: Int64.max / 2)
            try store.mergePersonalDeletionLedger(ledger)
            try claim(kind, in: store)
            refused(kind, try store.write { try ModuleDatabase.recordPersonalPresence($0, item, key) })
            refused(kind, try store.write { try ModuleDatabase.recordPersonalDeletion($0, item, key) })
            refused(kind, try store.mergePersonalDeletionLedger(ledger))
            XCTAssertEqual(try store.applyPersonalDeletionLedger(), [])
        }
    }

    @concurrent func testClaimedNotesSkipOrphanLedgerDeletion() async throws {
        let (store, _) = try UserModulesFixture.personal(in: self)
        // Simulate an old row whose registry entry is missing.
        var configuration = Configuration()
        configuration.foreignKeysEnabled = false
        let queue = try DatabaseQueue(path: store.fileURL.path, configuration: configuration)
        try await queue.write { db in
            try DevotionalEntry(id: "orphan", moduleId: "gone", title: "Draft", content: "Keep me").insert(db)
        }
        try store.write { try store.recordClaim(.notes, in: $0) }
        var ledger = LampPersonalDeletionLedger()
        ledger.recordDeletion(.devotional, "evening", at: Int64.max / 2)
        ledger.recordDeletion(.devotional, "orphan", at: Int64.max / 2)
        try store.mergePersonalDeletionLedger(ledger)
        XCTAssertEqual(try store.applyPersonalDeletionLedger(), ["journal"])
        XCTAssertFalse(try store.pendingModulePublications(type: .notes).contains("gone"))
        XCTAssertTrue(try store.read { try DevotionalEntry.exists($0, key: "orphan") })
        XCTAssertFalse(try store.read { try DevotionalEntry.exists($0, key: "evening") })
    }

    func testOtherKindsStillWrite() throws {
        let (store, _) = try UserModulesFixture.personal(in: self)
        var history = LampPersonalDeletionLedger()
        history.recordDeletion(.highlightSet, "gone", at: 1)
        try store.mergePersonalDeletionLedger(history)
        try store.write { try store.recordClaim(.highlights, in: $0) }
        var incoming = LampPersonalDeletionLedger()
        incoming.recordDeletion(.note, NoteEntry.panelID(moduleId: "group", verseId: UserModulesFixture.verse),
                                at: Int64.max / 2)
        try store.mergePersonalDeletionLedger(incoming)
        XCTAssertEqual(try store.applyPersonalDeletionLedger(), ["group"])
        try store.saveNoteEntry(NoteEntry(id: "n", moduleId: "group", verseId: 1_002_001, content: "New"))
        try store.resetPersonalModule(moduleId: "journal")
        try store.deleteModuleAndEntries(id: "group")
        XCTAssertNotNil(try store.getHighlightSet(id: "verbs"))
    }

    func testSyncReconciliationHighlightMergeAndReplacement() async throws {
        for (id, kind) in [("verbs", ModuleType.highlights), ("group", .notes), ("journal", .devotional)] {
            let (store, _) = try UserModulesFixture.personal(in: self)
            let manager = ModuleSyncManager(database: store)
            let module = try XCTUnwrap(store.registry.getModule(id: id))
            let data: Data
            switch kind {
            case .notes: data = try manager.exportNoteModuleToSQLite(module)
            case .devotional: data = try manager.exportDevotionalModuleToSQLite(module)
            default: data = try manager.exportHighlightModuleToSQLite(module)
            }
            try claim(kind, in: store)
            let info = ModuleFileInfo(id: id, type: kind, filePath: "\(id).lamp", fileHash: nil, modificationDate: nil)
            for merge in kind == .highlights ? [true, false] : [true] {
                do {
                    _ = try await manager.importRemoteModuleSnapshot(
                        fileInfo: info, type: kind, snapshot: LampSyncRemoteFile(data: data, revision: nil),
                        storage: LibraryServerStorage(server: LibraryServer()), mergingHighlights: merge
                    )
                    XCTFail("Imported \(kind) after its claim")
                } catch {
                    XCTAssertEqual(error as? ModuleDatabase.PersonalWriteError, .claimed(kind), "\(error)")
                }
            }
        }
    }
}

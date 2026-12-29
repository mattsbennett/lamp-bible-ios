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

    func testHighlightModulesWithoutSetsStayOnceClaimed() throws {
        let (store, _) = try UserModulesFixture.personal(in: self)
        try claim(.highlights, in: store)
        refused(.highlights, try store.removeHighlightModulesWithoutSets())
    }

    func testCollectionRenameRetriedAtLaunchAndSync() throws {
        let store = try UserModulesFixture.empty(in: self)
        try store.saveModule(Module(id: "devotionals", type: .devotional, name: "Old",
                                    filePath: "devotionals.lamp", isEditable: true))
        try claim(.devotional, in: store)
        refused(.devotional, try store.write { try ModuleDatabase.nameWritingCollectionAsFormatFourDoes(in: $0) })
        XCTAssertFalse(store.nameWritingCollectionIfItCan())
    }

    func testModulesAndProviderWipe() async throws {
        for (id, kind) in [("verbs", ModuleType.highlights), ("notes", .notes), ("writing", .devotional)] {
            let (store, _) = try UserModulesFixture.personal(in: self)
            try store.write { try ModuleDatabase.requireUnclaimedModule(id, in: $0) }
            try claim(kind, in: store)
            refused(kind, try store.write { try ModuleDatabase.requireUnclaimedModule(id, in: $0) })
            refused(kind, try store.writePersonal(kind) { _ in })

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
        XCTAssertNotNil(try store.getHighlightSet(id: "verbs"))
    }
}

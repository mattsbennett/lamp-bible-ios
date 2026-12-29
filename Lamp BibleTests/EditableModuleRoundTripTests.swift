//
//  EditableModuleRoundTripTests.swift
//  Lamp BibleTests
//
//  The other two kinds of module this device publishes: notes and highlight
//  sets. Writings have their own suite.
//

import CryptoKit
import GRDB
import LampCore
import LampModuleKit
import XCTest
@testable import Lamp_Bible

final class EditableModuleRoundTripTests: XCTestCase {
    private var moduleId: String!
    private var manager: ModuleSyncManager!
    private var database: ModuleDatabase { manager.database }

    override func setUpWithError() throws {
        moduleId = "editable-round-trip-\(UUID().uuidString)"
        manager = ModuleSyncManager(database: try UserModulesFixture.empty(in: self))
    }

    override func tearDownWithError() throws {
        manager = nil
    }

    private func saveModule(type: ModuleType, name: String) throws {
        try database.saveModule(Module(
            id: moduleId,
            type: type,
            name: name,
            filePath: "\(moduleId!).lamp",
            isEditable: true
        ))
    }

    // MARK: - Notes

    private func saveNote(
        id: String = "note-1",
        verseId: Int = 43_001_001,
        title: String? = "On the Word",
        content: String = "The Word was with God.[^1]",
        lastModified: Int = 1_788_132_249
    ) throws {
        let entry = NoteEntry(
            id: id,
            moduleId: moduleId,
            verseId: verseId,
            title: title,
            content: content,
            verseRefs: [43_001_001, 43_001_002],
            lastModified: lastModified,
            footnotes: [UserNotesFootnote(id: "1", content: .text("First"))]
        )
        try database.saveImportedNoteEntry(entry)
    }

    /// The footnotes are a separate column from the text, and the one most
    /// easily dropped on the way through.
    func testANotesFileIsTakenInWhole() async throws {
        try saveModule(type: .notes, name: "My Notes")
        try saveNote(id: "note-1", verseId: 43_001_001)
        try saveNote(id: "note-2", verseId: 1_031_000, title: nil, content: "A chapter introduction.")
        var shelf = ModuleShelf(manager: manager, moduleID: moduleId, moduleType: .notes)
        try shelf.publish()
        let other = try await UserModulesFixture.claimed(in: self)

        try await ModuleSyncManager(database: other).takeIn(XCTUnwrap(shelf.file), id: moduleId, type: .notes)

        let notes = try await other.phone.library.verseNotes(moduleID: moduleId).sorted { $0.reference > $1.reference }
        XCTAssertEqual(notes.map(\.content), ["The Word was with God.[^1]", "A chapter introduction."])
        XCTAssertEqual(notes.map(\.title), ["On the Word", nil])
        XCTAssertEqual(notes.map(\.reference), [43_001_001, 1_031_000])
        for note in notes {
            XCTAssertEqual(note.footnotes.map(\.id), ["1"])
            XCTAssertEqual(note.footnotes.map(\.content), ["First"])
            XCTAssertEqual(note.verseReferences, [43_001_001, 43_001_002])
            XCTAssertEqual(note.lastModified, Date(timeIntervalSince1970: 1_788_132_249))
            XCTAssertNil(note.mediaJSON)
        }
        let module = try XCTUnwrap(other.registry.getModule(id: moduleId))
        XCTAssertEqual(module.name, "My Notes")
        XCTAssertTrue(module.isEditable)
    }

    // MARK: - Highlights

    private func saveHighlightSet(lastModified: Int) throws -> String {
        let set = HighlightSet(
            id: "\(moduleId!)-set",
            moduleId: moduleId,
            name: "My Highlights",
            translationId: "KJV",
            created: 1_769_317_935,
            lastModified: lastModified
        )
        try database.saveHighlightSet(set)
        for (index, reference) in [43_003_016, 19_023_001, 45_008_028].enumerated() {
            _ = try database.saveHighlight(HighlightEntry(
                setId: set.id, ref: reference, sc: 0, ec: 10 + index
            ))
        }
        return set.id
    }

    // MARK: - Export stability

    /// Whether to upload is decided by comparing this device's own export with
    /// what it last uploaded. Bytes that follow storage order rather than
    /// content would re-upload the module on every pass.
    private func digest(_ data: Data) -> String {
        SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    }

    func testANotesExportIsTheSameBytesUntilANoteChanges() throws {
        try saveModule(type: .notes, name: "My Notes")
        for (offset, id) in ["note-a", "note-b", "note-c"].enumerated() {
            try saveNote(id: id, verseId: 43_001_001 + offset)
        }
        let module = try XCTUnwrap(database.registry.oldModule(id: moduleId, excluding: []))
        let export = { [self] in digest(try manager.exportNoteModuleToSQLite(module)) }
        let first = try export()
        XCTAssertEqual(try export(), first)

        // Saved again unchanged: it moves in storage, not in content. More
        // than once, because a key order that is not fixed can still repeat.
        for _ in 0..<5 {
            try database.deleteNoteEntry(id: "note-a")
            try saveNote(id: "note-a", verseId: 43_001_001)
            XCTAssertEqual(try export(), first)
        }

        try saveNote(id: "note-b", verseId: 43_001_002, content: "Edited.")
        XCTAssertNotEqual(try export(), first)
    }

    func testAHighlightsExportIsTheSameBytesUntilAHighlightChanges() throws {
        try saveModule(type: .highlights, name: "My Highlights")
        let setId = try saveHighlightSet(lastModified: 1_788_132_249)
        // Three that start at the same place, which the old order left to storage.
        let tied = try database.saveHighlight(HighlightEntry(setId: setId, ref: 43_003_016, sc: 0, ec: 4))
        _ = try database.saveHighlight(HighlightEntry(setId: setId, ref: 43_003_016, sc: 0, ec: 30))
        let module = try XCTUnwrap(database.registry.oldModule(id: moduleId, excluding: []))
        let export = { [self] in digest(try manager.exportHighlightModuleToSQLite(module)) }
        let first = try export()
        XCTAssertEqual(try export(), first)

        try database.deleteHighlight(id: try XCTUnwrap(tied.id))
        _ = try database.saveHighlight(HighlightEntry(setId: setId, ref: 43_003_016, sc: 0, ec: 4))
        XCTAssertEqual(try export(), first)

        _ = try database.saveHighlight(HighlightEntry(setId: setId, ref: 1_001_001, sc: 0, ec: 2))
        XCTAssertNotEqual(try export(), first)
    }

    // MARK: - Deletions

    private func storedNoteIDs() throws -> [String] {
        try database.read { db in
            try String.fetchAll(db, sql: "SELECT id FROM note_entries WHERE module_id = ? ORDER BY id", arguments: [moduleId])
        }
    }

    /// A deletion another device made arrives as a ledger, and takes the
    /// note away here too.
    func testADeletionRecordedElsewhereRemovesTheNoteHere() throws {
        try saveModule(type: .notes, name: "My Notes")
        try saveNote(id: "theirs", verseId: 43_001_001)
        try saveNote(id: "kept", verseId: 43_001_002)
        try database.clearPendingModulePublication(moduleId: moduleId)
        var incoming = LampPersonalDeletionLedger()
        incoming.set(.init(deletedAt: ModuleDatabase.nowMilliseconds() + 1_000), kind: .note, key: "theirs")

        try database.mergePersonalDeletionLedger(incoming)
        let touched = try database.applyPersonalDeletionLedger()

        XCTAssertEqual(touched, [moduleId])
        XCTAssertEqual(try storedNoteIDs(), ["kept"])
        XCTAssertTrue(try database.pendingModulePublications(type: .notes).contains(moduleId))
        // Applying it records nothing new: the note is not deleted again here.
        XCTAssertEqual(try database.personalDeletionLedger().entry(.note, "theirs")?.deletedAt,
                       incoming.entry(.note, "theirs")?.deletedAt)
    }

    // MARK: - Highlight deletions

    private func storedHighlightKeys(setId: String) throws -> [String] {
        try database.getAllHighlights(setId: setId).map(ModuleDatabase.ledgerKey)
    }

    func testAHighlightDeletedElsewhereIsRemovedHere() throws {
        try saveModule(type: .highlights, name: "My Highlights")
        let setId = try saveHighlightSet(lastModified: 1_788_132_249)
        let all = try storedHighlightKeys(setId: setId)
        XCTAssertEqual(all.count, 3)
        var incoming = LampPersonalDeletionLedger()
        incoming.recordDeletion(.highlight, all[0], at: ModuleDatabase.nowMilliseconds() + 1_000)

        try database.mergePersonalDeletionLedger(incoming)
        XCTAssertEqual(try database.applyPersonalDeletionLedger(), [moduleId])

        XCTAssertEqual(try storedHighlightKeys(setId: setId), Array(all.dropFirst()))
    }

    func testHighlightingTheSameWordsAgainAfterDeletingThemKeepsIt() throws {
        try saveModule(type: .highlights, name: "My Highlights")
        let setId = try saveHighlightSet(lastModified: 1_788_132_249)
        let first = try XCTUnwrap(database.getAllHighlights(setId: setId).first)
        try database.deleteHighlight(id: try XCTUnwrap(first.id))
        Thread.sleep(forTimeInterval: 0.005)  // a person cannot do both in one millisecond
        _ = try database.saveHighlight(HighlightEntry(setId: setId, ref: first.ref, sc: first.sc, ec: first.ec))

        try database.applyPersonalDeletionLedger()

        XCTAssertTrue(try storedHighlightKeys(setId: setId).contains(ModuleDatabase.ledgerKey(first)))
    }

    /// A highlight is known by where it is: moving one is, to another device,
    /// deleting it there and highlighting here.
    func testMovingAHighlightRecordsTheOldPlaceAsDeleted() throws {
        try saveModule(type: .highlights, name: "My Highlights")
        let setId = try saveHighlightSet(lastModified: 1_788_132_249)
        let moved = try XCTUnwrap(database.getAllHighlights(setId: setId).first)
        Thread.sleep(forTimeInterval: 0.005)
        try database.updateHighlight(id: try XCTUnwrap(moved.id), sc: moved.sc + 1, ec: moved.ec + 1)

        let ledger = try database.personalDeletionLedger()
        XCTAssertTrue(ledger.isDeleted(.highlight, ModuleDatabase.ledgerKey(moved), itemModified: nil))
        var now = moved
        now.sc += 1
        now.ec += 1
        XCTAssertFalse(ledger.isDeleted(.highlight, ModuleDatabase.ledgerKey(now), itemModified: nil))
    }
}

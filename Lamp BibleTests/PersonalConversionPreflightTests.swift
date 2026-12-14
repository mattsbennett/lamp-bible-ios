import Foundation
import GRDB
import LampCore
import LampModuleKit
import XCTest
@testable import Lamp_Bible

final class PersonalConversionPreflightTests: XCTestCase {
    private typealias Scan = PersonalConversionPreflight
    private let source = UserModulesFixture.source
    private let webdav = SyncSettings(backend: .webdav, webdavURL: "https://fixture.invalid/Lamp", webdavUsername: "reader")

    func testSettledReports() throws {
        let store = try UserModulesFixture.settled(in: self)
        let marks: [Scan.Check: Int] = [.noRecord: 1, .sets: 1, .highlights: 2, .themes: 2]
        XCTAssertEqual(try Scan.read(store, source: source), [
            .init(kind: .highlights, modules: [
                .init(id: "heb1-highlights-2", role: .collection, items: 2, counts: marks),
                .init(id: "personal-highlights-HEB1", role: .collection, items: 2, counts: marks),
                .init(id: "verbs", role: .collection, items: 2, counts: marks)
            ], ledger: [
                .init(kind: .highlightSet, rows: 3, deletions: 0), .init(kind: .highlight, rows: 6, deletions: 0),
                .init(kind: .highlightTheme, rows: 6, deletions: 0)
            ]),
            .init(kind: .notes, modules: [
                .init(id: "class", role: .readOnly, items: 1, counts: [.noRecord: 1]),
                .init(id: "notes", role: .collection, items: 2, counts: [.noRecord: 1]),
                .init(id: UserModulesFixture.extraNotes, role: .editable, items: 1, counts: [.invalidID: 1, .noRecord: 1])
            ], ledger: [.init(kind: .note, rows: 4, deletions: 2)]),
            .init(kind: .devotional, modules: [
                .init(id: "daily", role: .readOnly, items: 1, counts: [.noRecord: 1]),
                .init(id: "writing", role: .collection, items: 2, counts: [.noRecord: 1, .relatedIDs: 1, .differentSeriesID: 2])
            ], ledger: [.init(kind: .devotional, rows: 3, deletions: 1)])
        ])
    }

    // Remove the fixture's invalid ID before planting a single fault.
    private func clean() throws -> ModuleDatabase {
        let store = try UserModulesFixture.settled(in: self)
        try store.write { db in
            try db.execute(sql: "DELETE FROM modules WHERE id = ?", arguments: [UserModulesFixture.extraNotes])
        }
        return store
    }

    private func check(_ store: ModuleDatabase, _ blocker: String, _ kind: ModuleType? = nil,
                       source: String? = nil, file: StaticString = #filePath, line: UInt = #line) throws {
        let reports = try Scan.read(store, source: source)
        XCTAssertEqual(reports.map(\.kind), [.highlights, .notes, .devotional], file: file, line: line)
        for report in reports {
            XCTAssertEqual(report.blockers, kind == nil || kind == report.kind ? [blocker] : [],
                           report.kind.rawValue, file: file, line: line)
        }
    }

    private func add(_ id: String, to store: ModuleDatabase, kind: ModuleType = .notes) throws {
        try store.write { db in
            try db.execute(sql: """
                INSERT INTO modules (id, type, name, file_path, is_editable) VALUES (?, ?, 'Private title', ?, 1)
                """, arguments: [id, kind.rawValue, "\(id).lamp"])
        }
    }

    func testBackendTransition() throws {
        let store = try clean()
        try store.prepareBackendTransition(previousSettings: .default)
        try check(store, "backendTransition")
    }

    func testPendingPublication() throws {
        let store = try clean()
        try store.markPendingModulePublication(moduleId: "notes", type: .notes)
        try check(store, "pendingPublication")
    }

    func testPendingManifestChange() throws {
        let store = try clean()
        // An unknown change is still queued, but cannot also surface as
        // decoded work in hasStoredWork. A normal write triggers both.
        try store.write { db in
            try db.execute(sql: """
                INSERT INTO sync_pending_manifest_changes (source, path, change, at) VALUES (?, 'Notes/notes.lamp', 'future', 1)
                """, arguments: [source])
        }
        try check(store, "pendingManifestChange", source: source)
    }

    func testStoredWork() throws {
        let store = try clean()
        let documents = LampWritingDocumentStore(rootURL: store.documentsURL.appendingPathComponent("WritingWorkspaces"))
        XCTAssertTrue(try documents.write(Data("draft".utf8), writingID: "morning", name: "outline.md", replacing: nil))
        try check(store, "hasStoredWork", source: source)
    }

    func testPendingRevision() throws {
        let store = try clean()
        var records = LampSyncFileRecords()
        records.sources[source, default: .init()].files["Notes/notes.lamp"] = .init(pendingRevision: "pending")
        try store.saveLibraryRecords(records, source: source)
        try check(store, "pendingRevision", .notes, source: source)
    }

    func testInvalidID() throws {
        try check(UserModulesFixture.settled(in: self), "invalidID", .notes)
    }

    func testInvalidPath() throws {
        let store = try clean()
        try add(".hidden", to: store)
        try check(store, "invalidPath", .notes)
    }

    func testRegistryCollision() throws {
        let store = try clean()
        try add("review", to: store)
        try check(store, "idCollision", .notes)
    }

    func testInstalledCollision() async throws {
        let store = try clean()
        let json = """
            {"meta":{"schemaVersion":"1.0","id":"class","type":"plan","name":"Class","description":"Genesis",
              "author":"A. Reader","fullDescription":"Read Genesis.","source":"Study guide","license":"CC0"},
             "days":[{"day":1,"readings":[{"sv":1001001,"ev":1001001}]}]}
            """
        let result = try LampModuleCompiler().compile(data: Data(json.utf8), sourceFilename: "class.json",
                                                      destinationURL: store.documentsURL.appendingPathComponent("class.lamp"))
        _ = try await store.phone.conversionLibrary.install(from: result.outputURL)
        try await store.phone.load()
        try check(store, "idCollision", .notes)
    }

    func testFoldedID() throws {
        let store = try clean()
        try add("REVIEW", to: store)
        try check(store, "foldedID", .notes)
    }

    func testOldCollection() throws {
        let store = try clean()
        try add("devotionals", to: store, kind: .devotional)
        try check(store, "oldCollection", .devotional)
    }

    func testDifferingPairs() throws {
        let store = try clean()
        try store.write { db in
            try db.execute(sql: """
                INSERT INTO note_entries (id, module_id, verse_id, book, chapter, verse, content)
                VALUES ('other', 'class', 1001001, 1, 1, 1, 'Different')
                """)
        }
        try check(store, "differingPairs", .notes)
    }

    private func invalidReference(_ verse: Int) throws {
        let store = try clean()
        try store.write { db in
            try NoteEntry(id: NoteEntry.panelID(moduleId: "class", verseId: verse), moduleId: "class",
                          verseId: verse, content: "Skipped").insert(db)
        }
        try check(store, "invalidReferences", .notes)
    }

    func testInvalidBook() throws { try invalidReference(67_001_001) }
    func testInvalidChapter() throws { try invalidReference(1_000_001) }

    func testMissingWritingPicture() throws {
        let store = try clean()
        try FileManager.default.removeItem(at: store.documentsURL.appendingPathComponent("WritingMedia/writing/Café/map.png"))
        try check(store, "missingPictures", .devotional)
    }

    private func orphanConflict(_ kind: ModuleType, _ module: String, _ key: String) throws {
        let store = try clean()
        try store.write { db in
            try db.execute(sql: """
                INSERT INTO sync_pending_module_conflicts (module_id, type, entry_key, payload) VALUES (?, ?, ?, X'00')
                """, arguments: [module, kind.rawValue, key])
        }
        try check(store, "orphanConflicts", kind)
    }

    func testOrphanNoteConflict() throws { try orphanConflict(.notes, "class", "1001003") }
    func testOrphanWritingConflict() throws { try orphanConflict(.devotional, "daily", "Café") }
    func testMissingConflictOwner() throws { try orphanConflict(.notes, "gone", "1001001") }

    func testOrphanSet() throws {
        let store = try clean()
        // Keep the FK valid but take away the highlights registration.
        try store.write { try $0.execute(sql: "UPDATE modules SET type = 'notes' WHERE id = 'verbs'") }
        try check(store, "orphanSets", .highlights)
    }

    func testNoSet() throws {
        let store = try clean()
        try add("empty", to: store, kind: .highlights)
        try check(store, "noSet", .highlights)
    }

    func testMultipleSets() throws {
        let store = try clean()
        try store.write { db in
            try db.execute(sql: """
                INSERT INTO highlight_sets (id, module_id, name, translation_id, created, last_modified)
                VALUES ('second', 'verbs', 'Second', 'HEB1', 1, 1)
                """)
        }
        try check(store, "multipleSets", .highlights)
    }

    func testNonblockingLosses() throws {
        let store = try clean()
        try store.write { db in
            try db.execute(sql: """
                INSERT INTO note_entries (id, module_id, verse_id, book, chapter, verse, content, footnotes_json, record_change_tag)
                VALUES ('alternate', 'class', 1001001, 1, 1, 1, 'Opening words.', '[{"id":"1","content":{"text":"rich"}}]', 'tag');
                INSERT INTO personal_sync_ledger (kind, item_key, deleted_at) VALUES ('note', 'alternate', 1);
                UPDATE devotional_entries SET subscription_id = 'sub', is_read_only = 1, record_change_tag = 'tag' WHERE id = 'morning';
                """)
        }
        try FileManager.default.moveItem(at: store.documentsURL.appendingPathComponent("NoteMedia/notes/1001001/map.png"),
                                         to: store.documentsURL.appendingPathComponent("NoteMedia/unused.png"))
        try Data().write(to: store.documentsURL.appendingPathComponent("WritingMedia/unused.png"))
        let reports = try Scan.read(store, source: nil)
        XCTAssertEqual(reports.flatMap(\.blockers), [])
        let notes = try XCTUnwrap(reports.first { $0.kind == .notes })
        for field in [Scan.Check.duplicateVerses, .renamedNotes, .renamedLedger, .richFootnotes,
                      .changeTags, .missingPictures, .unreferencedFiles] {
            XCTAssertEqual(notes.count(field), 1, field.rawValue)
        }
        let writing = try XCTUnwrap(reports.first { $0.kind == .devotional })
        for field in [Scan.Check.subscriptions, .readOnlyRows, .changeTags, .unreferencedFiles] {
            XCTAssertEqual(writing.count(field), 1, field.rawValue)
        }
    }

    func testUnsettledReports() throws {
        let store = try UserModulesFixture.make(in: self)
        let reports = try Scan.read(store, source: source)
        for report in reports {
            XCTAssertEqual(report.common, [.backendTransition, .pendingPublication, .pendingManifestChange, .hasStoredWork])
        }
        for id in ["notes", "writing"] {
            let module = try XCTUnwrap(reports.flatMap(\.modules).first { $0.id == id })
            XCTAssertEqual(module.counts[.pendingRevision], 1)
            XCTAssertEqual(module.counts[.conflicts], 1)
            XCTAssertNil(module.counts[.orphanConflicts])
        }
    }

    func testPublicCountsAndPrivateIDs() throws {
        let store = try clean()
        try add("Private ID+1", to: store)
        var printed: [String] = []
        var logged: [LibraryConversionPreflight.LogLine] = []
        for report in try Scan.read(store, source: source) {
            report.log(backend: .webdav, milliseconds: 2, stdout: { printed.append($0) }, to: { logged.append($0) })
        }
        XCTAssertEqual(printed.count, 3)
        XCTAssertEqual(printed, logged.filter { $0.moduleID == nil }.map(\.publicText))
        XCTAssertEqual(logged.filter { $0.moduleID == "Private%20ID%2B1" }.count, 1)
        XCTAssertEqual(logged.compactMap(\.moduleID).count, 8)
        for line in logged {
            XCTAssertNil(line.path)
            let text = line.publicText
            XCTAssertLessThan(text.utf8.count, 768)
            for secret in ["Private", "class", "verbs", "Café", "My Notes", "fixture.invalid", "reader", ".lamp", "/"] {
                XCTAssertFalse(text.contains(secret), text)
            }
        }
        for text in printed {
            XCTAssertNotNil(text.range(of: #"^LIBRARY PREFLIGHT (highlights|notes|devotional)( [A-Za-z]+=\d+)+ source=webdav ms=2$"#,
                                       options: .regularExpression), text)
        }
    }

    func testReadOnly() throws {
        let store = try UserModulesFixture.settled(in: self)
        let url = store.fileURL
        let bytes = try Data(contentsOf: url)
        // URL resource values can return the first lookup's cached date.
        func modificationDate() throws -> Date {
            let attributes = try FileManager.default.attributesOfItem(atPath: url.path)
            return try XCTUnwrap(attributes[.modificationDate] as? Date)
        }
        let date = try modificationDate()
        _ = try Scan.read(ModuleDatabase(readOnlyAt: url), source: source)
        XCTAssertEqual(try Data(contentsOf: url), bytes)
        XCTAssertEqual(try modificationDate(), date)
        let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
        let code = try String(contentsOf: root.appendingPathComponent("Lamp Bible/Data/Sync/PersonalConversionPreflight.swift"),
                              encoding: .utf8)
        for forbidden in ["LampLibrary(", "PhoneLibrary", "DatabaseQueue(", ".write", "NoteMedia.expectedURL", "digest("] {
            XCTAssertFalse(code.contains(forbidden), forbidden)
        }
    }

    func testLaunchOrder() throws {
        let store = try UserModulesFixture.settled(in: self)
        var printed: [String] = []
        var logged: [LibraryConversionPreflight.LogLine] = []
        LibraryConversionPreflight.atLaunch(modules: store.fileURL, settings: webdav, availableBytes: { _ in .max },
                                            stdout: { printed.append($0) }, log: { logged.append($0) })
        XCTAssertEqual(printed, logged.filter { $0.moduleID == nil }.map(\.publicText))
        XCTAssertEqual(printed.map { String($0.split(separator: " ").dropFirst(2).first ?? "") },
                       ["quiz", "plan", "dictionary", "book", "commentary", "translation", "highlights", "notes", "devotional"])
    }
}

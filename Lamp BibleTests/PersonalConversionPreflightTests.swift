import SQLite3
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
            .init(kind: .highlights, installedUnknown: true, modules: [
                .init(id: "heb1-highlights-2", role: .collection, items: 2, counts: marks, path: "Highlights/heb1-highlights-2.lamp"),
                .init(id: "personal-highlights-HEB1", role: .collection, items: 2, counts: marks, path: "Highlights/personal-highlights-HEB1.lamp"),
                .init(id: "verbs", role: .collection, items: 2, counts: marks, path: "Highlights/verbs.lamp")
            ], ledger: [
                .init(kind: .highlightSet, rows: 3, deletions: 0), .init(kind: .highlight, rows: 6, deletions: 0),
                .init(kind: .highlightTheme, rows: 6, deletions: 0)
            ]),
            .init(kind: .notes, installedUnknown: true, modules: [
                .init(id: "class", role: .readOnly, items: 1, counts: [.noRecord: 1, .readOnlyNoServerCopy: 1], path: "Notes/class.lamp"),
                .init(id: "notes", role: .collection, items: 2, counts: [.noRecord: 1], path: "Notes/notes.lamp"),
                .init(id: UserModulesFixture.extraNotes, role: .editable, items: 1, counts: [.invalidID: 1, .noRecord: 1], path: "Notes/\(UserModulesFixture.extraNotes).lamp")
            ], ledger: [.init(kind: .note, rows: 4, deletions: 2)]),
            .init(kind: .devotional, installedUnknown: true, modules: [
                .init(id: "daily", role: .readOnly, items: 1, counts: [.noRecord: 1, .readOnlyNoServerCopy: 1], path: "Writing/daily.lamp"),
                .init(id: "writing", role: .collection, items: 2, counts: [.noRecord: 1, .relatedIDs: 1, .differentSeriesID: 2], path: "Writing/writing.lamp")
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
                       source: String? = nil, additional: [String] = [], file: StaticString = #filePath, line: UInt = #line) throws {
        let reports = try Scan.read(store, source: source)
        XCTAssertEqual(reports.map(\.kind), [.highlights, .notes, .devotional], file: file, line: line)
        for report in reports {
            var expected = kind == nil || kind == report.kind ? [blocker] + additional : []
            // The fixture also holds class.lamp and daily.lamp without agreed revisions.
            if report.modules.contains(where: { $0.role == .readOnly }) { expected.append("readOnlyNoServerCopy") }
            XCTAssertEqual(report.blockers.sorted(), expected.sorted(), report.kind.rawValue, file: file, line: line)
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
        try store.userDatabase.prepareBackendTransition(previousSettings: .default)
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

    func testSharedLaunchInputs() throws {
        let store = try clean()
        let inputs = try LibraryConversionPreflight.Inputs(store, source: source)
        try store.markPendingModulePublication(moduleId: "notes", type: .notes)
        var records = LampSyncFileRecords()
        records.sources[source, default: .init()].files["Notes/notes.lamp"] = .init(pendingRevision: "pending")
        try store.saveLibraryRecords(records, source: source)

        let reports = try Scan.read(store, inputs: inputs)
        XCTAssertEqual(reports.flatMap(\.blockers), ["readOnlyNoServerCopy", "readOnlyNoServerCopy"])
        let fresh = try XCTUnwrap(Scan.read(store, source: source).first { $0.kind == .notes })
        XCTAssertEqual(fresh.blockers, ["pendingPublication", "hasStoredWork", "pendingRevision", "readOnlyNoServerCopy"])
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
        XCTAssertFalse(try Scan.read(store, source: nil).contains { $0.installedUnknown })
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

    func testSameTextDifferentMetadata() throws {
        let store = try clean()
        try store.write { db in
            try db.execute(sql: """
                INSERT INTO note_entries (id, module_id, verse_id, book, chapter, verse, content)
                SELECT 'alternate', module_id, verse_id, book, chapter, verse, content FROM note_entries WHERE module_id = 'class'
                """)
        }
        for (column, value) in [
            ("title", "Another title"), ("verse_refs_json", "[1001002]"),
            ("footnotes_json", #"[{"id":"1","content":{"text":"rich"}}]"#),
            ("media_json", #"[{"filename":"photo.png"}]"#)
        ] {
            try store.write { db in
                try db.execute(sql: "UPDATE note_entries SET \(column) = ? WHERE id = 'alternate'", arguments: [value])
            }
            try check(store, "differingPairs", .notes)
            try store.write { db in
                try db.execute(sql: "UPDATE note_entries SET \(column) = NULL WHERE id = 'alternate'")
            }
        }
        let notes = try XCTUnwrap(Scan.read(store, source: nil).first { $0.kind == .notes })
        XCTAssertEqual(notes.count(.duplicateVerses), 1)
        XCTAssertEqual(notes.blockers, ["readOnlyNoServerCopy"])
    }

    func testReadOnlyPaths() throws {
        let store = try clean()
        try store.write { db in
            try db.execute(sql: """
                UPDATE modules SET file_path = 'other.lamp' WHERE id IN ('class', 'daily', 'notes', 'writing')
                """)
        }
        var records = LampSyncFileRecords()
        records.sources[source, default: .init()].files["Notes/other.lamp"] = .init(pendingRevision: "pending")
        try store.saveLibraryRecords(records, source: source)
        let reports = try Scan.read(store, source: source)
        XCTAssertEqual(reports.map { $0.count(.pathMismatch) }, [0, 1, 1])
        XCTAssertEqual(reports.map(\.blockers), [[], ["pendingRevision", "pathMismatch"], ["pathMismatch", "readOnlyNoServerCopy"]])
    }

    func testHighlightIDs() throws {
        let store = try clean()
        for id in ["review", "REVIEW", "marks+1", ".hidden", "", "a\0b"] {
            try store.write { db in
                // A bound String would stop at the NUL.
                let bytes = Data(id.utf8)
                try db.execute(sql: """
                    INSERT INTO modules (id, type, name, file_path, is_editable)
                    VALUES (CAST(? AS TEXT), 'highlights', 'Marks', '', 1);
                    INSERT INTO highlight_sets (id, module_id, name, translation_id, created, last_modified)
                    VALUES (?, CAST(? AS TEXT), 'Set', 'HEB1', 1, 1)
                    """, arguments: [bytes, "set-" + id, bytes])
            }
        }
        let report = try XCTUnwrap(Scan.read(store, source: nil).first { $0.kind == .highlights })
        XCTAssertEqual(report.blockers, ["invalidPath"])
        XCTAssertEqual(report.count(.idCollision), 1)
        XCTAssertEqual(report.count(.foldedID), 2)
        XCTAssertEqual(report.count(.invalidID), 3)
        XCTAssertEqual(report.count(.invalidPath), 3)
    }

    func testCanonicalDeletion() throws {
        let store = try clean()
        try store.write { db in
            try db.execute(sql: """
                UPDATE note_entries SET id = 'legacy', last_modified = 10 WHERE module_id = 'class';
                INSERT INTO personal_sync_ledger (kind, item_key, present_since, deleted_at)
                VALUES ('note', 'class:1001001', 10050, 10050);
                """)
        }
        let report = try XCTUnwrap(Scan.read(store, source: nil).first { $0.kind == .notes })
        XCTAssertEqual(report.count(.deletedNotes), 1)
        XCTAssertEqual(report.blockers, ["readOnlyNoServerCopy"])
        try store.write { db in
            try db.execute(sql: "UPDATE personal_sync_ledger SET present_since = 10051 WHERE item_key = 'class:1001001'")
        }
        XCTAssertEqual(try Scan.read(store, source: nil).first { $0.kind == .notes }?.count(.deletedNotes), 0)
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

    func testReadOnlyWritingPicture() throws {
        let store = try clean()
        try store.write { db in
            try db.execute(sql: """
                UPDATE devotional_entries SET media_json = '[{"filename":"missing.png"}]' WHERE module_id = 'daily'
                """)
        }
        let report = try XCTUnwrap(Scan.read(store, source: nil).first { $0.kind == .devotional })
        XCTAssertEqual(report.count(.readOnlyMissingPictures), 1)
        XCTAssertEqual(report.count(.missingPictures), 0)
        XCTAssertEqual(report.blockers, ["readOnlyMissingPictures", "readOnlyNoServerCopy"])
        try store.write { try $0.execute(sql: "UPDATE modules SET is_editable = 1 WHERE id = 'daily'") }
        try check(store, "missingPictures", .devotional)
    }

    func testInvalidMediaAndWritingRole() throws {
        let store = try clean()
        try store.write { db in
            try db.execute(sql: """
                UPDATE devotional_entries SET media_json = '{' WHERE module_id = 'writing';
                UPDATE note_entries SET media_json = '{' WHERE module_id = 'class';
                """)
        }
        try check(store, "invalidMedia", .devotional)
        try store.write { try $0.execute(sql: "UPDATE modules SET is_editable = 0 WHERE id = 'writing'") }
        let reports = try Scan.read(store, source: nil)
        XCTAssertEqual(reports.flatMap(\.blockers), ["readOnlyNoServerCopy", "invalidMedia", "readOnlyNoServerCopy"])
        XCTAssertEqual(reports.map { $0.count(.invalidMedia) }, [0, 1, 2])
        XCTAssertEqual(reports.map { $0.count(.missingPictures) }, [0, 0, 0])
        XCTAssertEqual(reports.flatMap(\.modules).first { $0.id == "writing" }?.role, .readOnly)
    }

    private func orphanConflict(_ kind: ModuleType, _ module: String, _ key: String, additional: [String] = []) throws {
        let store = try clean()
        try store.write { db in
            try db.execute(sql: """
                INSERT INTO sync_pending_module_conflicts (module_id, type, entry_key, payload) VALUES (?, ?, ?, X'00')
                """, arguments: [module, kind.rawValue, key])
        }
        try check(store, "orphanConflicts", kind, additional: additional)
    }

    func testOrphanNoteConflict() throws {
        try orphanConflict(.notes, "class", "1001003", additional: ["conflicts"])
    }
    func testOrphanWritingConflict() throws { try orphanConflict(.devotional, "daily", "Café", additional: ["conflicts"]) }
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
        let report = try XCTUnwrap(Scan.read(store, source: nil).first { $0.kind == .highlights })
        XCTAssertEqual(report.settlesByPass(.webdav), "noSet")
        XCTAssertEqual(report.settlesByPass(.none), "none")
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
                UPDATE note_entries SET id = 'alternate', record_change_tag = 'tag',
                    footnotes_json = '[{"id":"1","content":{"text":"rich"}},{"id":"2"},{"content":[]},{"content":null}]'
                    WHERE module_id = 'class';
                INSERT INTO personal_sync_ledger (kind, item_key, deleted_at) VALUES ('note', 'alternate', 1);
                UPDATE devotional_entries SET subscription_id = 'sub', is_read_only = 1, record_change_tag = 'tag' WHERE id = 'morning';
                """)
        }
        try FileManager.default.moveItem(at: store.documentsURL.appendingPathComponent("NoteMedia/notes/1001001/map.png"),
                                         to: store.documentsURL.appendingPathComponent("NoteMedia/unused.png"))
        try Data().write(to: store.documentsURL.appendingPathComponent("WritingMedia/unused.png"))
        let reports = try Scan.read(store, source: nil)
        XCTAssertEqual(reports.flatMap(\.blockers), ["readOnlyNoServerCopy", "readOnlyNoServerCopy"])
        let notes = try XCTUnwrap(reports.first { $0.kind == .notes })
        XCTAssertEqual(notes.count(.flattenedFootnotes), 2)
        for field in [Scan.Check.renamedNotes, .renamedLedger,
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
        let common = "hasStoredWork,pendingManifestChange,pendingPublication"
        XCTAssertEqual(reports.map { $0.settlesByPass(.webdav) }, [common, common + ",pendingRevision", common + ",pendingRevision"])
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
            XCTAssertTrue(text.contains(" installedUnknown=1 "))
            XCTAssertNotNil(text.range(of: #"^LIBRARY PREFLIGHT (highlights|notes|devotional)( [A-Za-z]+=\d+)+ settlesByPass=none( [A-Za-z]+=\d+)+ source=webdav ms=2$"#,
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

final class LibraryRecordsMoveTests: XCTestCase {
    private func fixture() throws -> ModuleDatabase {
        let store = try UserModulesFixture.empty(in: self)
        let root = store.phone.library.rootURL
        let documents = store.documentsURL
        var removed = LampSyncRemovedModules()
        removed.record("Notes/old.lamp", at: 42)
        try removed.save(toLibraryAt: root)
        let library = try DatabaseQueue(path: root.appendingPathComponent("UserData.sqlite").path)
        try library.write { db in
            try db.execute(sql: """
                CREATE TABLE rescued_items(kind TEXT, item_key TEXT, new_key TEXT);
                INSERT INTO rescued_items VALUES ('devotional', 'old', 'copy'), ('notes', 'lost', 'other');
                CREATE TABLE personal_devotionals(id TEXT, last_modified INTEGER);
                INSERT INTO personal_devotionals VALUES ('held', 1);
                CREATE TABLE personal_sync_ledger(kind TEXT, item_key TEXT, present_since INTEGER, deleted_at INTEGER);
                INSERT INTO personal_sync_ledger VALUES (?, 'lost', 1, 2), (?, 'old', 3, 2);
                CREATE TABLE highlight_sets(id TEXT, module_id TEXT);
                INSERT INTO highlight_sets VALUES ('one', NULL), ('two', 'named');
                """, arguments: [LampPersonalItemKind.devotional.rawValue, LampPersonalItemKind.devotional.rawValue])
        }
        for kind: ModuleType in [.book, .commentary, .dictionary] {
            try store.saveModule(Module(id: kind.rawValue, type: kind, name: "Test", filePath: "\(kind.rawValue).lamp"))
        }
        try store.write { db in
            try db.execute(sql: """
                INSERT INTO library_claims VALUES ('devotional', 1), ('highlights', 1);
                INSERT INTO sync_file_records(source, path, offered, updated_at) VALUES
                    ('a', 'one', NULL, 1), ('a', 'two', CAST('{"a":"b"}' AS BLOB), 2),
                    ('b', 'one', CAST('{"a":1}' AS BLOB), 1);
                INSERT INTO sync_pending_manifest_changes(source, path, change, at) VALUES
                    ('a', 'one', 'write', 1), ('a', 'two', 'delete', 2), ('b', 'one', 'delete', 3),
                    ('b', 'two', 'delete', 4), ('c', 'three', 'write', 5), ('c', 'four', 'future', 6);
                """)
        }
        func put(_ url: URL) throws {
            try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            try Data("fixture".utf8).write(to: url)
        }
        let reviews = LampWritingReviewStore(rootURL: documents)
        try put(reviews.url(writingID: "held"))
        try put(reviews.url(writingID: "old", document: "Draft.md"))
        for id in ["held", "old", "lost"] {
            try put(LibrarySyncPass.documentStore(in: documents).folderURL(writingID: id).appendingPathComponent("letter.md"))
        }
        for path in ["ModuleMediaCache/book/image.png", "ModuleMediaCache/book/maps/image.png",
                     "CommentaryMediaCache/commentary/image.png", "CommentaryMediaCache/commentary/sub/invalid.png",
                     "DictionaryMediaCache/dictionary/image.png"] {
            try put(documents.appendingPathComponent(path))
        }
        return store
    }

    func testLaunchRunsAtUtilityPriority() async throws {
        let store = try fixture()
        let emitted = expectation(description: "Scheduled preflight finished")
        LibraryRecordsMove.schedule(database: store) { _ in
            XCTAssertEqual(Task.currentPriority, .utility)
            emitted.fulfill()
        }
        await fulfillment(of: [emitted], timeout: 10)
    }

    func testPicturesUnknownUntilListingLoads() async throws {
        let store = try fixture()
        try store.write { try $0.execute(sql: "INSERT INTO library_claims VALUES ('book', 1)") }
        XCTAssertNil(store.phone.installedModuleFiles)
        var line = ""
        await LibraryRecordsMove.preflight(database: store, emit: { line = $0 })
        XCTAssertTrue(line.contains(" pictures=unknown "), line)
        XCTAssertFalse(line.contains("unplaceable="), line)
    }

    func testCountsEverySourceAndFileClass() async throws {
        let store = try fixture()
        try await store.phone.load(files: { [] })
        var logs: [LibraryConversionPreflight.LogLine] = []
        var lines: [String] = []
        await LibraryRecordsMove.preflight(database: store, activeSource: "a",
            rejected: ["a": ["one": "x", "two": "y"], "b": ["one": "z"]], capacity: { _ in 987 },
            emit: { lines.append($0) }, log: { logs.append($0) })
        XCTAssertEqual(logs, lines.map { .init(publicText: $0) })
        XCTAssertEqual(lines, ["LIBRARY PREFLIGHT sync claimed=devotional,highlights"
            + " active[records=2 badOffers=0 writes=1 deletes=1 noRevision=1] source2[records=1 badOffers=1 writes=0 deletes=2 noRevision=2]"
            + " source3[records=0 badOffers=0 writes=1 deletes=0 unknown=1]"
            + " marks=2 documents=3 rescuedOldWorkspaces=1 orphanWorkspaces=1 sweepable=1"
            + " bookPictures=2 commentaryPictures=1 dictionaryPictures=1 unplaceable=1"
            + " removals=1 setsWithoutModuleID=1 rejectedHighlights=3 availableBytes=987"])
    }

    func testBothStoresAndDocumentsStayReadOnly() async throws {
        let store = try fixture()
        func snapshot() throws -> [String: Data] {
            let fm = FileManager.default
            let root = store.documentsURL
            var files: [String: Data] = [:]
            for path in try fm.subpathsOfDirectory(atPath: root.path) {
                let url = root.appendingPathComponent(path)
                files[path] = try url.hasDirectoryPath ? Data() : Data(contentsOf: url)
            }
            return files
        }
        // Establish SQLite's WAL read mark for the fixture's final commit
        // before comparing every file, including the shared memory index.
        _ = try ModuleDatabase(readOnlyAt: store.fileURL)
        let before = try snapshot()
        var connections = 0
        await LibraryRecordsMove.preflight(database: store, probe: { db in
            connections += 1
            XCTAssertEqual(try? Int.fetchOne(db, sql: "PRAGMA busy_timeout"), 5000, "Connection \(connections)")
            XCTAssertEqual(sqlite3_db_readonly(db.sqliteConnection, "main"), 1)
        })
        XCTAssertEqual(connections, 2)
        XCTAssertEqual(try snapshot(), before)
    }

    func testRescueLinkProtectsUnheldFolderFromOrphanCount() async throws {
        let store = try fixture()
        let docs = store.documentsURL
        try FileManager.default.removeItem(at: LampWritingReviewStore(rootURL: docs).directoryURL)
        try FileManager.default.removeItem(at: LibrarySyncPass.documentStore(in: docs).folderURL(writingID: "lost"))
        var line = ""
        await LibraryRecordsMove.preflight(database: store, emit: { line = $0 })
        XCTAssertTrue(line.contains("rescuedOldWorkspaces=1 orphanWorkspaces=0 sweepable=0"), line)
    }

    @MainActor func testReadsLeaveMain() async throws {
        let store = try await Task.detached { try self.fixture() }.value
        var probes = 0
        await LibraryRecordsMove.preflight(database: store, capacity: { _ in
            XCTAssertFalse(Thread.isMainThread)
            probes += 1
            return nil
        }, probe: { _ in
            XCTAssertFalse(Thread.isMainThread)
            probes += 1
        })
        XCTAssertEqual(probes, 3)
        // Swift 5 can also hop executors implicitly. Pin the guarantee.
        let file = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("Lamp Bible/Data/Sync/LibraryRecordsMove.swift")
        let source = try String(contentsOf: file, encoding: .utf8)
        XCTAssertNotNil(source.range(of: #"@concurrent\s+static func preflight\("#, options: .regularExpression))
    }
}

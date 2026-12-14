import Foundation
import GRDB
import LampCore
import LampModuleKit
import XCTest
@testable import Lamp_Bible

final class PersonalConversionDryRunTests: XCTestCase {
    private typealias Run = PersonalConversionDryRun
    private let fm = FileManager.default

    // Replace the refused module and just the unsupported links and series
    // IDs. Keep the blocks, Markdown, pictures, footnotes and NULL lists.
    private func settled() throws -> ModuleDatabase {
        let store = try UserModulesFixture.settled(in: self)
        try store.write { db in
            try db.execute(sql: "DELETE FROM modules WHERE id = ?", arguments: [UserModulesFixture.extraNotes])
            try db.execute(sql: """
                UPDATE devotional_entries SET related_ids = NULL, series_id = series_name
                WHERE module_id = 'writing'
                """)
        }
        try store.saveModule(Module(id: "group", type: .notes, name: "Private group", filePath: "group.lamp", isEditable: true))
        try store.saveImportedNoteEntry(NoteEntry(
            id: "group:1001001", moduleId: "group", verseId: 1_001_001, content: "Read together.", lastModified: 123
        ))
        return store
    }

    private func diagnostic(_ store: ModuleDatabase, kind: ModuleType? = nil) throws -> Run {
        let reader = try ModuleDatabase(readOnlyAt: store.fileURL)
        let reports = try PersonalConversionPreflight.read(reader, source: nil)
        return Run(database: reader, reports: reports.filter { kind == nil || $0.kind == kind })
    }

    private func assertEqual(_ reports: [Run.Report], file: StaticString = #filePath, line: UInt = #line) {
        XCTAssertEqual(reports.map(\.kind), [.highlights, .notes, .devotional], file: file, line: line)
        XCTAssertEqual(reports.map { $0.modules.count }, [3, 3, 2], file: file, line: line)
        for report in reports {
            XCTAssertEqual(report.total.differences, [:], report.kind.rawValue, file: file, line: line)
        }
    }

    func testSettledPersonalKindsAndPublicLogs() async throws {
        let store = try settled()
        var lines: [Run.Line] = []
        let reports = await (try diagnostic(store)).run { lines.append($0) }
        assertEqual(reports)
        XCTAssertEqual(reports.map { $0.total.items }, [6, 4, 3])
        // Even a footnote with plain words loses its ID and array structure.
        let writing = try XCTUnwrap(lines.first { $0.publicText.hasPrefix("LIBRARY DRYRUN devotional count=") })
        XCTAssertTrue(writing.publicText.contains(" richFootnotes=1 richSummary=0 searchTextChanged=1 "))
        XCTAssertTrue(writing.publicText.contains(" unreferencedFiles=0"))
        XCTAssertEqual(lines.count, 11)
        XCTAssertEqual(lines.compactMap(\.moduleID).count, 8)
        for line in lines {
            XCTAssertNotNil(line.publicText.range(
                of: #"^LIBRARY DRYRUN (highlights|notes|devotional)( module)?( [a-zA-Z]+=\d+)+$"#,
                options: .regularExpression
            ), line.publicText)
            XCTAssertNil(line.path)
        }
    }

    func testOriginalFixtureReportsRejectedModuleAndUnrepresentedFields() async throws {
        let store = try UserModulesFixture.settled(in: self)
        let reports = await (try diagnostic(store)).run { _ in }
        XCTAssertEqual(reports.map(\.kind), [.highlights, .notes, .devotional])
        XCTAssertEqual(reports.map { $0.total.differences }, [
            [:],
            [.refused: 1], // Core refuses extraNotes' module ID.
            [.notKept: 3] // One related_ids and two series IDs distinct from their names.
        ])
    }

    func testPlainWrapperRichSummaryAndUnreferencedPicture() async throws {
        let store = try settled()
        try store.write { db in
            try db.execute(sql: """
                UPDATE devotional_entries SET
                    summary_json = '{"text":"Reading Genesis.","annotations":[{"type":"italic","start":0,"end":7}]}'
                WHERE id = 'Café';
                UPDATE devotional_entries SET
                    content_json = '[{"type":"paragraph","content":{"text":"  Keep the indent."}}]'
                WHERE id = 'Cafe\u{301}'
                """)
        }
        let spare = store.documentsURL.appendingPathComponent("WritingMedia/writing/Café/spare.png")
        try Data([1]).write(to: spare)
        var run = try diagnostic(store, kind: .devotional)
        run.afterStage = { _, root in
            XCTAssertFalse(FileManager.default.fileExists(atPath: root.appendingPathComponent("Media/Devotionals/Café/spare.png").path))
        }
        var lines: [Run.Line] = []
        let reports = await run.run { lines.append($0) }
        XCTAssertEqual(reports.first?.total.differences, [:])
        let line = try XCTUnwrap(lines.first?.publicText)
        XCTAssertTrue(line.contains(" richFootnotes=1 richSummary=1 searchTextChanged=2 "), line)
        XCTAssertTrue(line.contains(" unreferencedFiles=1"), line)
        XCTAssertEqual(try Data(contentsOf: spare), Data([1]))
    }

    // Plant one change in the scratch library between import and export.
    private func check(_ expected: [Run.Difference: Int], kind: ModuleType = .notes, sql: String,
                       file: StaticString = #filePath, line: UInt = #line) async throws {
        let store = try settled()
        var run = try diagnostic(store, kind: kind)
        run.afterStage = { _, root in
            let queue = try DatabaseQueue(path: root.appendingPathComponent("UserData.sqlite").path)
            try await queue.write { try $0.execute(sql: sql) }
            try queue.close()
        }
        let results = await run.run { _ in }
        XCTAssertEqual(results.first?.total.differences, expected, file: file, line: line)
    }

    func testMissingFirstItemLeavesOtherRowsAligned() async throws {
        try await check([.item: 1], sql: "DELETE FROM personal_notes WHERE id = 'personal-notes:1001001'")
    }

    func testMissingFirstHighlightDoesNotRenumberTheRest() async throws {
        try await check([.item: 1], kind: .highlights, sql: """
            DELETE FROM highlights WHERE set_id = 'personal-highlights:HEB1' AND sc = 0
            """)
    }

    func testChangedHighlightStyleIsADifferentSpan() async throws {
        // The old span is gone and a new one occupies the same offsets.
        try await check([.item: 2], kind: .highlights, sql: """
            UPDATE highlights SET style = 1 WHERE set_id = 'personal-highlights:HEB1' AND sc = 7
            """)
    }

    func testNonemptyTagsAndScripturesStillMatter() async throws {
        try await check([.column: 1, .json: 1], kind: .devotional, sql: """
            UPDATE personal_devotionals SET tags_json = '[]', key_scriptures_json = '[]' WHERE id = 'Café'
            """)
    }

    func testChangedWritingTextStillMatters() async throws {
        // Three changed JSON fields and their resulting search text.
        try await check([.json: 3, .column: 1], kind: .devotional, sql: """
            UPDATE personal_devotionals SET summary = 'Different', footnotes = 'Other words',
                content_json = '[{"type":"paragraph","content":{"text":"Replacement"}}]' WHERE id = 'Café'
            """)
    }

    func testChangedColumn() async throws {
        try await check([.column: 1], sql: "UPDATE personal_notes SET last_modified = 456 WHERE id = 'group:1001001'")
    }

    func testChangedJSONValue() async throws {
        try await check([.json: 1], sql: """
            UPDATE personal_notes SET verse_refs_json = '[43001002]' WHERE id = 'personal-notes:1001001'
            """)
    }

    func testEquivalentJSON() async throws {
        try await check([:], sql: """
            UPDATE personal_notes SET media_json = '  ' || media_json || '  ' WHERE id = 'personal-notes:1001001'
            """)
    }

    func testMissingLedgerEntry() async throws {
        try await check([.ledger: 1], sql: "DELETE FROM personal_sync_ledger WHERE item_key = 'personal-notes:1001002'")
    }

    func testChangedSetModuleID() async throws {
        try await check([.moduleID: 1], kind: .highlights, sql: """
            UPDATE highlight_sets SET module_id = 'other' WHERE id = 'personal-highlights:HEB1'
            """)
    }

    func testChangedConflictCount() async throws {
        let store = try settled()
        let local = try XCTUnwrap(store.getNoteEntry(id: "personal-notes:1001001"))
        var cloud = local
        cloud.content = "A private alternative."
        try store.replacePendingModuleConflicts(
            moduleId: "notes", type: .notes,
            conflicts: [NoteConflict(id: "1001001", verseId: local.verseId, localEntry: local, cloudEntry: cloud)],
            key: { $0.id }
        )
        var run = try diagnostic(store, kind: .notes)
        run.afterStage = { _, root in
            let library = LampLibrary(rootURL: root)
            let pending = try await library.pendingSyncConflicts()
            XCTAssertEqual(pending.count, 1)
            try await library.discardSyncConflict(id: XCTUnwrap(pending.first).id)
        }
        let reports = await run.run { _ in }
        XCTAssertEqual(reports.first?.total.differences, [.conflicts: 1])
    }

    func testPictureDigest() async throws {
        let store = try settled()
        var run = try diagnostic(store, kind: .notes)
        run.afterStage = { _, root in
            let picture = root.appendingPathComponent("Media/Notes/1001001/map.png")
            var bytes = try Data(contentsOf: picture)
            bytes[0] ^= 1
            try bytes.write(to: picture)
        }
        let reports = await run.run { _ in }
        XCTAssertEqual(reports.first?.total.differences, [.picture: 1])
    }

    func testMissingWritingPictureDoesNotHideTheOtherModules() async throws {
        let store = try settled()
        var run = try diagnostic(store, kind: .devotional)
        run.afterStage = { _, root in
            try FileManager.default.removeItem(at: root.appendingPathComponent("Media/Devotionals/Café/map.png"))
        }
        let reports = await run.run { _ in }
        let report = try XCTUnwrap(reports.first)
        XCTAssertEqual(report.modules.count, 2)
        XCTAssertEqual(report.total.differences[.refused], 1)
        XCTAssertGreaterThan(report.total.differences[.picture] ?? 0, 0)
    }

    func testPopulatedDroppedColumn() async throws {
        let store = try settled()
        try store.write { db in
            try db.execute(sql: "UPDATE note_entries SET record_change_tag = 'private' WHERE id = 'group:1001001'")
        }
        let reports = await (try diagnostic(store, kind: .notes)).run { _ in }
        XCTAssertEqual(reports.first?.total.differences, [.notKept: 1])
    }

    func testFirstConversionKeepsDeletedItemsIncludingEmptySet() async throws {
        let store = try settled()
        try store.write { db in
            try db.execute(sql: """
                DELETE FROM highlights WHERE set_id = 'personal-highlights:HEB1';
                DELETE FROM highlight_themes WHERE set_id = 'personal-highlights:HEB1';
                UPDATE personal_sync_ledger SET deleted_at = 4000000000000
                """)
        }
        var run = try diagnostic(store)
        run.afterStage = { kind, root in
            let library = LampLibrary(rootURL: root)
            let ledger = try await library.personalDeletionLedger()
            let key: (LampPersonalItemKind, String)
            switch kind {
            case .notes: key = (.note, "personal-notes:1001001")
            case .devotional: key = (.devotional, "Café")
            default:
                key = (.highlightSet, "personal-highlights:HEB1")
                let sets = try await library.highlightSets()
                XCTAssertEqual(sets.first { $0.id == key.1 }?.moduleID, "personal-highlights-HEB1")
            }
            let entry = try XCTUnwrap(ledger.entry(key.0, key.1))
            XCTAssertEqual(entry.deletedAt, 4_000_000_000_000)
            XCTAssertGreaterThan(try XCTUnwrap(entry.presentSince), 4_000_000_000_000)
        }
        let reports = await run.run { _ in }
        assertEqual(reports)
        XCTAssertEqual(reports.map { $0.total.items }, [4, 4, 3])
    }

    private struct FileState: Equatable {
        let modified: Date
        let bytes: Data?
    }

    private func snapshot(_ documents: URL, excludingScratch: Bool = false) throws -> [String: FileState] {
        let paths = try fm.subpathsOfDirectory(atPath: documents.path)
        var files: [String: FileState] = [:]
        for path in [""] + paths {
            if excludingScratch && (path.isEmpty || path == "PersonalConversionDryRun"
                                    || path.hasPrefix("PersonalConversionDryRun/")) { continue }
            let url = documents.appendingPathComponent(path)
            let attributes = try fm.attributesOfItem(atPath: url.path)
            let modified = try XCTUnwrap(attributes[.modificationDate] as? Date)
            let regular = attributes[.type] as? FileAttributeType == .typeRegular
            files[path] = FileState(modified: modified, bytes: regular ? try Data(contentsOf: url) : nil)
        }
        return files
    }

    private func scratchFolder(for root: URL) -> URL {
        root.deletingLastPathComponent().deletingLastPathComponent()
    }

    func testLeavesDocumentsStoresAndAppLibraryAloneAndRemovesScratch() async throws {
        let store = try settled()
        let documents = store.documentsURL
        let user = documents.appendingPathComponent("UserData/user.db")
        try fm.createDirectory(at: user.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data("Private settings".utf8).write(to: user)
        _ = try await store.phone.conversionLibrary.highlightSets()
        // Take the baseline after item 1 has opened its reader. SQLite
        // registers that connection in the WAL shared-memory index.
        var run = try diagnostic(store)
        let before = try snapshot(documents)
        // Give this run its own tmp so XCTest and other tasks cannot
        // change the snapshot. Simulate an interrupted earlier launch.
        let tmp = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        let parent = tmp.appendingPathComponent("PersonalConversionDryRun", isDirectory: true)
        let abandoned = parent.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try fm.createDirectory(at: abandoned, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: tmp) }
        try Data([1]).write(to: abandoned.appendingPathComponent("private.lamp"))
        try Data([2]).write(to: tmp.appendingPathComponent("unrelated"))
        run.temporaryDirectory = tmp
        let outside = try snapshot(tmp, excludingScratch: true)
        var folders: [URL] = []
        run.afterStage = { kind, root in
            XCTAssertFalse(Thread.isMainThread)
            XCTAssertTrue(FileManager.default.fileExists(atPath: root.path))
            let folder = self.scratchFolder(for: root)
            XCTAssertEqual(folder.deletingLastPathComponent().standardizedFileURL.path, parent.standardizedFileURL.path)
            XCTAssertFalse(self.fm.fileExists(atPath: abandoned.path))
            XCTAssertEqual(try self.snapshot(tmp, excludingScratch: true), outside)
            folders.append(folder)
            if kind == .devotional {
                XCTAssertTrue(FileManager.default.fileExists(atPath: root.appendingPathComponent("Media/Devotionals/Café/map.png").path))
            }
        }
        let reports = await run.run { _ in }
        assertEqual(reports)
        XCTAssertEqual(folders.count, 3)
        for folder in folders { XCTAssertFalse(fm.fileExists(atPath: folder.path)) }
        XCTAssertEqual(try snapshot(tmp, excludingScratch: true), outside)
        let after = try snapshot(documents)
        XCTAssertEqual(Set(after.keys), Set(before.keys))
        for (path, state) in before { XCTAssertEqual(after[path], state, path) }
    }

    func testErrorReportsOnlyTypeAndRemovesScratch() async throws {
        struct Broken: Error { let detail: String }
        let store = try settled()
        var run = try diagnostic(store)
        var folder: URL?
        run.afterStage = { kind, root in
            guard kind == .highlights else { return }
            folder = self.scratchFolder(for: root)
            throw Broken(detail: "Private text at \(root.path)")
        }
        var lines: [Run.Line] = []
        let reports = await run.run { lines.append($0) }
        XCTAssertEqual(reports.map(\.kind), [.notes, .devotional])
        XCTAssertEqual(reports.map { $0.total.differences }, [[:], [:]])
        XCTAssertEqual(lines.first, .init(publicText: "LIBRARY DRYRUN highlights readFailed=Broken"))
        XCTAssertEqual(lines.filter { $0.moduleID == nil }.count, 3)
        XCTAssertFalse(fm.fileExists(atPath: try XCTUnwrap(folder).path))
    }

    func testTenSecondBudgetCancelsAndRemovesScratch() async throws {
        let store = try settled()
        var run = try diagnostic(store)
        let start = ContinuousClock.now
        run.now = { start }
        let staged = AsyncStream<Void>.makeStream()
        // The worker waits for cancellation, never for real time.
        let blocked = AsyncStream<Void>.makeStream()
        var folder: URL?
        var cancelled = false
        run.sleep = { duration in
            XCTAssertEqual(duration, .seconds(10))
            for await _ in staged.stream { break }
        }
        run.afterStage = { kind, root in
            XCTAssertEqual(kind, .highlights)
            folder = self.scratchFolder(for: root)
            staged.continuation.yield()
            for await _ in blocked.stream { break }
            cancelled = Task.isCancelled
        }
        var lines: [Run.Line] = []
        let reports = await run.run {
            lines.append($0)
            // A broken timer that only logs must fail without hanging.
            blocked.continuation.finish()
        }
        XCTAssertTrue(cancelled)
        XCTAssertTrue(reports.isEmpty)
        XCTAssertEqual(lines, [
            .init(publicText: "LIBRARY DRYRUN highlights timedOut=1"),
            .init(publicText: "LIBRARY DRYRUN notes timedOut=1"),
            .init(publicText: "LIBRARY DRYRUN devotional timedOut=1")
        ])
        XCTAssertFalse(fm.fileExists(atPath: try XCTUnwrap(folder).path))
    }

    func testLaunchReusesPersonalPreflight() async throws {
        let store = try settled()
        var lines: [String] = []
        let run = try XCTUnwrap(LibraryConversionPreflight.atLaunch(
            modules: store.fileURL, settings: .default, stdout: { _ in }, log: { lines.append($0.publicText) }
        ))
        XCTAssertTrue(run.database.readOnly)
        _ = await run.run { lines.append($0.publicText) }
        let personal = try XCTUnwrap(lines.lastIndex { $0.hasPrefix("LIBRARY PREFLIGHT devotional ") })
        let first = try XCTUnwrap(lines.firstIndex { $0.hasPrefix("LIBRARY DRYRUN ") })
        XCTAssertEqual(first, personal + 1)
    }

    func testDecodingWritingDoesNotPrintPrivateDetails() throws {
        let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
        let source = try String(contentsOf: root.appendingPathComponent("Lamp Bible/Data/DevotionalModels.swift"),
                                encoding: .utf8)
        let start = try XCTUnwrap(source.range(of: "func toDevotional()"))
        let end = try XCTUnwrap(source[start.upperBound...].range(of: "func toListDevotional()"))
        XCTAssertFalse(source[start.upperBound..<end.lowerBound].contains("print("))
    }

    func testLaunchWiring() throws {
        let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
        let source = try String(contentsOf: root.appendingPathComponent("Lamp Bible/Data/Sync/LibraryConversionPreflight.swift"),
                                encoding: .utf8)
        let app = try String(contentsOf: root.appendingPathComponent("Lamp Bible/LampBibleApp.swift"), encoding: .utf8)
        let ready = try XCTUnwrap(app.range(of: "isReady = true"))
        let launch = try XCTUnwrap(app.range(of: "LibraryConversionPreflight.launchTask"))
        XCTAssertLessThan(ready.upperBound, launch.lowerBound)
        let preflight = try XCTUnwrap(source.range(of: "if let run = atLaunch("))
        let dryRun = try XCTUnwrap(source.range(of: "Task.detached(priority: .utility) { await run.run() }"))
        XCTAssertLessThan(preflight.upperBound, dryRun.lowerBound)
    }
}

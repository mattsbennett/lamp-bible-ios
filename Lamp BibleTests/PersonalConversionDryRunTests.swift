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

    private func scratchDirectory() throws -> URL {
        let url = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try fm.createDirectory(at: url, withIntermediateDirectories: false)
        addTeardownBlock { try FileManager.default.removeItem(at: url) }
        return url
    }

    private func diagnostic(_ store: ModuleDatabase, kind: ModuleType? = nil) throws -> Run {
        let reader = try ModuleDatabase(readOnlyAt: store.fileURL)
        let reports = try PersonalConversionPreflight.read(reader, source: nil)
        return Run(database: reader, reports: reports.filter { kind == nil || $0.kind == kind },
                   temporaryDirectory: try scratchDirectory())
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
        // The block writing has no Markdown definition to recover its footnote ID.
        let writing = try XCTUnwrap(lines.first { $0.publicText.hasPrefix("LIBRARY DRYRUN devotional count=") })
        XCTAssertTrue(writing.publicText.contains(" flattenedFootnotes=1 richSummary=0 searchTextChanged=1 "))
        XCTAssertTrue(writing.publicText.contains(" unreferencedFiles=0"))
        XCTAssertEqual(lines.count, 11)
        XCTAssertEqual(lines.compactMap(\.moduleID).count, 8)
        for line in lines {
            XCTAssertTrue(line.publicText.contains(" conflictCopy=0 "), line.publicText)
            let identity = line.publicText.hasPrefix("LIBRARY DRYRUN highlights count=") ? #" k10aMedianMs=\d+\.\d{2} sets=3 identity=[0-9a-f]{12}"# : ""
            XCTAssertNotNil(line.publicText.range(
                of: #"^LIBRARY DRYRUN (highlights|notes|devotional)( module)?( [a-zA-Z]+=\d+)+\#(identity)$"#,
                options: .regularExpression
            ), line.publicText)
            XCTAssertNil(line.path)
        }
    }

    func testReadOnlyFlagDoesNotSkipHighlightSets() async throws {
        let store = try settled()
        try store.write { try $0.execute(sql: "UPDATE modules SET is_editable = 0 WHERE type = 'highlights'") }
        let run = try diagnostic(store, kind: .highlights)
        let reports = await run.run { _ in }
        XCTAssertEqual(reports.first?.total.readOnlySkipped, 0)
        XCTAssertEqual(reports.first?.total.differences, [:])
    }

    func testDryRunSkipsAndCountsReadOnlyWriting() async throws {
        let store = try settled()
        try store.write { db in
            try db.execute(sql: """
                UPDATE devotional_entries SET media_json = '[{"filename":"map.png"}]',
                    content_json = '[{"type":"paragraph","content":{"text":"![Photo](lamp-media://morning/photo.png)"}}]'
                WHERE id = 'morning'
                """)
        }
        let folder = store.documentsURL.appendingPathComponent("WritingMedia/daily/morning")
        try fm.createDirectory(at: folder, withIntermediateDirectories: true)
        for name in ["map.png", "photo.png", "spare.png"] {
            try Data([1]).write(to: folder.appendingPathComponent(name))
        }
        var run = try diagnostic(store, kind: .devotional)
        run.afterStage = { _, root in
            let files = try await LampLibrary(rootURL: root).installedModuleFiles()
            XCTAssertTrue(files.isEmpty)
        }
        var lines: [Run.Line] = []
        let reports = await run.run { lines.append($0) }
        XCTAssertEqual(reports.first?.total.readOnlySkipped, 1)
        XCTAssertTrue(lines.first?.publicText.contains("readOnlySkipped=1") == true)
        XCTAssertEqual(reports.first?.unreferencedFiles, 1)
        XCTAssertEqual(lines.filter { $0.moduleID == "daily" && $0.publicText.contains("readOnlySkipped=1") }.count, 1)
    }

    func testDryRunCountsReadOnlyNotesWithoutInstallingThePhoneExport() async throws {
        var run = try diagnostic(settled(), kind: .notes)
        run.afterStage = { _, root in
            let files = try await LampLibrary(rootURL: root).installedModuleFiles()
            XCTAssertTrue(files.isEmpty, "Installed \(files.map(\.module.id))")
        }
        var lines: [Run.Line] = []
        let reports = await run.run { lines.append($0) }
        XCTAssertEqual(reports.first?.total.differences, [:])
        XCTAssertTrue(lines.first?.publicText.contains("readOnlySkipped=1") == true)
        XCTAssertEqual(lines.filter { $0.moduleID == "class" && $0.publicText.contains("readOnlySkipped=1") }.count, 1)
    }

    func testFailedTimingKeepsHighlightCountsAndIdentity() async throws {
        var run = try diagnostic(settled(), kind: .highlights)
        run.timingRead = { _, _, _ in throw CocoaError(.fileReadUnknown) }
        var lines: [Run.Line] = []
        let reports = await run.run { lines.append($0) }
        XCTAssertEqual(reports.first?.total.items, 6)
        let summary = try XCTUnwrap(lines.first?.publicText)
        XCTAssertTrue(summary.hasPrefix("LIBRARY DRYRUN highlights count=3 "), summary)
        XCTAssertTrue(summary.contains(" sets=3 identity="), summary)
        XCTAssertFalse(summary.contains("k10aMedianMs"), summary)
    }

    func testHighlightIdentityUsesSortedExactSetIDs() async throws {
        func summary(_ second: String, reversed: Bool) async throws -> String {
            let store = try UserModulesFixture.empty(in: self)
            var pairs = [("alpha", "first"), ("zulu", second)]
            if reversed { pairs.reverse() }
            for (module, set) in pairs {
                try store.saveModule(Module(id: module, type: .highlights, name: module,
                                            filePath: "\(module).lamp", isEditable: true))
                try store.saveHighlightSet(HighlightSet(id: set, moduleId: module, name: module, translationId: "HEB1"))
            }
            var lines: [Run.Line] = []
            await (try diagnostic(store, kind: .highlights)).run { lines.append($0) }
            return try XCTUnwrap(lines.first { $0.publicText.hasPrefix("LIBRARY DRYRUN highlights count=") }).publicText
        }
        // SHA-256 of "alpha\0first\nzulu\0Café" with no trailing newline.
        let first = try await summary("Café", reversed: false)
        let same = try await summary("Café", reversed: true)
        let different = try await summary("Cafe\u{301}", reversed: true)
        XCTAssertTrue(first.hasSuffix(" sets=2 identity=b73e90fdcfd5"), first)
        XCTAssertEqual(same.suffix(12), first.suffix(12))
        XCTAssertNotEqual(different.suffix(12), first.suffix(12))
    }

    func testOriginalFixtureReportsRejectedModuleAndUnrepresentedFields() async throws {
        let store = try UserModulesFixture.settled(in: self)
        var lines: [Run.Line] = []
        let reports = await (try diagnostic(store)).run { lines.append($0) }
        XCTAssertEqual(reports.map(\.kind), [.highlights, .notes, .devotional])
        XCTAssertEqual(reports.map { $0.total.differences }, [
            [:],
            [.refused: 1], // Core refuses extraNotes' module ID.
            [.notKept: 3] // One related_ids and two series IDs distinct from their names.
        ])
        let columns = lines.filter { $0.publicText.contains(" columns=") }
        XCTAssertEqual(columns.count, 1)
        XCTAssertTrue(columns.first?.publicText.hasSuffix(" columns=related_ids,series_id") == true)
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
        XCTAssertTrue(line.contains(" unwrapped=1 "), line)
        XCTAssertTrue(line.contains(" flattenedFootnotes=1 richSummary=1 searchTextChanged=1 "), line)
        XCTAssertTrue(line.contains(" unreferencedFiles=1"), line)
        XCTAssertEqual(try Data(contentsOf: spare), Data([1]))
    }

    func testTrimmedCountsEachWritingOnceAcrossFieldsAndJSONStrings() async throws {
        let store = try settled()
        try store.write { db in
            try db.execute(sql: """
                UPDATE devotional_entries SET title = title || ' ', subtitle = '  First light ',
                    author = ' ', date = ' 2024-10-27 ', category = '', tags = 'creation, study ',
                    series_id = ' Mornings ', series_name = ' Mornings ',
                    summary_json = '" Reading Genesis. "', footnotes_json = '"   "'
                WHERE id = 'Café';
                UPDATE devotional_entries SET title = '  ', subtitle = ' ', author = ' Reader ',
                    date = '', category = ' Study ', series_id = NULL, series_name = ' ',
                    summary_json = '""', footnotes_json = '" Compare John. "'
                WHERE id = 'Cafe\u{301}'
                """)
        }
        var lines: [Run.Line] = []
        let reports = await (try diagnostic(store, kind: .devotional)).run { lines.append($0) }
        let total = try XCTUnwrap(reports.first?.total)
        XCTAssertEqual(total.differences, [:])
        XCTAssertEqual(total.trimmed, 2)
        XCTAssertEqual(total.searchTextChanged, 0)
        XCTAssertTrue(lines.first?.publicText.contains(" trimmed=2 ") == true)
    }

    func testEmptyAndBlankFieldsDoNotCountAsTrimming() async throws {
        let store = try settled()
        try store.write { db in
            try db.execute(sql: """
                UPDATE devotional_entries SET title = '  ', subtitle = '', category = '',
                    summary_json = '""', footnotes_json = '"   "' WHERE id = 'Cafe\u{301}'
                """)
        }
        let reports = await (try diagnostic(store, kind: .devotional)).run { _ in }
        let total = try XCTUnwrap(reports.first?.total)
        XCTAssertEqual(total.differences, [:])
        XCTAssertEqual(total.trimmed, 0)
    }

    func testBlankTagsDropOutBetweenNonemptyTags() async throws {
        let store = try settled()
        try store.write { db in
            try db.execute(sql: "UPDATE devotional_entries SET tags = ',creation,,  , study ,' WHERE id = 'Café'")
        }
        let reports = await (try diagnostic(store, kind: .devotional)).run { _ in }
        let total = try XCTUnwrap(reports.first?.total)
        XCTAssertEqual(total.differences, [:])
        XCTAssertEqual(total.trimmed, 1)
    }

    func testUntitledAndChangedWordsStillDifferAndLogOnlyColumnNames() async throws {
        let store = try settled()
        try store.write { db in
            try db.execute(sql: "UPDATE devotional_entries SET title = title || ' ' WHERE id = 'Café'")
        }
        var run = try diagnostic(store, kind: .devotional)
        run.afterStage = { _, root in
            let queue = try DatabaseQueue(path: root.appendingPathComponent("UserData.sqlite").path)
            try await queue.write { db in
                try db.execute(sql: """
                    UPDATE personal_devotionals SET title = 'Untitled', author = 'Private author',
                        summary = 'Private summary' WHERE id = 'Café'
                    """)
            }
            try queue.close()
        }
        var lines: [Run.Line] = []
        let reports = await run.run { lines.append($0) }
        XCTAssertEqual(reports.first?.total.differences, [.column: 3, .json: 1])
        let line = try XCTUnwrap(lines.first?.publicText)
        XCTAssertTrue(line.hasSuffix(" columns=author,search_text,summary_json,title"), line)
        for line in lines {
            XCTAssertFalse(line.publicText.contains("Private"))
            XCTAssertFalse(line.publicText.contains("Café"))
        }
    }

    func testOnlyRebuildableMarkdownFootnotesAvoidRichLoss() async throws {
        let store = try settled()
        try store.write { db in
            try db.execute(sql: """
                UPDATE devotional_entries SET content_json = 'Read.[^1]' || char(10) || '[^1]: See John 1.',
                    summary_json = '{"text":" Reading Genesis. ","annotations":[],"footnote_refs":[]}'
                WHERE id = 'Café';
                UPDATE devotional_entries SET content_json = 'Read.[^2]' || char(10) || '[^2]: See John 1.',
                    footnotes_json = '[{"id":"1","content":"See John 1."}]',
                    summary_json = '{"text":"Read.","footnote_refs":[{"id":"1","offset":5}]}'
                WHERE id = 'Cafe\u{301}'
                """)
        }
        var lines: [Run.Line] = []
        let reports = await (try diagnostic(store, kind: .devotional)).run { lines.append($0) }
        let total = try XCTUnwrap(reports.first?.total)
        XCTAssertEqual(total.differences, [:])
        XCTAssertEqual(total.trimmed, 1)
        XCTAssertEqual(total.markdownFootnotes, 2)
        XCTAssertEqual(total.flattenedFootnotes, 0)
        XCTAssertEqual(total.richSummary, 1)
        XCTAssertEqual(total.searchTextChanged, 1)
        XCTAssertTrue(lines.first?.publicText.contains(" markdownFootnotes=2 ") == true)
    }

    func testRepeatedFootnoteWordsCannotRecoverAnnotations() async throws {
        let store = try settled()
        try store.write { db in
            try db.execute(sql: """
                UPDATE devotional_entries SET content_json = '[^1]: See John 1.',
                    footnotes_json = '[{"id":"1","content":{"text":"See John 1.","annotations":[{"type":"italic","start":0,"end":3}]}}]'
                WHERE id = 'Café'
                """)
        }
        let reports = await (try diagnostic(store, kind: .devotional)).run { _ in }
        let total = try XCTUnwrap(reports.first?.total)
        XCTAssertEqual(total.differences, [:])
        XCTAssertEqual(total.flattenedFootnotes, 1)
        XCTAssertEqual(total.losses, 1)
    }

    func testMarkdownFootnotesNeedDefinitionsWithMatchingWords() async throws {
        let store = try settled()
        let cases = [
            ("[^two words]: Note", "two words", "Note"),
            ("Prose [^1]: Note", "1", "Note"),
            ("[^1]:\nNote", "1", "Note"),
            ("[^1]: Note", "1", "Other")
        ]
        for (body, id, text) in cases {
            let stored = try XCTUnwrap(StoredJSON.string([["id": id, "content": text]]))
            try store.write { db in
                try db.execute(sql: """
                    UPDATE devotional_entries SET content_json = ?, footnotes_json = ? WHERE id = 'Café'
                    """, arguments: [body, stored])
            }
            let reports = await (try diagnostic(store, kind: .devotional)).run { _ in }
            let total = try XCTUnwrap(reports.first?.total)
            XCTAssertEqual(total.differences, [:], body)
            XCTAssertEqual(total.markdownFootnotes, 0, body)
            XCTAssertEqual(total.flattenedFootnotes, 1, body)
        }
    }

    /// The rows this app left as it took a file in, as that was edited, and as
    /// a writing kept as blocks was given its first footnote, before the
    /// library held writing. One refused writing holds up the collection.
    func testFootnotesTakenInBeforeTheConversionPassIt() async throws {
        let database = try settled()
        try database.write { db in
            try db.execute(sql: "UPDATE devotional_entries SET footnotes_json = NULL WHERE id = 'Café'")
        }
        func check(_ step: String) async throws {
            let reports = await (try diagnostic(database, kind: .devotional)).run { _ in }
            let total = try XCTUnwrap(reports.first?.total)
            XCTAssertEqual(total.differences, [:], step)
            XCTAssertEqual(total.flattenedFootnotes, 0, step)
        }

        let id = "E5851B78-1CD7-4721-8CCE-A08F6193707D"
        try database.write { db in
            try db.execute(sql: """
                INSERT INTO devotional_entries (id, module_id, title, content_json, created, last_modified, search_text)
                VALUES (?, 'writing', 'Imported', ?, 1798545336, 1798545336, ?);
                INSERT INTO personal_sync_ledger (kind, item_key, present_since) VALUES ('devotional', ?, 1798545336465);
                """, arguments: [
                    id, "# Imported\n\nRead.[^a] And.[^b]\n\n[^b]: Second.\n\n[^a]: First.\n\n    More.",
                    "Imported Imported Read. And. More. Second. First.\n\nMore.", id,
                ])
        }
        try await check("imported")

        try database.write { db in
            try db.execute(sql: """
                UPDATE devotional_entries SET content_json = ?, last_modified = 1798545337, search_text = ? WHERE id = ?;
                UPDATE personal_sync_ledger SET present_since = 1798545337001 WHERE item_key = ?;
                """, arguments: [
                    "# Imported\n\nReread.[^a] And.[^b]\n\n[^b]: Second.\n\n[^a]: First.\n\n    More.",
                    "Imported Imported Reread. And. More. Second. First.\n\nMore.", id, id,
                ])
        }
        try await check("edited")

        // The first footnote of a writing kept as blocks.
        try database.write { db in
            try db.execute(sql: """
                INSERT INTO devotional_entries (id, module_id, title, content_json, footnotes_json, created, last_modified, search_text)
                VALUES ('blocks', 'writing', 'Blocks', ?, ?, 1, 1798545337, ?);
                INSERT INTO personal_sync_ledger (kind, item_key, present_since) VALUES ('devotional', 'blocks', 1798545337001);
                """, arguments: [
                    #"[{"content":{"text":"Part"},"level":2,"type":"heading"},{"content":{"text":"Words."},"type":"paragraph"}]"#,
                    #""[^one]: Added.\n\n    More.""#, "Blocks Part Words. Added.\n\nMore.",
                ])
        }
        try await check("first footnote")
    }

    func testEmptyFootnotesAndDefinitionsInReverseReferenceOrder() async throws {
        let store = try settled()
        try store.write { db in
            try db.execute(sql: """
                UPDATE devotional_entries SET footnotes_json = '[]' WHERE id = 'Café';
                UPDATE devotional_entries SET content_json = 'Read.[^b][^a]' || char(10) ||
                    '[^a]: First' || char(10) || '[^b]: Second',
                    footnotes_json = '[{"id":"a","content":"First"},{"id":"b","content":"Second"}]'
                WHERE id = 'Cafe\u{301}'
                """)
        }
        let reports = await (try diagnostic(store, kind: .devotional)).run { _ in }
        let total = try XCTUnwrap(reports.first?.total)
        XCTAssertEqual(total.differences, [:])
        XCTAssertEqual(total.markdownFootnotes, 1)
        XCTAssertEqual(total.flattenedFootnotes, 0)
    }

    func testMarkdownMustRebuildTheWordsAndCannotHideLostSummaryAnnotations() async throws {
        let store = try settled()
        try store.write { db in
            try db.execute(sql: """
                UPDATE devotional_entries SET content_json = '[^1]: See John 1.',
                    summary_json = '{"text":"Read.","annotations":[{"type":"italic","start":0,"end":4}]}'
                WHERE id = 'Café';
                UPDATE devotional_entries SET content_json = '[^1]: Different words.',
                    footnotes_json = '[{"id":"1","content":" See John 1. "}]'
                WHERE id = 'Cafe\u{301}'
                """)
        }
        let reports = await (try diagnostic(store, kind: .devotional)).run { _ in }
        let total = try XCTUnwrap(reports.first?.total)
        XCTAssertEqual(total.differences, [:])
        XCTAssertEqual(total.trimmed, 1)
        XCTAssertEqual(total.markdownFootnotes, 1)
        XCTAssertEqual(total.flattenedFootnotes, 1)
        XCTAssertEqual(total.richSummary, 1)
        XCTAssertEqual(total.searchTextChanged, 2)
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

    func testFootnotesCompareAgainstEachCopysPlainText() async throws {
        for (field, differs) in [("First", false), ("Second", false), ("Other", true)] {
            let store = try settled()
            try store.write { db in
                try db.execute(sql: """
                    UPDATE devotional_entries SET content_json = '[{"type":"heading","text":"[^a]: First"}]',
                        footnotes_json = '"First"' WHERE id = 'Café'
                    """)
            }
            var run = try diagnostic(store, kind: .devotional)
            run.afterStage = { _, root in
                let queue = try DatabaseQueue(path: root.appendingPathComponent("UserData.sqlite").path)
                try await queue.write { db in
                    try db.execute(sql: """
                        UPDATE personal_devotionals SET content = '[^a]: Second',
                            content_json = '[{"type":"heading","text":"[^a]: Second"}]', footnotes = ?
                        WHERE id = 'Café'
                        """, arguments: [field])
                }
                try queue.close()
            }
            let reports = await run.run { _ in }
            let columns = try XCTUnwrap(reports.first?.total.differingColumns)
            XCTAssertTrue(columns.contains("content_json"))
            XCTAssertEqual(columns.contains("footnotes_json"), differs, field)
        }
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
            let pending = try await library.pendingSyncConflicts(kind: .note)
                + library.pendingSyncConflicts(kind: .devotional)
            XCTAssertEqual(pending.count, 1)
            try await library.discardSyncConflict(id: XCTUnwrap(pending.first).id)
        }
        let reports = await run.run { _ in }
        XCTAssertEqual(reports.first?.total.differences, [.conflicts: 1, .conflictCopy: 1])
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

    func testMissingPictureLinkedOnlyInWritingBodySetsWritingAside() async throws {
        let store = try UserModulesFixture.empty(in: self)
        let id = WritingCollection.id
        try store.saveModule(Module(id: id, type: .devotional, name: "My Writing",
                                    filePath: "\(id).lamp", isEditable: true))
        var writing = DevotionalEntry(id: "map", moduleId: id, title: "Map", content: "", lastModified: 125)
        writing.contentJson = "![Map](lamp-media://map/map.png)"
        try store.saveDevotionalEntry(writing)
        XCTAssertNil(try XCTUnwrap(store.getDevotionalEntry(id: writing.id)).mediaJson)

        let reports = await (try diagnostic(store, kind: .devotional)).run { _ in }
        let differences = try XCTUnwrap(reports.first).total.differences
        XCTAssertTrue((differences[.picture] ?? 0) > 0 || (differences[.refused] ?? 0) > 0)
        let job = LibraryConversion(database: store, phone: store.phone,
                                    support: store.documentsURL.appendingPathComponent("Support"),
                                    kinds: [.devotional], exceptionDefaults: conversionDefaults(), availableBytes: { _ in .max })
        await job.run(nil)
        XCTAssertTrue(store.isClaimed(.devotional))
        let writings = try await store.phone.library.devotional(moduleID: id, id: writing.id)
        XCTAssertNil(writings)
        XCTAssertNotNil(try store.getDevotionalEntry(id: writing.id))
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

    private func checkRefusedWritingModule(_ sql: String, file: StaticString = #filePath, line: UInt = #line) async throws {
        let store = try settled()
        try store.write { try $0.execute(sql: sql) }
        var run = try diagnostic(store, kind: .devotional)
        run.afterStage = { _, root in
            let writings = try await LampLibrary(rootURL: root).personalDevotionals()
            XCTAssertTrue(writings.isEmpty, file: file, line: line)
        }
        var lines: [Run.Line] = []
        let reports = await run.run { lines.append($0) }
        let report = try XCTUnwrap(reports.first, file: file, line: line)
        XCTAssertEqual(report.modules.count, 2, file: file, line: line)
        XCTAssertEqual(report.total.items, 3, file: file, line: line)
        XCTAssertEqual(report.total.differences, [.refused: 1], file: file, line: line)
        XCTAssertEqual(report.modules.first { $0.id == "writing" }?.result.differences, [.refused: 1], file: file, line: line)
        XCTAssertEqual(report.modules.first { $0.id == "daily" }?.result.differences, [:], file: file, line: line)
        XCTAssertFalse(lines.contains { $0.publicText.contains("readFailed") }, file: file, line: line)
    }

    func testBlankWritingRefusesOnlyItsModule() async throws {
        try await checkRefusedWritingModule("""
            UPDATE devotional_entries SET title = ' ', subtitle = NULL, author = NULL, tags = NULL,
                series_id = NULL, series_name = NULL, summary_json = NULL, key_scriptures_json = NULL,
                content_json = '  ', footnotes_json = NULL WHERE id = 'Café'
            """)
    }

    func testInvalidMarkdownReferencesRefuseTheirModuleOnce() async throws {
        try await checkRefusedWritingModule("""
            UPDATE devotional_entries SET content_json = '![Map](lamp-media://another/map.png)'
            WHERE module_id = 'writing'
            """)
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
        try store.userDatabase.saveSyncSettings(SyncSettings(backend: .webdav, webdavUsername: "Private settings"))
        _ = try await store.phone.conversionLibrary.highlightSets()
        // Take the baseline after item 1 has opened its reader. SQLite
        // registers that connection in the WAL shared-memory index.
        var run = try diagnostic(store)
        let before = try snapshot(documents)
        // Simulate an interrupted earlier launch inside this fixture's tmp.
        let tmp = run.temporaryDirectory
        guard tmp.standardizedFileURL.path != fm.temporaryDirectory.standardizedFileURL.path else {
            return XCTFail("Never simulate a killed launch in the host's scratch directory")
        }
        let parent = tmp.appendingPathComponent("PersonalConversionDryRun", isDirectory: true)
        let abandoned = parent.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try fm.createDirectory(at: abandoned, withIntermediateDirectories: true)
        try Data([1]).write(to: abandoned.appendingPathComponent("private.lamp"))
        try Data([2]).write(to: tmp.appendingPathComponent("unrelated"))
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

    func testXCTestHostSkipsRehearsalAndFixturesHaveSeparateScratch() throws {
        let store = try settled()
        var lines: [String] = []
        XCTAssertNil(LibraryConversionPreflight.atLaunch(
            modules: store.fileURL, settings: .default, environment: ["XCTestConfigurationFilePath": ""],
            stdout: { _ in }, log: { lines.append($0.publicText) }
        ))
        XCTAssertTrue(lines.contains { $0.hasPrefix("LIBRARY PREFLIGHT devotional count=") })
        let first = try diagnostic(store).temporaryDirectory.standardizedFileURL.path
        let second = try diagnostic(store).temporaryDirectory.standardizedFileURL.path
        XCTAssertNotEqual(first, second)
        XCTAssertNotEqual(first, fm.temporaryDirectory.standardizedFileURL.path)
    }

    func testLaunchReusesPersonalPreflight() async throws {
        let store = try settled()
        var lines: [String] = []
        var run = try XCTUnwrap(LibraryConversionPreflight.atLaunch(
            modules: store.fileURL, settings: .default, environment: [:], stdout: { _ in }, log: { lines.append($0.publicText) }
        ))
        XCTAssertTrue(run.database.readOnly)
        run.temporaryDirectory = try scratchDirectory()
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

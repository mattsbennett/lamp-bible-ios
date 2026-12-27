import Foundation
import GRDB
import LampModuleKit
import os

/// Reconstruct one compiled module from the rows copyCompiled landed.
enum ModuleRebuild {
    enum Failure: Error {
        case unsupportedTable(ModuleType, String)
        case missingModule(String)
        case notRebuildable(ModuleType, String, String)
    }

    static let temporaryRoot = FileManager.default.temporaryDirectory
        .appendingPathComponent("ModuleRebuild", isDirectory: true)
    private static let worker = DispatchQueue(label: "Lamp.ModuleRebuild", qos: .utility)

    /// Called under the conversion gate to discard files left by a killed process.
    static func clearTemporaryFiles() throws {
        do { try FileManager.default.removeItem(at: temporaryRoot) }
        catch CocoaError.fileNoSuchFile { }
    }

    // These two columns are nullable only on the phone. Use the same checks
    // for the launch report and inside the rebuild's attached snapshot.
    static func missingPlanColumn(_ id: String, in db: Database, schema: String) throws -> String? {
        let source = schema.quotedDatabaseIdentifier
        return try String.fetchOne(db, sql: """
            SELECT CASE
                WHEN EXISTS (SELECT 1 FROM \(source).plans WHERE id = ? AND duration IS NULL) THEN 'duration'
                WHEN EXISTS (SELECT 1 FROM \(source).plan_days WHERE plan_id = ? AND readings_json IS NULL) THEN 'readings_json'
            END
            """, arguments: [id, id])
    }

    // The current phone schema enforces the compiled NOT NULLs too.
    // Older tables may be weaker. SQLite also permits NULL in TEXT PRIMARY
    // KEY columns, which can't identify an entry or article after a rebuild.
    static func missingDictionaryColumn(_ id: String, in db: Database, schema: String) throws -> String? {
        try missingColumn(id, in: db, schema: schema, required: [
            ("modules", "id", ["name"]),
            ("dictionary_entries", "module_id", ["id", "key", "lemma"]),
            ("dictionary_articles", "module_id", ["id", "key", "title", "order_index", "blocks_json", "search_text"])
        ])
    }

    static func missingBookColumn(_ id: String, in db: Database, schema: String) throws -> String? {
        try missingColumn(id, in: db, schema: schema, required: [
            ("book_modules", "id", ["title", "language", "text_direction", "schema_version", "is_editable"]),
            ("book_sections", "module_id", ["id", "section_id", "section_type", "title", "depth", "order_index",
                                             "content_json", "search_text"])
        ])
    }

    // Core's compact chapter reader looks up the book before its verses and headings.
    static func missingTranslationBook(_ id: String, in db: Database, schema: String) throws -> Bool {
        let source = schema.quotedDatabaseIdentifier
        return try Bool.fetchOne(db, sql: """
            SELECT EXISTS(
                SELECT book FROM \(source).translation_verses WHERE translation_id = ?
                UNION
                SELECT book FROM \(source).translation_headings WHERE translation_id = ?
                EXCEPT
                SELECT book_number FROM \(source).translation_books WHERE translation_id = ?
            )
            """, arguments: [id, id, id]) == true
    }

    static func commentarySeries(_ id: String, in db: Database, schema: String) throws -> Bool {
        let source = schema.quotedDatabaseIdentifier
        guard let row = try Row.fetchOne(db, sql: """
            SELECT series_id, series_id = id AS matches FROM \(source).modules
            WHERE id = ? AND type = 'commentary'
            """, arguments: [id]) else { throw Failure.missingModule(id) }
        guard (row["series_id"] as String?) != nil else { return false }
        guard (row["matches"] as Bool?) == true,
              try Int.fetchOne(db, sql: "SELECT 1 FROM \(source).commentary_series WHERE id = ?", arguments: [id]) == 1
        else { throw Failure.notRebuildable(.commentary, id, "modules.series_id") }
        return true
    }

    static func missingCommentaryColumn(_ id: String, in db: Database, schema: String, rebuilding: Bool = true) throws -> String? {
        let series: Bool
        do { series = try commentarySeries(id, in: db, schema: schema) }
        catch Failure.notRebuildable(_, _, let column) { return column }
        // A fetch replaces the legacy payload. Only the series registration
        // is needed for both paths, to verify the installed file's layout.
        guard rebuilding else { return nil }
        if let column = try missingColumn(id, in: db, schema: schema, required: [
            ("commentary_books", "module_id", ["id", "book_number"]),
            ("commentary_units", "module_id", ["id", "book", "sv", "unit_type", "level", "search_text",
                                               "order_index"]),
            ("commentary_front_matter", "module_id", ["id", "book_number", "section_id", "title", "depth",
                                                      "order_index", "blocks_json", "search_text"])
        ] + (series ? [("commentary_series", "id", ["name", "abbreviation"])] : [])) { return column }
        guard series else { return nil }
        // Never trim an arbitrary prefix from a legacy key.
        for table in ["commentary_units", "commentary_front_matter"] {
            if let column = try String.fetchOne(db, sql: """
                SELECT CASE WHEN instr(id, module_id || ':') != 1 THEN 'id' ELSE 'parent_id' END
                FROM \(schema.quotedDatabaseIdentifier).\(table) WHERE module_id = ?
                AND (instr(id, module_id || ':') != 1 OR instr(parent_id, module_id || ':') != 1) LIMIT 1
                """, arguments: [id]) { return "\(table).\(column)" }
        }
        return nil
    }

    private static func missingColumn(
        _ id: String, in db: Database, schema: String, required: [(String, String, [String])]
    ) throws -> String? {
        for (table, owner, columns) in required {
            let missing = columns.map { "WHEN \($0) IS NULL THEN '\(table).\($0)'" }.joined(separator: " ")
            let condition = columns.map { "\($0) IS NULL" }.joined(separator: " OR ")
            if let column = try String.fetchOne(db, sql: """
                SELECT CASE \(missing) END FROM \(schema.quotedDatabaseIdentifier).\(table)
                WHERE \(owner) = ? AND (\(condition)) LIMIT 1
                """, arguments: [id]) { return column }
        }
        return nil
    }

    static func missingAgeGroups(_ id: String, in db: Database, schema: String) throws -> Bool {
        try Bool.fetchOne(db, sql: """
            SELECT EXISTS(SELECT 1 FROM \(schema.quotedDatabaseIdentifier).quiz_modules
                          WHERE id = ? AND age_groups_json IS NULL)
            """, arguments: [id]) == true
    }

    static func duplicateQuestions(_ id: String, in db: Database, schema: String) throws -> Bool {
        try Bool.fetchOne(db, sql: """
            SELECT EXISTS(SELECT 1 FROM \(schema.quotedDatabaseIdentifier).quiz_questions
                          WHERE quiz_module_id = ?
                          GROUP BY quiz_module_id, day, sv, ev, age_group, question_index
                          HAVING COUNT(*) > 1)
            """, arguments: [id]) == true
    }

    // The search text of a row from before its column, which the old store may
    // not have yet (`SearchIndexMaintenance`). Read one row at a time as the
    // rows are copied, and written only to the file.
    private static let footnotesText = searchText("lampFootnotesText", CommentaryFootnoteSearchText.text(fromFootnotesJSON:))
    private static let sensesText = searchText("lampSensesText", DictionarySearchText.text(fromSensesJSON:))

    private static func searchText(_ name: String, _ text: @escaping @Sendable (String?) -> String) -> DatabaseFunction {
        DatabaseFunction(name, argumentCount: 1, pure: true) { values in
            autoreleasepool { text(String.fromDatabaseValue(values[0])) }
        }
    }

    /// The closed database and any sidecars live only for the duration of the call.
    /// Only code-owned SQL expressions belong in selecting, keyed by table then column.
    static func withDatabase<Result>(
        kind: ModuleType, moduleID: String, from storeURL: URL, asSeries: Bool = false,
        selecting: [String: [String: String]] = [:],
        onCopyCheck: @escaping @Sendable () -> Void = {},
        _ use: (URL) async throws -> Result
    ) async throws -> Result {
        let files = FileManager.default
        let folder = temporaryRoot.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try files.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? files.removeItem(at: folder) }
        let url = folder.appendingPathComponent("module.sqlite")

        // Dispatch and GRDB callbacks have no current Swift task. Forward
        // cancellation and wait for the writer to close before removing files.
        let cancelled = OSAllocatedUnfairLock(initialState: false)
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
                worker.async {
                    continuation.resume(with: Swift.Result {
                        let compiler = LampModuleCompiler()
                        var series = asSeries
                        if kind == .commentary {
                            var config = Configuration()
                            config.readonly = true
                            let source = try DatabaseQueue(path: storeURL.path, configuration: config)
                            series = try source.read { try commentarySeries(moduleID, in: $0, schema: "main") }
                            try source.close()
                        }
                        try compiler.makeEmptyDatabase(kind: kind, moduleID: moduleID, at: url, asSeries: series)
                        try copy(kind: kind, moduleID: moduleID, from: storeURL, to: url, selecting: selecting) {
                            onCopyCheck()
                            if cancelled.withLock({ $0 }) { throw CancellationError() }
                        }
                        try compiler.finishDatabase(at: url)
                    })
                }
            }
        } onCancel: {
            cancelled.withLock { $0 = true }
        }
        try Task.checkCancellation()
        return try await use(url)
    }

    static func copy(
        kind: ModuleType, moduleID: String, from storeURL: URL, to url: URL,
        selecting: [String: [String: String]], checkCancellation: () throws -> Void
    ) throws {
        // ATTACH would otherwise create an empty store at a missing path.
        guard storeURL.isFileURL, FileManager.default.fileExists(atPath: storeURL.path) else {
            throw CocoaError(.fileNoSuchFile, userInfo: [NSFilePathErrorKey: storeURL.path])
        }
        var configuration = Configuration()
        configuration.busyMode = .timeout(5)
        configuration.prepareDatabase { db in
            db.add(function: footnotesText)
            db.add(function: sensesText)
        }
        let queue = try DatabaseQueue(path: url.path, configuration: configuration)
        try queue.writeWithoutTransaction { db in
            try db.execute(sql: "PRAGMA main.journal_mode = DELETE")
            try db.execute(sql: "ATTACH DATABASE ? AS phone", arguments: [storeURL.path])
            // A deferred transaction writes only main and holds one WAL read
            // snapshot of the phone across the header and all its children.
            try db.inTransaction(.deferred) {
                if kind == .commentary {
                    try copyCommentary(moduleID, in: db, checkCancellation: checkCancellation)
                    try checkCancellation()
                    return .commit
                }
                for (index, shape) in LampModuleCompiledSchema.tables(for: kind).enumerated() {
                    try checkCancellation()
                    try insert(shape, kind: kind, moduleID: moduleID, selecting: selecting[shape.table] ?? [:], in: db)
                    if index == 0, db.changesCount != 1 { throw Failure.missingModule(moduleID) }
                }
                try checkCancellation()
                return .commit
            }
        }
        try queue.close()
    }

    // The series compiler has its own, narrower schema (even description
    // belongs only to a volume). Copy exactly the columns core created.
    private static func copyCommentary(
        _ id: String, in db: Database, checkCancellation: () throws -> Void
    ) throws {
        if let column = try missingCommentaryColumn(id, in: db, schema: "phone") {
            throw Failure.notRebuildable(.commentary, id, column)
        }
        let series = try commentarySeries(id, in: db, schema: "phone")
        guard try db.tableExists("series_meta", in: "main") == series else { throw Failure.missingModule(id) }
        let tables = (series ? ["series_meta"] : []) + LampModuleCompiledSchema.tables(for: .commentary).map(\.table)
        for table in tables {
            try checkCancellation()
            let metadata = table == "series_meta"
            let source = metadata ? "commentary_series" : table
            let owner = metadata ? "id" : "module_id"
            let columns = try db.columns(in: table).map(\.name)
            let names = columns.map(\.quotedDatabaseIdentifier).joined(separator: ", ")
            let values = columns.map { column -> String in
                if series && !metadata {
                    if table == "commentary_books" {
                        if column == "id" { return "'book_' || book_number" }
                    } else if column == "id" || column == "parent_id" {
                        return "substr(\(column), length(module_id) + 2)"
                    }
                }
                if column == "footnotes_text" { return "COALESCE(footnotes_text, \(footnotesText.name)(footnotes_json))" }
                return column.quotedDatabaseIdentifier
            }.joined(separator: ", ")
            try db.execute(sql: """
                INSERT INTO main.\(table) (\(names))
                SELECT \(values) FROM phone.\(source) WHERE \(owner) = ? ORDER BY rowid
                """, arguments: [id])
            if (metadata || table == "commentary_books") && db.changesCount == 0 {
                throw Failure.missingModule(id)
            }
        }
    }

    private static func insert(
        _ shape: LampModuleTableShape, kind: ModuleType, moduleID: String,
        selecting: [String: String], in db: Database
    ) throws {
        guard let landing = CompiledModuleLanding.table(shape.table, of: kind) else {
            throw Failure.unsupportedTable(kind, shape.table)
        }
        let selection: String
        var selecting = selecting
        switch (kind, shape.table) {
        case (.translation, "translation_meta"):
            if try missingTranslationBook(moduleID, in: db, schema: "phone") {
                throw Failure.notRebuildable(kind, moduleID, "translation_books")
            }
            selection = "WHERE id = ? AND is_bundled = 0"
        case (.translation, "books"):
            // A shared file can use any text key. Compact books use the book number.
            selecting["id"] = "book_number"
            selection = "WHERE translation_id = ? ORDER BY book_number"
        case (.translation, "verses"), (.translation, "headings"):
            // Each file numbers its own rows in landing order.
            selection = "WHERE translation_id = ? ORDER BY id"
        case (.book, "book_modules"):
            if let column = try missingBookColumn(moduleID, in: db, schema: "phone") {
                throw Failure.notRebuildable(kind, moduleID, column)
            }
            // schema_version and media_json landed intact. makeEmptyDatabase
            // already wrote the same module_format as the book compiler.
            selection = "WHERE id = ?"
        case (.book, "book_sections"):
            // Both the compiler and landing put parents before their children.
            selection = "WHERE module_id = ? ORDER BY rowid"
        case (.dictionary, "module_metadata"):
            if let column = try missingDictionaryColumn(moduleID, in: db, schema: "phone") {
                throw Failure.notRebuildable(kind, moduleID, column)
            }
            // The landing discarded the declared version. Only 3.1 compiles
            // articles (including their media_json). Otherwise 3.0 suffices.
            selecting["schema_version"] = selecting["schema_version"] ?? """
                CASE WHEN EXISTS (
                    SELECT 1 FROM phone.dictionary_articles WHERE module_id = phone.modules.id
                ) THEN '3.1' ELSE '3.0' END
                """
            selection = "WHERE id = ? AND type = 'dictionary'"
        case (.dictionary, "dictionary_entries"):
            selecting["search_text"] = selecting["search_text"] ?? "COALESCE(search_text, \(sensesText.name)(senses_json))"
            selection = "WHERE module_id = ? ORDER BY rowid"
        case (.dictionary, "dictionary_articles"):
            selection = "WHERE module_id = ? ORDER BY rowid"
        case (.plan, "plans"):
            if let column = try missingPlanColumn(moduleID, in: db, schema: "phone") {
                throw Failure.notRebuildable(kind, moduleID, column)
            }
            selection = "WHERE id = ?"
        case (.plan, "plan_days"):
            selection = "WHERE plan_id = ? ORDER BY day"
        case (.quiz, "quiz_modules"):
            if try missingAgeGroups(moduleID, in: db, schema: "phone") {
                throw Failure.notRebuildable(kind, moduleID, "age_groups_json")
            }
            selection = "WHERE id = ?"
        case (.quiz, "quiz_questions"):
            if try duplicateQuestions(moduleID, in: db, schema: "phone") {
                throw Failure.notRebuildable(kind, moduleID, "question_index")
            }
            // The new file assigns its own IDs in the original question order.
            selection = "WHERE quiz_module_id = ? ORDER BY id"
        default:
            throw Failure.unsupportedTable(kind, shape.table)
        }

        let names = shape.columns.filter { landing.notKept[$0] == nil || selecting[$0] != nil }
        let columns = names.map(\.quotedDatabaseIdentifier).joined(separator: ", ")
        let expressions = names.map { selecting[$0] ?? $0.quotedDatabaseIdentifier }.joined(separator: ", ")
        try db.execute(sql: """
            INSERT INTO main.\(shape.table.quotedDatabaseIdentifier) (\(columns))
            SELECT \(expressions) FROM phone.\(landing.destination.quotedDatabaseIdentifier) \(selection)
            """, arguments: [moduleID])
    }
}

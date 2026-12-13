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

    /// The closed database and any sidecars live only for the duration of the call.
    /// Only code-owned SQL expressions belong in selecting, keyed by table then column.
    static func withDatabase<Result>(
        kind: ModuleType, moduleID: String, from storeURL: URL, asSeries: Bool = false,
        selecting: [String: [String: String]] = [:],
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
                        try compiler.makeEmptyDatabase(kind: kind, moduleID: moduleID, at: url, asSeries: asSeries)
                        try copy(kind: kind, moduleID: moduleID, from: storeURL, to: url, selecting: selecting) {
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
        let queue = try DatabaseQueue(path: url.path, configuration: configuration)
        try queue.writeWithoutTransaction { db in
            try db.execute(sql: "PRAGMA main.journal_mode = DELETE")
            try db.execute(sql: "ATTACH DATABASE ? AS phone", arguments: [storeURL.path])
            // A deferred transaction writes only main and holds one WAL read
            // snapshot of the phone across the header and all its children.
            try db.inTransaction(.deferred) {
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
        case (.dictionary, "dictionary_entries"), (.dictionary, "dictionary_articles"):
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

import Foundation
import GRDB
import LampModuleKit

/// Reconstruct one compiled module from the rows copyCompiled landed.
enum ModuleRebuild {
    enum Failure: Error {
        case unsupportedTable(ModuleType, String)
        case missingModule(String)
    }

    /// The closed database and any sidecars live only for the duration of the call.
    static func withDatabase<Result>(
        kind: ModuleType, moduleID: String, from storeURL: URL,
        _ use: (URL) async throws -> Result
    ) async throws -> Result {
        let files = FileManager.default
        let folder = files.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try files.createDirectory(at: folder, withIntermediateDirectories: false)
        defer { try? files.removeItem(at: folder) }

        let url = folder.appendingPathComponent("module.sqlite")
        let compiler = LampModuleCompiler()
        try compiler.makeEmptyDatabase(kind: kind, moduleID: moduleID, at: url)
        try copy(kind: kind, moduleID: moduleID, from: storeURL, to: url)
        try compiler.finishDatabase(at: url)
        return try await use(url)
    }

    private static func copy(kind: ModuleType, moduleID: String, from storeURL: URL, to url: URL) throws {
        // ATTACH would otherwise create an empty store at a missing path.
        guard storeURL.isFileURL, FileManager.default.fileExists(atPath: storeURL.path) else {
            throw CocoaError(.fileNoSuchFile, userInfo: [NSFilePathErrorKey: storeURL.path])
        }
        let queue = try DatabaseQueue(path: url.path)
        try queue.writeWithoutTransaction { db in
            try db.execute(sql: "PRAGMA main.journal_mode = DELETE")
            try db.execute(sql: "ATTACH DATABASE ? AS phone", arguments: [storeURL.path])
            // A deferred transaction writes only main and holds one WAL read
            // snapshot of the phone across the header and all its children.
            try db.inTransaction(.deferred) {
                for shape in LampModuleCompiledSchema.tables(for: kind) {
                    try insert(shape, kind: kind, moduleID: moduleID, in: db)
                }
                return .commit
            }
        }
        try queue.close()
    }

    private static func insert(
        _ shape: LampModuleTableShape, kind: ModuleType, moduleID: String, in db: Database
    ) throws {
        guard let landing = CompiledModuleLanding.table(shape.table, of: kind) else {
            throw Failure.unsupportedTable(kind, shape.table)
        }
        let selection: String
        switch (kind, shape.table) {
        case (.quiz, "quiz_modules"):
            // Leave an unknown questions_per_reading NULL. The compiled
            // NOT NULL constraint refuses a phone row missing age_groups_json.
            selection = "WHERE id = ?"
        case (.quiz, "quiz_questions"):
            // The new file assigns its own IDs in the original question order.
            selection = "WHERE quiz_module_id = ? ORDER BY id"
        default:
            throw Failure.unsupportedTable(kind, shape.table)
        }

        let columns = shape.columns.filter { landing.notKept[$0] == nil }
            .map(\.quotedDatabaseIdentifier).joined(separator: ", ")
        try db.execute(sql: """
            INSERT INTO main.\(shape.table.quotedDatabaseIdentifier) (\(columns))
            SELECT \(columns) FROM phone.\(landing.destination.quotedDatabaseIdentifier) \(selection)
            """, arguments: [moduleID])
        if shape.table == "quiz_modules", db.changesCount != 1 {
            throw Failure.missingModule(moduleID)
        }
    }
}

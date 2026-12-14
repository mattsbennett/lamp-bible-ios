import Foundation
import GRDB
import LampCore
import LampModuleKit

/// Give the phone its usual table names without changing what core sees
/// in sqlite_master, or writing to the installed database.
enum TranslationViews {
    static func install(in db: Database, moduleID: String) throws {
        let tables = Set(try String.fetchAll(db, sql: """
            SELECT name FROM main.sqlite_master WHERE type IN ('table', 'view')
            """))
        // Match the landing: shared metadata wins even if compact tables coexist.
        let shared = tables.contains("translations")
        guard shared || (tables.contains("translation_meta") && tables.contains("verses")) else { return }

        // SQLite doesn't accept bound parameters in a view definition.
        guard !moduleID.utf8.contains(0) else { throw CocoaError(.fileReadCorruptFile) }
        let literal = moduleID.replacingOccurrences(of: "'", with: "''", options: .literal)
        var prepared = false
        for shape in LampModuleCompiledSchema.tables(for: .translation) {
            let metadata = shape.table == "translation_meta"
            let view = metadata ? "translations" : "translation_\(shape.table)"
            let table = shared ? view : shape.table
            let present = tables.contains(table)
            var fields = shape.columns
            if metadata {
                fields += ["file_path", "file_hash", "last_synced", "is_bundled", "created_at", "updated_at"]
            } else {
                fields.append("translation_id")
                if shape.table == "books" { fields.append("book_number") }
            }
            let columns = Set(try Row.fetchAll(db, sql: "PRAGMA main.table_info(\(table))")
                .map { $0["name"] as String })
            if shared && columns.isSuperset(of: fields) { continue }

            // The landing numbered verses and headings in source order.
            // A view has no rowid of its own, so project the main table's.
            let numbered = shape.table == "verses" || shape.table == "headings"
            var rowID = "NULL"
            if present, numbered, !columns.contains("id"),
               try Bool.fetchOne(db, sql: """
                   SELECT wr = 0 FROM pragma_table_list(?) WHERE schema = 'main' AND type = 'table'
                   """, arguments: [table]) == true {
                rowID = "rowid"
            }
            let projection = fields.map { column -> String in
                guard present else { return "NULL AS \(column)" }
                if !shared {
                    switch column {
                    case "translation_id": return "'\(literal)' AS translation_id"
                    case "file_path": return "'\(literal).lamp' AS file_path"
                    case "file_hash", "last_synced", "created_at", "updated_at": return "NULL AS \(column)"
                    case "is_bundled": return "0 AS is_bundled"
                    case "id" where table == "books": return "'\(literal):' || id AS id"
                    case "book_number": return "id AS book_number"
                    default: break
                    }
                }
                if columns.contains(column) { return column }
                if column == "id" { return "\(rowID) AS id" }
                if column == "is_bundled" { return "0 AS is_bundled" }
                return "NULL AS \(column)"
            }
            if !prepared {
                try db.execute(sql: "PRAGMA temp_store = MEMORY")
                prepared = true
            }
            let source = present ? "FROM main.\(table)" : "WHERE 0"
            try db.execute(sql: "CREATE TEMP VIEW \(view) AS SELECT \(projection.joined(separator: ", ")) \(source)")
        }
    }
}

/// Everything a synchronous reader can ask about the translation without
/// reading verse text. Published together with the file's listed identity.
struct TranslationSummary: Sendable {
    let module: TranslationModule
    let books: [TranslationBook]
    let chapterCounts: [Int: Int]
    let bookNames: [Int: String]
    let versification: LampVersification
    let tagSources: [LampTranslationSource]
    let refs: [Int32]

    static func read(in db: Database, moduleID: String) throws -> TranslationSummary {
        // Shared files may carry the exporting device's sync fields, or
        // omit them. Only the content columns belong to the translation.
        guard let metadata = try Row.fetchOne(db, sql: """
            SELECT id, name, abbreviation, description, language, language_name, text_direction,
                   translation_philosophy, year, publisher, copyright, copyright_year, license,
                   source_texts_json, features_json, versification, ? AS file_path, 0 AS is_bundled
            FROM translations WHERE id = ? COLLATE BINARY
            """, arguments: ["\(moduleID).lamp", moduleID]) else {
            throw LampLibraryError.moduleNotFound(moduleID)
        }
        // The models' init(row:) subscripts trap on unexpected NULLs.
        // Decode through Codable so a malformed file fails just this summary.
        let decoder = FetchableRecordDecoder()
        let module = try decoder.decode(TranslationModule.self, from: metadata)
        let books = try db.tableExists("translation_books") || db.viewExists("translation_books")
            ? Row.fetchAll(db, sql: """
                SELECT * FROM translation_books WHERE translation_id = ? ORDER BY book_number
                """, arguments: [moduleID]).map { try decoder.decode(TranslationBook.self, from: $0) } : []
        let hasVerses = try db.tableExists("translation_verses") || db.viewExists("translation_verses")
        var counts: [Int: Int] = [:]
        for book in books { counts[book.bookNumber] = book.chapterCount }
        if hasVerses && counts.isEmpty {
            counts = try TranslationRows.coverage(db, id: moduleID)
        }
        var refs: [Int32] = []
        if hasVerses {
            refs = try TranslationRows.refs(db, id: moduleID)
        }
        return try TranslationSummary(
            module: module, books: books, chapterCounts: counts.filter { $0.value > 0 },
            bookNames: LampTranslationCoverage.bookNames(in: db, translationID: moduleID),
            versification: LampVersification.declared(in: db, translationID: moduleID),
            tagSources: LampTranslationSource.parsed(module.sourceTextsJson),
            refs: refs
        )
    }
}

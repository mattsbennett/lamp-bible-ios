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
        guard tables.contains("translation_meta"), tables.contains("verses"),
              !tables.contains("translation_verses") else { return }

        // SQLite doesn't accept bound parameters in a view definition.
        guard !moduleID.utf8.contains(0) else { throw CocoaError(.fileReadCorruptFile) }
        let literal = moduleID.replacingOccurrences(of: "'", with: "''", options: .literal)
        try db.execute(sql: "PRAGMA temp_store = MEMORY")
        for shape in LampModuleCompiledSchema.tables(for: .translation) {
            let table = shape.table
            let present = tables.contains(table)
            let columns = Set(try Row.fetchAll(db, sql: "PRAGMA main.table_info(\(table))")
                .map { $0["name"] as String })
            // Only names from core's schema enter the SQL. Older portable
            // files can also omit the local verse and heading IDs and poetry.
            var fields = shape.columns.map { column in
                if table == "books", column == "id" {
                    return present ? "'\(literal):' || id AS id" : "NULL AS id"
                }
                let optional = shape.mayBeAbsent.contains(column) || column == "poetry_json"
                    || (column == "id" && (table == "verses" || table == "headings"))
                return !present || (optional && !columns.contains(column)) ? "NULL AS \(column)" : column
            }
            let view: String
            if table == "translation_meta" {
                view = "translations"
                fields += ["'\(literal).lamp' AS file_path", "NULL AS file_hash", "NULL AS last_synced",
                           "0 AS is_bundled", "NULL AS created_at", "NULL AS updated_at"]
            } else {
                view = "translation_\(table)"
                fields.append("'\(literal)' AS translation_id")
                if table == "books" {
                    fields.append(present ? "id AS book_number" : "NULL AS book_number")
                }
            }
            let source = present ? "FROM main.\(table)" : "WHERE 0"
            try db.execute(sql: "CREATE TEMP VIEW \(view) AS SELECT \(fields.joined(separator: ", ")) \(source)")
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
        guard let module = try TranslationModule.fetchOne(db, sql: """
            SELECT id, name, abbreviation, description, language, language_name, text_direction,
                   translation_philosophy, year, publisher, copyright, copyright_year, license,
                   source_texts_json, features_json, versification, ? AS file_path, 0 AS is_bundled
            FROM translations WHERE id = ? COLLATE BINARY
            """, arguments: ["\(moduleID).lamp", moduleID]) else {
            throw LampLibraryError.moduleNotFound(moduleID)
        }
        let books = try db.tableExists("translation_books") || db.viewExists("translation_books")
            ? TranslationBook.fetchAll(db, sql: """
                SELECT * FROM translation_books WHERE translation_id = ? ORDER BY book_number
                """, arguments: [moduleID]) : []
        var counts: [Int: Int] = [:]
        for book in books { counts[book.bookNumber] = book.chapterCount }
        if counts.isEmpty {
            for row in try Row.fetchAll(db, sql: """
                SELECT book, MAX(chapter) AS chapters FROM translation_verses
                WHERE translation_id = ? GROUP BY book
                """, arguments: [moduleID]) {
                guard let book: Int = row["book"], let chapters: Int = row["chapters"] else {
                    throw CocoaError(.fileReadCorruptFile)
                }
                counts[book] = chapters
            }
        }
        return try TranslationSummary(
            module: module, books: books, chapterCounts: counts.filter { $0.value > 0 },
            bookNames: LampTranslationCoverage.bookNames(in: db, translationID: moduleID),
            versification: LampVersification.declared(in: db, translationID: moduleID),
            tagSources: LampTranslationSource.parsed(module.sourceTextsJson),
            refs: Int32.fetchAll(db, sql: """
                SELECT ref FROM translation_verses WHERE translation_id = ? ORDER BY ref
                """, arguments: [moduleID])
        )
    }
}

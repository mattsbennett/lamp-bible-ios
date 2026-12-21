import CryptoKit
import Foundation
import GRDB
import LampCore
import LampModuleKit

/// Recheck ownership and the rows behind staged work in the transaction
/// that flips the claim. A reimport can leave IDs and counts unchanged.
enum ConversionInventory {
    // A malformed row can block conversion precisely because the full
    // model cannot decode. Read only its name for the pause in Settings.
    static func moduleName(id: String, in db: Database) throws -> String? {
        try String.fetchOne(db, sql: """
            SELECT name FROM modules WHERE id = :id
            UNION ALL SELECT name FROM translations WHERE id = :id
            UNION ALL SELECT name FROM plans WHERE id = :id
            UNION ALL SELECT name FROM quiz_modules WHERE id = :id
            LIMIT 1
            """, arguments: ["id": id])
    }

    static func registryOwners(in db: Database) throws -> [Row] {
        // Even a row the pass skips owns its ID and takes space.
        // GRDB reads TEXT as a C string. Preserve embedded NULs in highlight IDs.
        try Row.fetchAll(db, sql: """
            SELECT CASE WHEN m.type = 'highlights' THEN CAST(m.id AS BLOB) ELSE m.id END AS id,
                   m.type, (b.is_editable != 0 OR m.is_editable != 0) AS editable, m.file_path, 0 AS bundled
            FROM modules m LEFT JOIN book_modules b ON b.id = m.id
            UNION ALL SELECT id, 'translation', 0, NULL, is_bundled != 0 FROM translations
            UNION ALL SELECT id, 'plan', 0, NULL, 0 FROM plans
            UNION ALL SELECT id, 'quiz', 0, NULL, 0 FROM quiz_modules
            ORDER BY id, type
            """)
    }

    static func matches(_ kind: ModuleType, _ ids: [LampExactID], in db: Database) throws -> Bool {
        let header: String
        switch kind {
        case .book, .dictionary, .commentary:
            return try String.fetchAll(db, sql: "SELECT id FROM modules WHERE type = ? ORDER BY id",
                                       arguments: [kind.rawValue]).map(LampExactID.init) == ids
                && Int.fetchOne(db, sql: """
                    SELECT COUNT(*) FROM modules WHERE type = ? AND id IN
                    (SELECT id FROM quiz_modules UNION ALL SELECT id FROM translations UNION ALL SELECT id FROM plans)
                    """, arguments: [kind.rawValue]) == 0
        case .quiz: header = "quiz_modules"
        case .plan: header = "plans"
        case .translation:
            // A row can become bundled between preflight and staging.
            guard try Int.fetchOne(db, sql: "SELECT 1 FROM translations WHERE is_bundled != 0 LIMIT 1") == nil
            else { return false }
            header = "translations"
        default: throw LibraryConversion.Failure.unsupported
        }
        let others = ["modules", "translations", "plans", "quiz_modules"].filter { $0 != header }
            .map { "SELECT id FROM \($0)" }.joined(separator: " UNION ALL ")
        return try String.fetchAll(db, sql: "SELECT id FROM \(header) ORDER BY id").map(LampExactID.init) == ids
            && Int.fetchOne(db, sql: """
                SELECT COUNT(*) FROM \(header) h WHERE h.id IN (\(others))
                """) == 0
    }

    static func fingerprint(_ kind: ModuleType, id: String, in db: Database) throws -> String {
        let encoder = JSONEncoder()
        encoder.outputFormatting = .sortedKeys
        var hash = SHA256()
        // The phone's records omit some columns. Hash the complete rows
        // in landing order, including their table names and local IDs.
        func hashRows(_ table: String, owner: String) throws {
            let columns = try db.columns(in: table).map { $0.name.quotedDatabaseIdentifier }.joined(separator: ", ")
            hash.update(data: Data(table.utf8))
            let rows = try String.fetchCursor(db, sql: """
                SELECT json_array(\(columns)) FROM \(table) WHERE \(owner) = ? ORDER BY rowid
                """, arguments: [id])
            while let row = try rows.next() { hash.update(data: Data(row.utf8)) }
        }
        switch kind {
        case .book:
            guard let header = try BookModule.fetchOne(db, key: id), header.isEditable == 0,
                  let registry = try ModuleRegistry.oldModule(id: id, excluding: [], in: db),
                  registry.type == .book, !registry.isEditable else { throw LibraryConversion.Failure.changed }
            hash.update(data: try encoder.encode(registry))
            hash.update(data: try encoder.encode(header))
            let rows = try BookSection.filter(Column("module_id") == id).order(Column.rowID).fetchCursor(db)
            while let row = try rows.next() { hash.update(data: try encoder.encode(row)) }
        case .translation:
            try hashRows("translations", owner: "id")
            for table in ["translation_books", "translation_verses", "translation_headings"] {
                try hashRows(table, owner: "translation_id")
            }
        case .commentary:
            for table in ["modules", "commentary_series", "commentary_books", "commentary_units", "commentary_front_matter"] {
                let owner = table == "modules" || table == "commentary_series" ? "id" : "module_id"
                try hashRows(table, owner: owner)
            }
        case .dictionary:
            // Include the bibliography, derived search text, article order
            // and media. The phone's Codable records omit several of these.
            for shape in LampModuleCompiledSchema.tables(for: .dictionary) {
                guard let landing = CompiledModuleLanding.table(shape.table, of: kind) else {
                    throw LibraryConversion.Failure.unsupported
                }
                let header = landing.destination == "modules"
                let owner = header ? "id" : "module_id"
                let names = shape.columns.filter { landing.notKept[$0] == nil }
                    + (header ? ["file_path", "file_hash", "is_editable"] : [])
                let columns = names.map(\.quotedDatabaseIdentifier).joined(separator: ", ")
                hash.update(data: Data(shape.table.utf8))
                let rows = try String.fetchCursor(db, sql: """
                    SELECT json_array(\(columns)) FROM \(landing.destination.quotedDatabaseIdentifier)
                    WHERE \(owner) = ? ORDER BY rowid
                    """, arguments: [id])
                while let row = try rows.next() { hash.update(data: Data(row.utf8)) }
            }
        case .quiz:
            guard let header = try QuizModule.fetchOne(db, key: id) else { throw LibraryConversion.Failure.changed }
            hash.update(data: try encoder.encode(header))
            let rows = try QuizQuestion.filter(Column("quiz_module_id") == id).order(Column("id")).fetchCursor(db)
            while let row = try rows.next() { hash.update(data: try encoder.encode(row)) }
        case .plan:
            guard let header = try Plan.fetchOne(db, key: id) else { throw LibraryConversion.Failure.changed }
            hash.update(data: try encoder.encode(header))
            // Plan omits the attribution that copyCompiled also preserves.
            guard let row = try Row.fetchOne(db, sql: "SELECT source, license, file_path FROM plans WHERE id = ?",
                                             arguments: [id]) else { throw LibraryConversion.Failure.changed }
            let fields: [String?] = [row["source"], row["license"], row["file_path"]]
            hash.update(data: try encoder.encode(fields))
            let days = try PlanDay.filter(Column("plan_id") == id).order(Column("day")).fetchCursor(db)
            while let day = try days.next() { hash.update(data: try encoder.encode(day)) }
        default: throw LibraryConversion.Failure.unsupported
        }
        return Data(hash.finalize()).base64EncodedString()
    }

    // A server copy can disagree with the old registration. Check it
    // before installing anything or placing any pictures.
    static func editableBook(at url: URL, id: String) throws -> Bool {
        var configuration = Configuration()
        configuration.readonly = true
        let queue = try DatabaseQueue(path: url.path, configuration: configuration)
        return try queue.read { db in
            guard let book = try BookModule.fetchOne(db, key: id) else { throw LibraryConversion.Failure.identity }
            return book.isEditable != 0
        }
    }

    static func checkCounts(in database: ModuleDatabase, phone: PhoneLibrary, kind: ModuleType, id: String) throws {
        switch kind {
        case .translation:
            // Compact files expose these names as TEMP views. A shared
            // file can omit a child table entirely when it has no rows.
            func counts(_ db: Database, wholeFile: Bool) throws -> [Int] {
                func count(_ table: String, owner: String) throws -> Int {
                    let scoped = try Int.fetchOne(db, sql: "SELECT COUNT(*) FROM \(table) WHERE \(owner) = ? COLLATE BINARY",
                                                  arguments: [id]) ?? 0
                    if wholeFile, try Int.fetchOne(db, sql: "SELECT COUNT(*) FROM \(table)") != scoped {
                        throw LibraryConversion.Failure.counts
                    }
                    return scoped
                }
                guard try count("translations", owner: "id") == 1 else { throw LibraryConversion.Failure.counts }
                return try ["translation_books", "translation_verses", "translation_headings"].map { table in
                    guard try db.tableExists(table) || db.viewExists(table) else { return 0 }
                    return try count(table, owner: "translation_id")
                }
            }
            let expected = try database.read { try counts($0, wholeFile: false) }
            try phone.read(moduleID: id, kind: kind) { db in
                let shared = try db.tableExists("translations", in: "main") || db.viewExists("translations", in: "main")
                guard try counts(db, wholeFile: shared) == expected else { throw LibraryConversion.Failure.counts }
            }
        case .book:
            let count = try database.read { try BookSection.filter(Column("module_id") == id).fetchCount($0) }
            try phone.read(moduleID: id, kind: .book) { db in
                guard try BookModule.fetchCount(db) == 1, try BookModule.fetchOne(db, key: id)?.isEditable == 0,
                      try BookSection.fetchCount(db) == count,
                      try BookSection.filter(Column("module_id") == id).fetchCount(db) == count
                else { throw LibraryConversion.Failure.counts }
            }
        case .commentary:
            func counts(_ db: Database, scoped: Bool) throws -> [Int] {
                try LampModuleCompiledSchema.tables(for: .commentary).map { shape in
                    guard try db.tableExists(shape.table) else { return 0 }
                    let condition = scoped ? " WHERE module_id = ?" : ""
                    return try Int.fetchOne(db, sql: "SELECT COUNT(*) FROM \(shape.table)\(condition)",
                                            arguments: scoped ? [id] : []) ?? 0
                }
            }
            let (series, expected) = try database.read {
                (try ModuleRebuild.commentarySeries(id, in: $0, schema: "main"), try counts($0, scoped: true))
            }
            try phone.read(moduleID: id, kind: kind) { db in
                guard try db.tableExists("series_meta", in: "main") == series, expected.first != 0,
                      try counts(db, scoped: !series) == expected else { throw LibraryConversion.Failure.counts }
                if series {
                    guard try db.tableExists("module_format"),
                          try Int.fetchOne(db, sql: "SELECT COUNT(*) FROM series_meta WHERE id = ?", arguments: [id]) == 1,
                          try Int.fetchOne(db, sql: """
                            SELECT COUNT(*) FROM module_format
                            WHERE module_id = ? AND module_type = 'commentary' AND format_version != ''
                            """, arguments: [id]) == 1 else { throw LibraryConversion.Failure.identity }
                }
            }
        case .dictionary:
            func counts(_ db: Database) throws -> [Int] {
                try ["dictionary_entries", "dictionary_articles"].map { table in
                    guard try db.tableExists(table) else { return 0 }
                    return try Int.fetchOne(db, sql: "SELECT COUNT(*) FROM \(table) WHERE module_id = ?", arguments: [id]) ?? 0
                }
            }
            let expected = try database.read(counts)
            try phone.read(moduleID: id, kind: .dictionary) { db in
                let legacy = try db.tableExists("module_meta") || db.viewExists("module_meta")
                let table = legacy ? "module_meta" : "module_metadata"
                guard try Int.fetchOne(db, sql: "SELECT COUNT(*) FROM \(table) WHERE id = ?", arguments: [id]) == 1,
                      try counts(db) == expected else { throw LibraryConversion.Failure.counts }
            }
        case .quiz:
            let counts = try database.read { db in
                (headers: try QuizModule.filter(Column("id") == id).fetchCount(db),
                 questions: try QuizQuestion.filter(Column("quiz_module_id") == id).fetchCount(db))
            }
            try phone.read(moduleID: id, kind: .quiz) { db in
                guard try QuizModule.fetchCount(db) == counts.headers, try QuizModule.fetchOne(db, key: id) != nil,
                      try QuizQuestion.fetchCount(db) == counts.questions else { throw LibraryConversion.Failure.counts }
            }
        case .plan:
            let days = try database.read { try PlanDay.filter(Column("plan_id") == id).fetchCount($0) }
            try phone.read(moduleID: id, kind: .plan) { db in
                guard try Plan.fetchCount(db) == 1, try Plan.fetchOne(db, key: id) != nil,
                      try PlanDay.fetchCount(db) == days else { throw LibraryConversion.Failure.counts }
            }
        default: throw LibraryConversion.Failure.unsupported
        }
    }
}

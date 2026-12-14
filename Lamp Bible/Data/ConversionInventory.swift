import CryptoKit
import Foundation
import GRDB
import LampCore
import LampModuleKit

/// Recheck ownership and the rows behind staged work in the transaction
/// that flips the claim. A reimport can leave IDs and counts unchanged.
enum ConversionInventory {
    static func matches(_ kind: ModuleType, _ ids: [LampExactID], in db: Database) throws -> Bool {
        let header: String
        let other: String
        switch kind {
        case .book, .dictionary, .commentary:
            return try String.fetchAll(db, sql: "SELECT id FROM modules WHERE type = ? ORDER BY id",
                                       arguments: [kind.rawValue]).map(LampExactID.init) == ids
                && Int.fetchOne(db, sql: """
                    SELECT COUNT(*) FROM modules WHERE type = ? AND id IN
                    (SELECT id FROM quiz_modules UNION ALL SELECT id FROM translations UNION ALL SELECT id FROM plans)
                    """, arguments: [kind.rawValue]) == 0
        case .quiz: (header, other) = ("quiz_modules", "plans")
        case .plan: (header, other) = ("plans", "quiz_modules")
        default: throw LibraryConversion.Failure.unsupported
        }
        return try String.fetchAll(db, sql: "SELECT id FROM \(header) ORDER BY id").map(LampExactID.init) == ids
            && Int.fetchOne(db, sql: """
                SELECT COUNT(*) FROM \(header) h WHERE h.id IN
                (SELECT id FROM modules UNION ALL SELECT id FROM translations UNION ALL SELECT id FROM \(other))
                """) == 0
    }

    static func fingerprint(_ kind: ModuleType, id: String, in db: Database) throws -> String {
        let encoder = JSONEncoder()
        encoder.outputFormatting = .sortedKeys
        var hash = SHA256()
        switch kind {
        case .book:
            guard let header = try BookModule.fetchOne(db, key: id), header.isEditable == 0,
                  let registry = try ModuleRegistry.oldModule(id: id, excluding: [], in: db),
                  registry.type == .book, !registry.isEditable else { throw LibraryConversion.Failure.changed }
            hash.update(data: try encoder.encode(registry))
            hash.update(data: try encoder.encode(header))
            let rows = try BookSection.filter(Column("module_id") == id).order(Column.rowID).fetchCursor(db)
            while let row = try rows.next() { hash.update(data: try encoder.encode(row)) }
        case .commentary:
            // The phone's records don't include media, blocks, declared
            // IDs or footnote text. Hash all columns, in landing order.
            for table in ["modules", "commentary_series", "commentary_books", "commentary_units", "commentary_front_matter"] {
                let owner = table == "modules" || table == "commentary_series" ? "id" : "module_id"
                let columns = try db.columns(in: table).map { $0.name.quotedDatabaseIdentifier }.joined(separator: ", ")
                hash.update(data: Data(table.utf8))
                let rows = try String.fetchCursor(db, sql: """
                    SELECT json_array(\(columns)) FROM \(table) WHERE \(owner) = ? ORDER BY rowid
                    """, arguments: [id])
                while let row = try rows.next() { hash.update(data: Data(row.utf8)) }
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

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

    static func checkCounts(in database: ModuleDatabase, phone: PhoneLibrary, kind: ModuleType, id: String) throws {
        switch kind {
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

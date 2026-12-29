import Foundation
import GRDB
import LampCore
import LampModuleKit

extension ModuleDatabase {
    var quizzes: QuizReads { .user(self) }
}

/// Bundled quizzes stay in the bundle. Installed ones are read from the
/// library.
enum QuizReads {
    case bundled
    case user(ModuleDatabase)

    private func read<T>(_ id: String, missing: T, _ body: (Database) throws -> T) throws -> T {
        switch self {
        case .bundled:
            let bundle = BundledModuleDatabase.shared
            guard bundle.available else { return missing }
            return try bundle.read { db in
                try db.tableExists("quiz_modules") ? body(db) : missing
            }
        case .user(let store):
            do {
                return try store.phone.read(moduleID: id, kind: .quiz, body)
            } catch LampLibraryError.moduleNotFound {
                return missing
            }
        }
    }

    private func modules(planId: String?) throws -> [QuizModule] {
        // Decode the phone record directly. The compiled column is nullable
        // and an omitted questions_per_reading must remain unknown.
        let fetch = { (db: Database) throws -> [QuizModule] in
            var query = QuizModule.order(Column("name"), Column("id"))
            if let planId { query = query.filter(Column("plan_id") == planId) }
            return try query.fetchAll(db)
        }
        switch self {
        case .bundled:
            let bundle = BundledModuleDatabase.shared
            guard bundle.available else { return [] }
            return try bundle.read { db in try db.tableExists("quiz_modules") ? fetch(db) : [] }
        case .user(let store):
            var modules: [QuizModule] = []
            for file in try store.phone.installedModules() where file.module.kind == .quiz {
                modules += try store.phone.readForListing(moduleID: file.module.id, kind: .quiz, fetch) { [] }
            }
            // Match ORDER BY name, id (SQLite BINARY), including accented names.
            return modules.sorted {
                (LampExactID($0.name), LampExactID($0.id)) < (LampExactID($1.name), LampExactID($1.id))
            }
        }
    }

    func getAllQuizModules() throws -> [QuizModule] {
        try modules(planId: nil)
    }

    func getQuizModule(id: String) throws -> QuizModule? {
        try read(id, missing: nil) { try QuizModule.fetchOne($0, key: id) }
    }

    func getQuizModulesForPlan(planId: String) throws -> [QuizModule] {
        try modules(planId: planId)
    }

    func getQuizQuestion(moduleId: String, rowID: Int64) throws -> QuizQuestion? {
        try read(moduleId, missing: nil) { db in
            try QuizQuestion.filter(Column("quiz_module_id") == moduleId)
                .filter(Column("id") == rowID).fetchOne(db)
        }
    }

    /// Get quiz questions for a specific reading
    func getQuizQuestionsForReading(moduleId: String, day: Int, sv: Int, ev: Int, ageGroup: String) throws -> [QuizQuestion] {
        try read(moduleId, missing: []) { db in
            try QuizQuestion
                .filter(Column("quiz_module_id") == moduleId)
                .filter(Column("day") == day)
                .filter(Column("sv") == sv)
                .filter(Column("ev") == ev)
                .filter(Column("age_group") == ageGroup)
                .order(Column("question_index"))
                .fetchAll(db)
        }
    }

    func questionsForDay(moduleId: String, day: Int, ageGroup: String) throws -> [QuizQuestion] {
        try read(moduleId, missing: []) { db in
            try QuizQuestion
                .filter(Column("quiz_module_id") == moduleId)
                .filter(Column("day") == day)
                .filter(Column("age_group") == ageGroup)
                .order(Column("sv"), Column("ev"), Column("question_index"))
                .fetchAll(db)
        }
    }

    /// Get distinct age groups used in quiz questions for a module
    func getQuizQuestionAgeGroups(moduleId: String) throws -> [String] {
        try read(moduleId, missing: []) { db in
            try String.fetchAll(db, sql: """
                SELECT DISTINCT age_group FROM quiz_questions
                WHERE quiz_module_id = ?
                ORDER BY age_group
            """, arguments: [moduleId])
        }
    }

    /// Get distinct days that have quiz questions for a module
    func getQuizDays(moduleId: String) throws -> [Int] {
        try read(moduleId, missing: []) { db in
            try Int.fetchAll(db, sql: """
                SELECT DISTINCT day FROM quiz_questions
                WHERE quiz_module_id = ?
                ORDER BY day
            """, arguments: [moduleId])
        }
    }

    /// Get question count for a module
    func getQuizQuestionCount(moduleId: String) throws -> Int {
        try read(moduleId, missing: 0) { db in
            try QuizQuestion
                .filter(Column("quiz_module_id") == moduleId)
                .fetchCount(db)
        }
    }

    /// The tie order of core's single-table quiz search. Read the keys in
    /// the same snapshot as the hits, before releasing the file's reader.
    static func searchPositions(in db: Database, rowIDs: [Int64]) throws -> [Int64: QuizSearchPosition] {
        var positions: [Int64: QuizSearchPosition] = [:]
        for start in stride(from: 0, to: rowIDs.count, by: 500) {
            let ids = rowIDs[start...].prefix(500)
            let slots = ids.map { _ in "?" }.joined(separator: ",")
            for row in try Row.fetchAll(db, sql: """
                SELECT id, day, sv, age_group, question_index FROM quiz_questions WHERE id IN (\(slots))
                """, arguments: StatementArguments(Array(ids))) {
                positions[row["id"]] = QuizSearchPosition(day: row["day"], sv: row["sv"],
                                                          group: LampExactID(row["age_group"]), index: row["question_index"])
            }
        }
        return positions
    }

    /// Search needs only these columns, including for older quiz headers.
    static func searchedModules(in db: Database) throws -> [LampSearchedModule] {
        guard try db.tableExists("quiz_modules") else { return [] }
        return try Row.fetchAll(db, sql: "SELECT id, name FROM quiz_modules ORDER BY name, id")
            .map { LampSearchedModule(id: $0["id"], name: $0["name"]) }
    }
}

struct QuizSearchPosition: Comparable {
    let day: Int
    let sv: Int
    let group: LampExactID
    let index: Int

    static func < (lhs: Self, rhs: Self) -> Bool {
        (lhs.day, lhs.sv, lhs.group, lhs.index) < (rhs.day, rhs.sv, rhs.group, rhs.index)
    }
}

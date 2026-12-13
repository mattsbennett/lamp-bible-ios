import Foundation
import GRDB
import LampCore
import LampModuleKit

extension ModuleDatabase {
    var plans: PlanReads { .user(self) }
}

/// The bundle stays separate. Take the claim once per user query, including
/// a list or search spanning several installed databases.
enum PlanReads {
    case bundled
    case user(ModuleDatabase)

    private func read<T>(_ id: String, _ body: (Database) throws -> T?) throws -> T? {
        switch self {
        case .bundled:
            let bundle = BundledModuleDatabase.shared
            guard bundle.available else { return nil }
            return try bundle.read(body)
        case .user(let store):
            guard store.isClaimed(.plan) else { return try store.read(body) }
            do {
                return try store.phone.read(moduleID: id, kind: .plan, body)
            } catch LampLibraryError.moduleNotFound {
                return nil
            }
        }
    }

    func getPlan(id: String) throws -> Plan? {
        try read(id) { try Plan.fetchOne($0, key: id) }
    }

    func getPlanDay(planId: String, day: Int) throws -> PlanDay? {
        try read(planId) { db in
            try PlanDay.filter(Column("plan_id") == planId && Column("day") == day).fetchOne(db)
        }
    }

    /// Core searches plan headers in memory. Read each database once, then
    /// let the caller merge bundle overrides before applying the search limit.
    func getAllPlans() throws -> [Plan] {
        let fetch = { (db: Database) in try Plan.order(Column("name"), Column("id")).fetchAll(db) }
        switch self {
        case .bundled:
            let bundle = BundledModuleDatabase.shared
            guard bundle.available else { return [] }
            return try bundle.read(fetch)
        case .user(let store):
            guard store.isClaimed(.plan) else { return try store.read(fetch) }
            return try installedPlans(store).sorted {
                (LampExactID($0.name), LampExactID($0.id)) < (LampExactID($1.name), LampExactID($1.id))
            }
        }
    }

    private func installedPlans(_ store: ModuleDatabase) throws -> [Plan] {
        var plans: [Plan] = []
        for file in try store.phone.installedModules() where file.module.kind == .plan {
            let id = file.module.id
            let plan = try store.phone.readForListing(moduleID: id, kind: .plan) {
                try Plan.fetchOne($0, key: id)
            } ifUnavailable: { nil }
            if let plan { plans.append(plan) }
        }
        return plans
    }

    func installedPlanFiles(
        claims snapshot: Set<ModuleType>? = nil
    ) throws -> [(id: String, filePath: String, fileHash: String?)] {
        guard case .user(let store) = self else { return [] }
        if (snapshot ?? store.claimedKinds).contains(.plan) {
            // Sharing needs the archive name even if a database is damaged.
            // The published listing can outlive an archive removed by sync.
            return try store.phone.installedModules()
                .filter { $0.module.kind == .plan && FileManager.default.fileExists(atPath: $0.fileURL.path) }
                .map { $0.module.id }
                .sorted { LampExactID($0) < LampExactID($1) }
                .map { ($0, "\($0).lamp", nil) }
        }
        return try store.read { db in
            try Row.fetchAll(db, sql: """
                SELECT id, file_path, file_hash FROM plans
                WHERE file_path IS NOT NULL AND file_path != '' ORDER BY id
                """).map { ($0["id"], $0["file_path"], $0["file_hash"]) }
        }
    }
}

//
//  ReadingPlanLibrary.swift
//  Lamp Bible
//

import Foundation
import LampModuleKit

/// A user's plan stands in for a bundled one of the same ID.
enum ReadingPlanLibrary {
    static func allPlans() -> [Plan] {
        let plans = plansBySource()
        return plans.bundled + plans.user
    }

    static func plan(id: String, database: ModuleDatabase = .shared) -> Plan? {
        if let plan = try? database.plans.getPlan(id: id) { return plan }
        return try? PlanReads.bundled.getPlan(id: id)
    }

    /// A missing day in a user's plan never falls through to the bundle.
    static func planDay(planId: String, day: Int) throws -> PlanDay? {
        let owner = isUserPlan(id: planId) ? ModuleDatabase.shared.plans : PlanReads.bundled
        return try owner.getPlanDay(planId: planId, day: day)
    }

    static func isUserPlan(id: String) -> Bool {
        (try? ModuleDatabase.shared.plans.getPlan(id: id)) != nil
    }

    static func plansBySource() -> (bundled: [Plan], user: [Plan]) {
        let users = (try? ModuleDatabase.shared.plans.getAllPlans()) ?? []
        let userIDs = Set(users.map { LampExactID($0.id) })
        let bundled = ((try? PlanReads.bundled.getAllPlans()) ?? []).filter { !userIDs.contains(LampExactID($0.id)) }
        return (bundled, users.sorted {
            let order = $0.name.localizedCaseInsensitiveCompare($1.name)
            return order == .orderedSame ? LampExactID($0.id) < LampExactID($1.id) : order == .orderedAscending
        })
    }

    /// Deletes one of the user's plans, here and from the synced library, and
    /// stops following it and drops its ticked readings, as the Mac does,
    /// unless a bundled plan of the same ID stands in.
    @concurrent static func delete(planId: String, database: ModuleDatabase = .shared) async throws {
        try database.beginEdit(.plan)
        defer { database.endEdit(.plan) }
        let manager = ModuleSyncManager.forPass(in: database)
        var queuedByCore = false
        if database.isClaimed(.plan) {
            queuedByCore = database.isSyncClaimed
            // Only the person's explicit removal can also deselect a plan.
            do {
                try await database.phone.remove(moduleID: planId, kind: .plan, queuingForSync: queuedByCore)
            } catch let error as RemovalUnfinished {
                await manager.scheduleRemoval(at: manager.getStorage())
                throw error
            }
        } else {
            try database.deletePlan(id: planId)
        }
        let storage = await manager.getStorage()
        if queuedByCore {
            await manager.scheduleRemoval(at: storage)
        } else {
            await manager.removeFromLibrary(type: .plan, moduleId: planId, storage: storage)
        }
        try stopFollowing(planId: planId, in: database.userDatabase)
        WidgetDataService.shared.refreshWidget()
    }

    private static func stopFollowing(planId: String, in user: UserDatabase) throws {
        guard ((try? PlanReads.bundled.getPlan(id: planId)) ?? nil) == nil else { return }
        try user.updateSettings { $0.removePlan(planId) }
        // Unticked one by one, so the progress ledger carries it.
        for reading in user.getCompletedReadings(forPlan: planId) {
            try user.removeCompletedReading(reading.id)
        }
    }
}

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
    @concurrent static func delete(planId: String) async throws {
        try ModuleDatabase.shared.conversionGate.beginEdit(.plan)
        defer { ModuleDatabase.shared.conversionGate.endEdit(.plan) }
        var queuedByCore = false
        if ModuleDatabase.shared.isClaimed(.plan) {
            queuedByCore = ModuleDatabase.shared.isSyncClaimed
            // Only the person's explicit removal can also deselect a plan.
            do {
                try await ModuleDatabase.shared.phone.remove(moduleID: planId, kind: .plan, queuingForSync: queuedByCore)
            } catch let error as RemovalUnfinished {
                await ModuleSyncManager.shared.scheduleRemoval(at: ModuleSyncManager.shared.getStorage())
                throw error
            }
        } else {
            try ModuleDatabase.shared.deletePlan(id: planId)
        }
        let manager = ModuleSyncManager.shared, storage = await manager.getStorage()
        if queuedByCore {
            await manager.scheduleRemoval(at: storage)
        } else {
            await manager.removeFromLibrary(type: .plan, moduleId: planId, storage: storage)
        }
        if ((try? PlanReads.bundled.getPlan(id: planId)) ?? nil) == nil {
            try UserDatabase.shared.updateSettings { $0.removePlan(planId) }
            // Unticked one by one, so the progress ledger carries it.
            for reading in UserDatabase.shared.getCompletedReadings(forPlan: planId) {
                try UserDatabase.shared.removeCompletedReading(reading.id)
            }
        }
        WidgetDataService.shared.refreshWidget()
    }
}

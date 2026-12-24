//
//  ModuleShelf.swift
//  Lamp BibleTests
//
//  Somewhere for a module's file to go, and to be read back from, so a
//  round trip can be exercised: out by this device's own export, and in again
//  as a file picked by hand.
//

import Foundation
import LampCore
@testable import Lamp_Bible

/// One module's file, outside the app, for the store `manager` has.
struct ModuleShelf {
    let manager: ModuleSyncManager
    let moduleID: String
    let moduleType: ModuleType
    private(set) var file: Data?

    init(manager: ModuleSyncManager, moduleID: String, moduleType: ModuleType) {
        self.manager = manager
        self.moduleID = moduleID
        self.moduleType = moduleType
    }

    /// Puts this device's export of the module on the shelf.
    mutating func publish() throws {
        let store = manager.database
        guard let module = try store.registry.getModule(id: moduleID) else {
            throw ModuleSyncError.moduleNotFound(moduleID)
        }
        switch moduleType {
        case .notes: file = try manager.exportNoteModuleToSQLite(module)
        case .devotional: file = try manager.exportDevotionalModuleToSQLite(module)
        case .highlights: file = try manager.exportHighlightModuleToSQLite(module)
        default: throw ModuleSyncError.moduleNotEditable(moduleID)
        }
        try store.clearPendingModulePublication(moduleId: moduleID)
    }

    /// Takes the shelf's copy in, and puts back what the merge leaves of
    /// this device's own.
    mutating func pull() async throws {
        guard let file else { throw ModuleStorageError.fileNotFound(moduleID) }
        try await manager.takeIn(file, id: moduleID, type: moduleType)
        if try manager.database.pendingModulePublications(type: moduleType).contains(moduleID) {
            try publish()
        }
    }
}

extension ModuleSyncManager {
    struct TakesInToTheAppsOwnStore: Error {}

    /// Takes in a module file's bytes as a file named `<id>.lamp` picked by
    /// hand. Never into the app's own store: there a hand import also goes up
    /// to the library being synced, so a test gives it a store of its own.
    func takeIn(_ file: Data, id: String, type: ModuleType) async throws {
        guard !database.isAppDatabase else { throw TakesInToTheAppsOwnStore() }
        let folder = FileManager.default.temporaryDirectory
            .appendingPathComponent("take-in-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let picked = folder.appendingPathComponent("\(id).lamp")
        try file.write(to: picked)
        try await importModuleFromFile(url: picked, moduleType: type)
    }
}

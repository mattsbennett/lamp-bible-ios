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

/// One module's file, outside the app.
struct ModuleShelf {
    let moduleID: String
    let moduleType: ModuleType
    private(set) var file: Data?

    init(moduleID: String, moduleType: ModuleType) {
        self.moduleID = moduleID
        self.moduleType = moduleType
    }

    /// Puts this device's export of the module on the shelf.
    mutating func publish() throws {
        let store = ModuleDatabase.shared
        guard let module = try store.registry.getModule(id: moduleID) else {
            throw ModuleSyncError.moduleNotFound(moduleID)
        }
        switch moduleType {
        case .notes: file = try ModuleSyncManager.shared.exportNoteModuleToSQLite(module)
        case .devotional: file = try ModuleSyncManager.shared.exportDevotionalModuleToSQLite(module)
        case .highlights: file = try ModuleSyncManager.shared.exportHighlightModuleToSQLite(module)
        default: throw ModuleSyncError.moduleNotEditable(moduleID)
        }
        try store.clearPendingModulePublication(moduleId: moduleID)
    }

    /// Takes the shelf's copy in, and puts back what the merge leaves of
    /// this device's own.
    mutating func pull() async throws {
        guard let file else { throw ModuleStorageError.fileNotFound(moduleID) }
        try await ModuleSyncManager.shared.takeIn(file, id: moduleID, type: moduleType)
        if try ModuleDatabase.shared.pendingModulePublications(type: moduleType).contains(moduleID) {
            try publish()
        }
    }
}

extension ModuleSyncManager {
    /// Takes in a module file's bytes as a file named `<id>.lamp` picked by
    /// hand.
    func takeIn(_ file: Data, id: String, type: ModuleType) async throws {
        let folder = FileManager.default.temporaryDirectory
            .appendingPathComponent("take-in-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let picked = folder.appendingPathComponent("\(id).lamp")
        try file.write(to: picked)
        try await importModuleFromFile(url: picked, moduleType: type)
    }
}

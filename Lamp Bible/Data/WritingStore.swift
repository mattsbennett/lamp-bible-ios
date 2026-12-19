import Foundation
import GRDB
import UIKit
import os

struct WritingStore {
    let database: ModuleDatabase
    let manager: ModuleSyncManager
    var afterRead: @Sendable () async -> Void = {}

    var beforeWrite: @Sendable () async throws -> Void = {}
    // Tests can join the detached exports before inspecting or removing their fixture.
    var didScheduleExport: @Sendable (Task<Void, Never>) -> Void = { _ in }

    static let shared = WritingStore(database: .shared, manager: .shared)

    // The picker logs WRITING OPEN after decoding the whole writing.
    static let logger = Logger(subsystem: "com.neus.Lamp-Bible", category: "WritingStore")

    // Files stay beside the database whichever store owns writing.
    private var media: DevotionalMediaStorage {
        DevotionalMediaStorage(writingDocuments: database.documentsURL)
    }

    func mediaFolder(writingId: String, moduleId: String) -> URL {
        media.mediaDirectory(devotionalId: writingId, moduleId: moduleId)
    }

    func ensureMediaFolder(writingId: String, moduleId: String) throws {
        try media.ensureMediaDirectory(devotionalId: writingId, moduleId: moduleId)
    }

    func mediaURL(for ref: DevotionalMediaReference, writingId: String, moduleId: String) -> URL? {
        media.getMediaURL(for: ref, devotionalId: writingId, moduleId: moduleId)
    }

    func saveImage(_ image: UIImage, id: String, writingId: String, moduleId: String) throws -> DevotionalMediaReference {
        try media.saveImage(image, id: id, devotionalId: writingId, moduleId: moduleId)
    }

    func saveAudio(from url: URL, id: String, writingId: String, moduleId: String) throws -> DevotionalMediaStorage.SavedAudio {
        try media.saveAudio(from: url, id: id, devotionalId: writingId, moduleId: moduleId)
    }

    private func requireOldStore() throws {
        if database.isClaimed(.devotional) {
            throw ModuleDatabase.PersonalWriteError.claimed(.devotional)
        }
    }

    // The old table keys writings by ID alone, across all modules.
    @concurrent nonisolated func writing(id: String, in moduleId: String) async throws -> DevotionalEntry? {
        try requireOldStore()
        let entry = try database.getDevotionalEntry(id: id)
        await afterRead()
        return entry
    }

    @concurrent nonisolated func held(spelled id: String) async throws -> DevotionalEntry? {
        try requireOldStore()
        // A link or a Mac chat can spell a UUID differently. As before, an
        // unreadable spelling doesn't prevent trying the next one.
        let entry = [id, id.uppercased(), id.lowercased()].lazy
            .compactMap { try? database.getDevotionalEntry(id: $0) }.first
        await afterRead()
        return entry
    }

    @concurrent nonisolated func storedSecond(id: String) async throws -> Int? {
        try requireOldStore()
        let second: Int? = try database.read {
            try Row.fetchOne($0, sql: ModuleDatabase.writingSecondStatement, arguments: [id])?[0]
        }
        await afterRead()
        return second
    }

    @concurrent nonisolated func titles() async throws -> [String: String] {
        try requireOldStore()
        let titles = try DevotionalStorage(database: database).getAllWritingTitles()
        await afterRead()
        return titles
    }

    @concurrent nonisolated func list(
        moduleId: String, sort: DevotionalSortOption
    ) async throws -> (writings: [Devotional], tags: [String], categories: [String]) {
        let start = DispatchTime.now().uptimeNanoseconds
        try requireOldStore()
        let storage = DevotionalStorage(database: database)
        let writings = try storage.getDevotionalsForList(moduleId: moduleId, sort: sort)
        let tags = try storage.getAllTags(moduleId: moduleId)
        let categories = try storage.getUsedCategories(moduleId: moduleId)
        let ms = Double(DispatchTime.now().uptimeNanoseconds - start) / 1_000_000
        Self.logger.notice("WRITING LIST store=legacy ms=\(ms, format: .fixed(precision: 2), privacy: .public)")
        await afterRead()
        return (writings, tags, categories)
    }

    @concurrent nonisolated func all(moduleId: String) async throws -> [DevotionalEntry] {
        try requireOldStore()
        // The raw reader has no ORDER BY. Match SQLite's ascending binary
        // order for export, including NULL dates before empty strings.
        let rows = try DevotionalStorage(database: database).getAllDevotionalEntries(moduleId: moduleId)
        let ordered = rows.sorted { lhs, rhs in
            switch (lhs.date, rhs.date) {
            case (nil, .some): return true
            case (.some, nil): return false
            case let (a?, b?) where !a.utf8.elementsEqual(b.utf8):
                return a.utf8.lexicographicallyPrecedes(b.utf8)
            default: return lhs.title.utf8.lexicographicallyPrecedes(rhs.title.utf8)
            }
        }
        await afterRead()
        return ordered
    }

    @concurrent nonisolated func usedCategories() async throws -> [String] {
        try requireOldStore()
        let categories = try DevotionalStorage(database: database).getUsedCategories()
        await afterRead()
        return categories
    }

    @concurrent nonisolated func ensureMyWriting() async throws {
        try requireOldStore()
        try await manager.ensureDefaultDevotionalsModule()
        await afterRead()
    }

    /// Saves a writing made here that no editor held (a new one, or a copy)
    /// and exports it. Returns the second it was stored as: after any copy
    /// stored and any deletion, as core dates a save. `publishing` false
    /// lets a batch publish once after all its saves.
    @discardableResult
    @concurrent nonisolated func saveNew(
        _ devotional: Devotional, moduleId: String, publishing: Bool = true
    ) async throws -> Int {
        try requireOldStore()
        try await beforeWrite()
        let saved = try database.saveNewDevotionalEntry(DevotionalEntry(from: devotional, moduleId: moduleId))
        if publishing { exportInBackground(moduleId) }
        return saved
    }

    /// Saves edits kept beside a newer version over the copy they were kept
    /// as (`ModuleDatabase.saveKeptCopyEntry`), and exports it. Nil, having
    /// written nothing, where that copy changed or went since.
    @concurrent nonisolated func saveKeptCopy(
        _ devotional: Devotional, moduleId: String, over second: Int, publishing: Bool = true
    ) async throws -> Int? {
        try requireOldStore()
        try await beforeWrite()
        let stored = try database.saveKeptCopyEntry(DevotionalEntry(from: devotional, moduleId: moduleId), over: second)
        if stored != nil, publishing { exportInBackground(moduleId) }
        return stored
    }

    /// Saves an edit of a writing an editor holds, over the copy stored at
    /// `base`, checked and written in one transaction
    /// (`ModuleDatabase.saveHeldDevotionalEntry`), and exports it when
    /// anything was written.
    @concurrent nonisolated func saveHeld(
        _ devotional: Devotional, moduleId: String, over base: Int?
    ) async throws -> ModuleDatabase.HeldWritingSave {
        try requireOldStore()
        try await beforeWrite()
        let outcome = try database.saveHeldDevotionalEntry(
            DevotionalEntry(from: devotional, moduleId: moduleId), over: base
        )
        switch outcome {
        case .saved, .putBack: exportInBackground(moduleId)
        case .newer, .notStored: break
        }
        return outcome
    }

    @concurrent nonisolated func delete(id: String, moduleId: String, copySavedAt: Int?) async throws {
        try requireOldStore()
        try await beforeWrite()
        try database.deleteDevotionalEntry(id: id, copySavedAt: copySavedAt)
        // Deletion has always waited for the export and reported its errors.
        try await Task.detached { try await manager.exportModule(id: moduleId) }.value
    }

    @concurrent nonisolated func publish(moduleId: String) async throws {
        try requireOldStore()
        try await beforeWrite()
        try await Task.detached { try await manager.exportModule(id: moduleId) }.value
    }

    @concurrent nonisolated func importStore(
        newWritingsInto moduleId: String, planned: [String: Data]? = nil
    ) async throws -> PhoneWritingImportStore {
        try requireOldStore()
        return try PhoneWritingImportStore(store: self, newWritingModuleID: moduleId, planned: planned)
    }

    @concurrent nonisolated func reset(moduleId: String) async throws {
        try requireOldStore()
        try await beforeWrite()
        try database.resetPersonalModule(moduleId: moduleId)
    }

    @concurrent nonisolated func conflicts(
        droppingSettled: Bool
    ) async throws -> (moduleId: String, conflicts: [DevotionalConflict])? {
        try requireOldStore()
        let list = try manager.oldWritingConflicts(droppingSettled: droppingSettled)
        await afterRead()
        return list
    }

    @concurrent nonisolated func resolve(
        _ conflict: DevotionalConflict, in moduleId: String, keeping choice: DevotionalConflictResolution
    ) async throws -> Bool {
        try requireOldStore()
        try await beforeWrite()
        return try manager.resolveOldWritingConflict(conflict, in: moduleId, keeping: choice)
    }

    /// A save returns its revision without waiting for publication. The
    /// export finishes even if the caller goes away.
    private func exportInBackground(_ moduleId: String) {
        let task = Task.detached {
            do {
                try await manager.exportModule(id: moduleId)
            } catch {
                print("[WritingStore] Background export failed: \(error)")
            }
        }
        didScheduleExport(task)
    }
}

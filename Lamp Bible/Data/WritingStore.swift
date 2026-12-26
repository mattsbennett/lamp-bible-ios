import Foundation
import GRDB
import LampCore
import LampModuleKit
import UIKit
import os

/// An actor alone can admit a delete while a held save awaits core. Keep
/// the turn until the whole operation (including a possible put-back) ends.
actor WritingChangeLine {
    private var busy = false
    private var waiting: [CheckedContinuation<Void, Never>] = []

    func run<T: Sendable>(
        onWait: @Sendable () -> Void = {}, _ operation: @Sendable () async throws -> T
    ) async rethrows -> T {
        if busy {
            await withCheckedContinuation {
                waiting.append($0)
                onWait()
            }
        }
        busy = true
        defer {
            if waiting.isEmpty { busy = false }
            else { waiting.removeFirst().resume() }
        }
        return try await operation()
    }
}

extension Sequence where Element == LampWritingPictureFault {
    /// Why the last pass kept this writing back, if it did.
    func fault(of writingId: String, in moduleId: String) -> LampWritingPictureFault? {
        first { LampExactID.same($0.id, writingId) && LampExactID.same($0.moduleID, WritingStore.libraryID(moduleId)) }
    }
}

struct WritingStore {
    let database: ModuleDatabase
    let manager: ModuleSyncManager
    var afterRead: @Sendable () async -> Void = {}

    var beforePutBack: @Sendable () async -> Void = {}
    var afterRefreshRead: @Sendable (Devotional?) async -> Void = { _ in }
    var waitingToDelete: @Sendable () -> Void = {}
    var beforeWrite: @Sendable () async throws -> Void = {}
    // Tests can join the detached exports before inspecting or removing their fixture.
    var didScheduleExport: @Sendable (Task<Void, Never>) -> Void = { _ in }

    static let shared = WritingStore(database: .shared, manager: .shared)

    // The picker logs WRITING OPEN after decoding the whole writing.
    static let logger = Logger(subsystem: "com.neus.Lamp-Bible", category: "WritingStore")

    private var media: DevotionalMediaStorage {
        DevotionalMediaStorage(writingDocuments: database.documentsURL)
    }

    func mediaFolder(writingId: String, moduleId: String) throws -> URL {
        guard usesLibrary else { return media.mediaDirectory(devotionalId: writingId, moduleId: moduleId) }
        guard let folder = LampPortableDevotionalMedia.folderURL(
            rootURL: library.rootURL, scope: .devotional, ownerID: writingId
        ) else { throw LampLibraryError.unsafeModuleIdentifier(writingId) }
        return folder
    }

    // The files' writers are given the write they are part of.
    func ensureMediaFolder(writingId: String, moduleId: String, in write: PersonalWriteDoor.Entry) throws {
        let folder = try mediaFolder(writingId: writingId, moduleId: moduleId)
        if !FileManager.default.fileExists(atPath: folder.path) {
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        }
    }

    func mediaURL(for ref: DevotionalMediaReference, writingId: String, moduleId: String) throws -> URL? {
        let folder = try mediaFolder(writingId: writingId, moduleId: moduleId)
        guard LampPortableDevotionalMedia.isSafePathComponent(writingId),
              LampPortableDevotionalMedia.isSafePathComponent(moduleId),
              LampPortableDevotionalMedia.isSafePathComponent(ref.filename) else {
            throw LampPortableDevotionalMedia.MetadataError.unsafeFilename(ref.filename)
        }
        let url = folder.appendingPathComponent(ref.filename)
        return FileManager.default.fileExists(atPath: url.path) ? url : nil
    }

    /// What a file of this writing goes without. Nil too before the library
    /// holds writing, and for an installed module's.
    @concurrent func pictureFault(writingId: String, moduleId: String) async throws -> LampWritingPictureFault? {
        guard usesLibrary else { return nil }
        return try await library.pictureFault(ofWriting: writingId, inModule: Self.libraryID(moduleId))
    }

    /// Whether a document left under a recovered writing's old ID follows it.
    /// In another folder than the library's, it isn't found.
    nonisolated var movesDocuments: Bool {
        database.phone.movesWritingFiles && database.readRoots.library != nil
    }

    /// Whether sync kept this writing's words here and the server hasn't got
    /// them since. It knows nothing of words saved after the last pass.
    @concurrent func isWaiting(writingId: String, moduleId: String) async -> Bool {
        guard usesLibrary else { return false }
        return (try? await library.isWritingWaiting(writingId, inModule: Self.libraryID(moduleId))) == true
    }

    func saveImage(
        _ image: UIImage, id: String, writingId: String, moduleId: String, in write: PersonalWriteDoor.Entry
    ) throws -> DevotionalMediaReference {
        try media.saveImage(image, id: id, into: mediaFolder(writingId: writingId, moduleId: moduleId))
    }

    func saveAudio(
        from url: URL, id: String, writingId: String, moduleId: String, in write: PersonalWriteDoor.Entry
    ) throws -> DevotionalMediaStorage.SavedAudio {
        try media.saveAudio(from: url, id: id, into: mediaFolder(writingId: writingId, moduleId: moduleId))
    }

    /// An editor can add a file before the claim and first save its reference
    /// afterwards. Keep the old file and never replace a library copy.
    /// A refused save still leaves these files available for the editor's
    /// retry or kept copy. The old ID may also be held by a newer revision.
    private func copyEarlierMedia(_ writing: LampDevotional, moduleId: String) throws {
        guard LampPortableDevotionalMedia.isSafePathComponent(moduleId) else {
            throw LampLibraryError.unsafeModuleIdentifier(moduleId)
        }
        let folder = try mediaFolder(writingId: writing.id, moduleId: moduleId)
        let old = media.mediaDirectory(devotionalId: writing.id, moduleId: moduleId)
        let files = FileManager.default
        guard database.mayCopyOldPictures, files.fileExists(atPath: old.path) else { return }
        // Its own files alone. A link or a list nothing can follow has no
        // file to bring, and must not stop the words being saved.
        let listed = LampPortableDevotionalMedia.usableFilenames(in: writing.mediaJSON)
        let linked = LampPortableDevotionalMedia.ownReferences(in: writing.content, devotionalID: writing.id)
        for name in listed + linked.map(\.filename) {
            let source = old.appendingPathComponent(name)
            let target = folder.appendingPathComponent(name)
            guard database.mayCopyOldPicture(source) else { continue }
            try PersonalConversion.copyMissingPicture(from: source, to: target)
        }
    }

    /// Keeping edits may bypass the held save when the newer copy is
    /// already known. Bring over the original's pictures before changing IDs.
    func sourceFolder(for draft: Devotional, moduleId: String, in write: PersonalWriteDoor.Entry) throws -> URL {
        let folder = try mediaFolder(writingId: draft.id, moduleId: moduleId)
        if usesLibrary {
            try copyEarlierMedia(Self.libraryWriting(draft, moduleId: moduleId, moduleName: moduleId), moduleId: moduleId)
        }
        return folder
    }

    private func prepared(_ draft: Devotional, moduleId: String, editor: Bool) async throws -> LampDevotional {
        var writing = Self.libraryWriting(draft, moduleId: moduleId, moduleName: moduleId)
        // Core keeps the stored media for nil (a Markdown import).
        if editor, writing.mediaJSON == nil { writing.mediaJSON = "[]" }
        try copyEarlierMedia(writing, moduleId: moduleId)
        let left = try await entriesToLeaveOut(of: draft, moduleId: moduleId)
        if !left.isEmpty { writing.mediaJSON = StoredJSON.string((draft.media ?? []).filter { !left.contains($0) }) }
        return writing
    }

    /// Entries reading made for a link whose file isn't here. Listed, one
    /// would hold the writing back even with the link taken out, so none is
    /// added. The file can still be on its way, or on the device that listed
    /// it, so one the stored list has goes only if the last pass found it
    /// nowhere. With no stored list to go by, every entry stays. Called in
    /// the save's own turn, and the save gives way to a copy newer than the
    /// one its editor had.
    private func entriesToLeaveOut(of draft: Devotional, moduleId: String) async throws -> [DevotionalMediaReference] {
        // A name no file can have is no reason to refuse the words.
        let made = (draft.media ?? []).filter {
            (try? mediaURL(for: $0, writingId: draft.id, moduleId: moduleId)) == nil && draft.isAddedForLink($0)
        }
        let module = Self.libraryID(moduleId)
        guard !made.isEmpty, let stored = try await library.heldWriting(id: draft.id),
              LampExactID.same(stored.moduleID, module),
              let entries = try? JSONSerialization.jsonObject(with: Data((stored.mediaJSON ?? "[]").utf8)) as? [[String: Any]]
        else { return [] }
        let listed = Set(entries.compactMap { $0["id"] as? String }.map(LampExactID.init))
        return made.filter {
            !listed.contains(LampExactID($0.id))
                || database.lostPictures.contains(.init(module: module, writing: draft.id, file: $0.filename))
        }
    }

    static func libraryID(_ moduleId: String) -> String {
        LampExactID.same(moduleId, WritingCollection.id) ? LampPersonalModule.writing.id : moduleId
    }

    static func searchModuleIDs(_ selection: Set<String>?) -> Set<String>? {
        selection.map { Set($0.map(libraryID)) }
    }

    static func libraryWriting(_ writing: Devotional, moduleId: String, moduleName: String) -> LampDevotional {
        let id = libraryID(moduleId)
        var row = DevotionalEntry(from: writing, moduleId: moduleId).writingFileRow(moduleID: id)
        // The old row encoder falls back to blocks for empty Markdown.
        // Neither an empty editor nor the sheet's blank paragraph is prose.
        if writing.markdownContent?.isEmpty != false,
           row.contentJSON == "[]" || LampPortableDevotionalMedia.plainMarkdown(from: row.contentJSON) == "" {
            row.contentJSON = ""
        }
        if let field = row.footnotesJSON,
           let list = try? JSONDecoder().decode([DevotionalFootnote].self, from: Data(field.utf8)) {
            // The library reads a list as its words alone. As definitions it
            // keeps their labels, which say whether the body repeats them.
            row.footnotesJSON = MarkdownDevotionalConverter.footnotesToMarkdown(list).flatMap { StoredJSON.string($0) }
        }
        if row.footnotesRepeatBody { row.footnotesJSON = nil }
        return LampPersonalWritingFile.writing(from: row, moduleName: moduleName, moduleID: id)
    }

    static func entry(_ writing: LampDevotional, forList: Bool = false) throws -> DevotionalEntry {
        let id = LampExactID.same(writing.moduleID, LampPersonalModule.writing.id)
            ? WritingCollection.id : writing.moduleID
        var row = try LampPersonalWritingFile.row(for: writing, moduleID: id)
        // The exporter supplies today's date for absent timestamps. Reading
        // an installed writing must keep an unknown revision sorted last.
        if writing.lastModified == nil { row.lastModified = nil }
        if writing.created == nil { row.created = 0 }
        // Core wraps plain Markdown in one paragraph for the portable file.
        row.contentJSON = LampPortableDevotionalMedia.plainMarkdown(from: row.contentJSON) ?? row.contentJSON
        // A list never displays footnotes or indexes its rows.
        if forList { return DevotionalEntry(row: row, forList: true) }
        return DevotionalEntry(row: row)
    }

    var usesLibrary: Bool { database.isClaimed(.devotional) }
    private var library: LampLibrary { database.phone.library }

    @concurrent nonisolated func modules() async throws -> [Module] {
        try database.registry.getAllModules(type: .devotional)
    }

    @concurrent nonisolated func canEdit(moduleId: String) async throws -> Bool {
        try await editorAccess(moduleId: moduleId).editable
    }

    /// Remember the name with the access check. It may already be gone by
    /// the time the editor needs to say where a recovered draft went.
    @concurrent nonisolated func editorAccess(moduleId: String) async throws -> (editable: Bool, name: String?) {
        let result: (Bool, String?)
        if usesLibrary {
            if LampExactID.same(moduleId, WritingCollection.id) {
                result = (true, LampPersonalModule.writing.name)
            } else {
                let module = try await library.editableModule(id: moduleId)
                result = (module?.kind == .devotional, module?.name)
            }
        } else {
            let module = try database.registry.getModule(id: moduleId)
            result = (module?.isEditable ?? false, module?.name)
        }
        await afterRead()
        return result
    }

    // An installed file can linger after adoption. Never open that copy
    // (even when the held collection no longer contains this writing).
    @concurrent nonisolated func writing(id: String, in moduleId: String) async throws -> DevotionalEntry? {
        let entry: DevotionalEntry?
        if usesLibrary {
            let key = Self.libraryID(moduleId)
            let writing: LampDevotional?
            if try await library.editableModule(id: key)?.kind == .devotional {
                writing = try await library.heldWriting(id: id)
            } else {
                writing = try await library.devotional(moduleID: key, id: id)
            }
            entry = try writing.flatMap { LampExactID.same($0.moduleID, key) ? try Self.entry($0) : nil }
        } else {
            // The old table keys writings by ID alone, across all modules.
            entry = try database.getDevotionalEntry(id: id)
        }
        await afterRead()
        return entry
    }

    // A link or a Mac chat can spell a UUID differently.
    @concurrent nonisolated func heldWriting(spelled id: String) async throws -> LampDevotional? {
        guard usesLibrary else { return nil }
        for spelling in [id, id.uppercased(), id.lowercased()] {
            if let writing = try await library.heldWriting(id: spelling) { return writing }
        }
        return nil
    }

    @concurrent nonisolated func held(spelled id: String) async throws -> DevotionalEntry? {
        let entry: DevotionalEntry?
        if usesLibrary {
            entry = try await heldWriting(spelled: id).map { try Self.entry($0) }
        } else {
            entry = [id, id.uppercased(), id.lowercased()].lazy
                .compactMap { try? database.getDevotionalEntry(id: $0) }.first
        }
        await afterRead()
        return entry
    }

    @concurrent nonisolated func storedSecond(id: String) async throws -> Int? {
        let second: Int?
        if usesLibrary {
            second = try await library.heldWritingSavedAt(id: id).map { Int($0.timeIntervalSince1970) }
        } else {
            second = try database.read {
                try Row.fetchOne($0, sql: ModuleDatabase.writingSecondStatement, arguments: [id])?[0]
            }
        }
        await afterRead()
        return second
    }

    private func libraryRows(moduleId: String? = nil, includingInstalled: Bool = false) async throws -> [LampDevotional] {
        let editable = Set(try await library.editableModules(kind: .devotional).map { LampExactID($0.id) })
        var ids: Set<LampExactID>
        if let moduleId {
            ids = [LampExactID(Self.libraryID(moduleId))]
        } else {
            ids = editable
            ids.insert(LampExactID(LampPersonalModule.writing.id))
            if includingInstalled {
                for module in try await library.installedModules() where module.kind == .devotional {
                    ids.insert(LampExactID(module.id))
                }
            }
        }
        return try await library.devotionals(moduleIDs: Set(ids.map(\.string)), preferringEditable: editable)
            .filter { ids.contains(LampExactID($0.moduleID)) }
    }

    enum Titles: Equatable {
        case legacy([String: String])
        case held([LampExactID: String])

        init(heldRows: [(id: String, title: String)]) {
            self = .held(Dictionary(heldRows.map { (LampExactID($0.id), $0.title) },
                                    uniquingKeysWith: { first, _ in first }))
        }

        subscript(id: String) -> String? {
            switch self {
            case .legacy(let titles): return titles[id.uppercased()]
            case .held(let titles):
                if let title = titles[LampExactID(id)] { return title }
                // Decks written on another platform can spell UUIDs in capitals.
                guard let uuid = UUID(uuidString: id) else { return nil }
                return titles[LampExactID(uuid.uuidString)] ?? titles[LampExactID(uuid.uuidString.lowercased())]
            }
        }
    }

    @concurrent nonisolated func titles() async throws -> Titles {
        let titles: Titles
        if usesLibrary {
            let rows = try await library.heldWritingTitles()
            titles = Titles(heldRows: rows)
        } else {
            titles = .legacy(try DevotionalStorage(database: database).getAllWritingTitles())
        }
        await afterRead()
        return titles
    }

    /// The dates for Continue, across editable modules without reading the bodies.
    @concurrent nonisolated func modificationDates() async throws -> [(id: String, modified: Date)] {
        let dates: [(id: String, modified: Date)]
        if usesLibrary {
            dates = try await library.heldWritingModificationDates()
        } else {
            dates = try database.read { db in
                try Row.fetchAll(db, sql: """
                    SELECT id, last_modified FROM devotional_entries
                    WHERE module_id = ? OR module_id IN (SELECT id FROM modules WHERE is_editable = 1)
                    """, arguments: [WritingCollection.id]).map { row in
                        let second: Int64 = row["last_modified"] ?? 0
                        return (row["id"], Date(timeIntervalSince1970: Double(second)))
                    }
            }
        }
        await afterRead()
        return dates
    }

    // Match DevotionalStorage's SQL. Only the two title sorts use the
    // localized collation. Date ties and export use SQLite BINARY.
    private static func precedes(_ lhs: DevotionalEntry, _ rhs: DevotionalEntry, sort: DevotionalSortOption) -> Bool {
        switch sort {
        case .titleAZ: return lhs.title.localizedCaseInsensitiveCompare(rhs.title) == .orderedAscending
        case .titleZA: return lhs.title.localizedCaseInsensitiveCompare(rhs.title) == .orderedDescending
        case .lastModified: return (lhs.lastModified ?? .min) > (rhs.lastModified ?? .min)
        case .dateNewest:
            let a = (lhs.date ?? "").utf8, b = (rhs.date ?? "").utf8
            if !a.elementsEqual(b) { return b.lexicographicallyPrecedes(a) }
        case .dateOldest:
            switch (lhs.date, rhs.date) {
            case (nil, .some): return true
            case (.some, nil): return false
            case let (a?, b?) where !a.utf8.elementsEqual(b.utf8):
                return a.utf8.lexicographicallyPrecedes(b.utf8)
            default: break
            }
        }
        return lhs.title.utf8.lexicographicallyPrecedes(rhs.title.utf8)
    }

    @concurrent nonisolated func list(
        moduleId: String, sort: DevotionalSortOption
    ) async throws -> (writings: [Devotional], tags: [String], categories: [String]) {
        let start = DispatchTime.now().uptimeNanoseconds
        let claimed = usesLibrary
        let writings: [Devotional], tags: [String], categories: [String]
        if claimed {
            let rows = try await libraryRows(moduleId: moduleId).map { try Self.entry($0, forList: true) }
            writings = rows.sorted { Self.precedes($0, $1, sort: sort) }.compactMap { $0.toListDevotional() }
            tags = Set(rows.flatMap(\.tagsArray)).sorted()
            categories = LampWritingCategory.kindsHeld(rows.map(\.category))
        } else {
            let storage = DevotionalStorage(database: database)
            writings = try storage.getDevotionalsForList(moduleId: moduleId, sort: sort)
            tags = try storage.getAllTags(moduleId: moduleId)
            categories = try storage.getUsedCategories(moduleId: moduleId)
        }
        let ms = Double(DispatchTime.now().uptimeNanoseconds - start) / 1_000_000
        Self.logger.notice("WRITING LIST store=\(claimed ? "library" : "legacy", privacy: .public) ms=\(ms, format: .fixed(precision: 2), privacy: .public)")
        await afterRead()
        return (writings, tags, categories)
    }

    @concurrent nonisolated func all(moduleId: String) async throws -> [DevotionalEntry] {
        let rows: [DevotionalEntry]
        if usesLibrary {
            rows = try await libraryRows(moduleId: moduleId).map { try Self.entry($0) }
        } else {
            rows = try DevotionalStorage(database: database).getAllDevotionalEntries(moduleId: moduleId)
        }
        let ordered = rows.sorted { Self.precedes($0, $1, sort: .dateOldest) }
        await afterRead()
        return ordered
    }

    /// One module's writings, with a hold on their files taken before the
    /// rows were read, for an export that goes on to copy them.
    @concurrent nonisolated func allHeld(moduleId: String) async throws -> (rows: [DevotionalEntry], files: OpenFiles.Hold) {
        var ids: Set<String> = []
        while true {
            let files = OpenFiles.Hold(writings: ids)
            let rows = try await all(moduleId: moduleId)
            let read = Set(rows.map(\.id))
            if read.isSubset(of: ids) { return (rows, files) }
            ids.formUnion(read)
        }
    }

    @concurrent nonisolated func usedCategories() async throws -> [String] {
        let categories: [String]
        if usesLibrary {
            categories = try await LampWritingCategory.kindsHeld(libraryRows(includingInstalled: true).map(\.category))
        } else {
            categories = try DevotionalStorage(database: database).getUsedCategories()
        }
        await afterRead()
        return categories
    }

    @concurrent nonisolated func ensureMyWriting(since count: Int) async throws {
        if !usesLibrary {
            try await database.personalWrites.write(since: count) { try await manager.ensureDefaultDevotionalsModule() }
        }
        await afterRead()
    }

    // A claim can commit after this choice but before the old write.
    // Only the old transaction's ownership refusal retries on the library.
    // It goes through the door before joining `writingChanges`.
    private func write<T>(
        since count: Int, legacy: () async throws -> T, claimed: () async throws -> T
    ) async throws -> T {
        let write = try await database.personalWrites.entry(since: count)
        defer { write.end() }
        let inLibrary = usesLibrary
        try await beforeWrite()
        if !inLibrary {
            do { return try await legacy() }
            catch ModuleDatabase.PersonalWriteError.claimed(.devotional) {}
        }
        return try await claimed()
    }

    private static func revision(_ second: Int) -> Date {
        Date(timeIntervalSince1970: TimeInterval(second))
    }

    private static func second(_ writing: LampDevotional) -> Int {
        // Core always stamps a successful save.
        Int(writing.lastModified!.timeIntervalSince1970)
    }

    /// A new writing or an import. A batch publishes once after its last save.
    @discardableResult
    @concurrent nonisolated func saveNew(
        _ devotional: Devotional, moduleId: String, publishing: Bool = true, since count: Int
    ) async throws -> Int {
        try await write(since: count) {
            let saved = try database.saveNewDevotionalEntry(DevotionalEntry(from: devotional, moduleId: moduleId))
            if publishing { exportInBackground(moduleId) }
            return saved
        } claimed: {
            let saved = try await database.writingChanges.run {
                let writing = try await prepared(devotional, moduleId: moduleId, editor: false)
                return try await library.savePersonalDevotional(writing)
            }
            if publishing { await manager.scheduleLibraryPass() }
            return Self.second(saved)
        }
    }

    /// A kept copy that changed or went away is left alone.
    @concurrent nonisolated func saveKeptCopy(
        _ devotional: Devotional, moduleId: String, over second: Int, publishing: Bool = true, since count: Int
    ) async throws -> Int? {
        try await write(since: count) {
            let stored = try database.saveKeptCopyEntry(DevotionalEntry(from: devotional, moduleId: moduleId), over: second)
            if stored != nil, publishing { exportInBackground(moduleId) }
            return stored
        } claimed: {
            let result = try await database.writingChanges.run {
                let writing = try await prepared(devotional, moduleId: moduleId, editor: true)
                return try await library.savePersonalDevotional(writing, overCopySavedAt: Self.revision(second))
            }
            guard case .saved(let saved) = result else { return nil }
            if publishing { await manager.scheduleLibraryPass() }
            return Self.second(saved)
        }
    }

    @concurrent nonisolated func saveHeld(
        _ devotional: Devotional, moduleId: String, over base: Int?, openedAfter deletions: Int, since count: Int
    ) async throws -> ModuleDatabase.HeldWritingSave {
        try await write(since: count) {
            let result = try database.saveHeldDevotionalEntry(DevotionalEntry(from: devotional, moduleId: moduleId), over: base)
            switch result {
            case .saved, .putBack: exportInBackground(moduleId)
            case .newer, .notStored: break
            }
            return result
        } claimed: {
            let result = try await database.writingChanges.run {
                try await saveLibraryEdit(devotional, moduleId: moduleId, over: base, openedAfter: deletions)
            }
            switch result {
            case .saved, .putBack: await manager.scheduleLibraryPass()
            case .newer, .notStored: break
            }
            return result
        }
    }

    private func moduleWasDeletedHere(_ moduleId: String, after deletions: Int) -> Bool {
        database.personalWrites.wasDeleted(writingModule: Self.libraryID(moduleId), after: deletions)
    }

    /// `base` is for one deleted before the library held writing, which only
    /// the old store's note knows of.
    private func writingWasDeletedHere(_ id: String, over base: Int?, after deletions: Int) -> Bool {
        database.personalWrites.wasDeleted(writing: id, after: deletions) || database.wasDeletedHere(id, over: base ?? 0)
    }

    private func saveLibraryEdit(
        _ draft: Devotional, moduleId: String, over base: Int?, openedAfter deletions: Int
    ) async throws -> ModuleDatabase.HeldWritingSave {
        let writing = try await prepared(draft, moduleId: moduleId, editor: true)
        let revision = Self.revision(base ?? 0)
        switch try await library.savePersonalDevotional(writing, overCopySavedAt: revision) {
        case .saved(let saved): return .saved(Self.second(saved))
        case .newer: return .newer
        case .notStored:
            // A module made again under its ID is another module.
            guard !moduleWasDeletedHere(moduleId, after: deletions),
                  !writingWasDeletedHere(writing.id, over: base, after: deletions) else { return .notStored }
            await beforePutBack()
            guard let saved = try await library.savePersonalDevotional(writing, ifNotNewerThan: revision)
            else { return .newer }
            return .putBack(Self.second(saved))
        }
    }

    /// Puts back a writing whose row has gone, for a document the person saved
    /// beside it. Core says whether it may come back: never one deleted here,
    /// nor one whose module was, even if a module has its ID again. One deleted
    /// here before the library held writing, only this device's own notes know.
    @concurrent nonisolated func putBack(
        _ draft: Devotional, moduleId: String, over base: Int?, openedAfter deletions: Int, since count: Int,
        stopped: @MainActor @Sendable (StopReason) async -> Void = { _ in }
    ) async throws -> ModuleDatabase.HeldWritingSave {
        let write = try await database.personalWrites.entry(since: count)
        defer { write.end() }
        let result: ModuleDatabase.HeldWritingSave = try await database.writingChanges.run {
            let owner = Self.libraryID(moduleId)
            guard !moduleWasDeletedHere(moduleId, after: deletions) else {
                try await noteDeletedHere(draft, moduleId: moduleId)
                await stopped(.moduleDeleted)
                throw LampLibraryError.moduleNotFound(owner)
            }
            guard !writingWasDeletedHere(draft.id, over: base, after: deletions) else {
                try await noteDeletedHere(draft, moduleId: moduleId)
                return .notStored
            }
            let writing = try await prepared(draft, moduleId: moduleId, editor: true)
            await beforePutBack()
            switch try await library.putBackWriting(writing, heldAt: Self.revision(base ?? 0)) {
            case .saved(let saved): return .putBack(Self.second(saved))
            case .newer: return .newer
            case .deletedHere: return .notStored
            }
        }
        if case .putBack = result { await manager.scheduleLibraryPass() }
        return result
    }

    /// Tells core what it can't know from the ledger it was given: a writing
    /// with no row was deleted on this device. It then answers for the next
    /// save itself, and stops keeping the files. Asked to delete a copy that
    /// can't be the stored one, it deletes nothing if there is a row after all.
    private func noteDeletedHere(_ draft: Devotional, moduleId: String) async throws {
        var none = draft
        none.meta.title = UUID().uuidString
        _ = try await library.deleteImportedWriting(
            id: draft.id, expecting: Self.libraryWriting(none, moduleId: moduleId, moduleName: moduleId)
        )
    }

    enum StopReason: Sendable { case readOnly, moduleDeleted, writingDeleted }

    /// Only the loss of the draft's own editable module permits a rescue.
    /// A stale editor must never turn a local removal into a new writing.
    @concurrent nonisolated func recover(
        _ draft: Devotional, moduleId: String, over base: Int?, openedAfter deletions: Int, since count: Int,
        after error: Error, stopped: @MainActor @Sendable (StopReason) async -> Void = { _ in },
        reserving reserve: @Sendable (String) async -> Bool
    ) async throws -> LampWritingRecovery? {
        let missing = Self.libraryID(moduleId)
        guard usesLibrary, !LampExactID.same(missing, LampPersonalModule.writing.id) else { throw error }
        let empty: Bool
        switch error {
        case LampLibraryError.moduleNotFound(let id) where LampExactID.same(id, missing):
            empty = false
        case LampLibraryError.invalidPersonalContent:
            // Core validates content before looking up the owner. An empty
            // draft can be discarded only if it really lost its module.
            guard !LampLibrary.hasAuthoredContent(Self.libraryWriting(draft, moduleId: moduleId, moduleName: moduleId))
            else { throw error }
            empty = true
        default: throw error
        }
        let write = try await database.personalWrites.entry(since: count)
        defer { write.end() }
        let result: LampWritingRecovery? = try await database.writingChanges.run {
            guard try await library.editableModule(id: missing) == nil else { throw error }
            if try await library.installedModules().contains(where: { LampExactID.same($0.id, missing) }) {
                await stopped(.readOnly)
                throw error
            }
            guard !moduleWasDeletedHere(moduleId, after: deletions) else {
                await stopped(.moduleDeleted)
                throw error
            }
            guard !writingWasDeletedHere(draft.id, over: base, after: deletions) else {
                await stopped(.writingDeleted)
                throw error
            }
            if empty {
                guard base == nil else { throw error }
                return nil
            }
            let writing = try await prepared(draft, moduleId: moduleId, editor: true)
            await beforePutBack()
            if let recovered = try await library.recoverWriting(
                writing, savedAt: base.map(Self.revision), reserving: reserve, inUse: { OpenFiles.writings }
            ) { return recovered }
            // Nothing to keep, or core knows of a deletion here that this
            // launch doesn't. Words aren't dropped without saying so.
            guard LampLibrary.hasAuthoredContent(writing) else { return nil }
            await stopped(.writingDeleted)
            throw error
        }
        if result != nil { await manager.scheduleLibraryPass() }
        return result
    }

    @concurrent nonisolated func delete(id: String, moduleId: String, copySavedAt: Int?, since count: Int) async throws {
        try await write(since: count) {
            try database.deleteDevotionalEntry(id: id, copySavedAt: copySavedAt)
            try await exportLegacy(moduleId)
        } claimed: {
            try await deleteFromLibrary(id: id, moduleId: moduleId)
        }
    }

    private func deleteFromLibrary(id: String, moduleId: String) async throws {
        let deleted = try await database.writingChanges.run(onWait: waitingToDelete) {
            let owner = Self.libraryID(moduleId)
            let removed: Date?
            do {
                if LampExactID.same(owner, LampPersonalModule.writing.id) {
                    removed = try await library.deletePersonalDevotional(id: id)
                } else {
                    removed = try await library.deleteEditableModuleWriting(moduleID: owner, id: id)
                }
            } catch let error as LampLibraryError {
                // Another device's deletion came first. Core refuses this one
                // and still notes it: it's the person's last word.
                if (try? await library.heldWritingSavedAt(id: id)) == nil { database.personalWrites.deleted(writing: id) }
                throw error
            }
            database.personalWrites.deleted(writing: id)
            return removed != nil
        }
        if deleted { await manager.scheduleLibraryPass() }
    }

    @concurrent nonisolated func createModule(_ module: Module, since count: Int) async throws -> String {
        guard module.type == .devotional else { throw ModuleSyncError.moduleNotEditable(module.id) }
        return try await write(since: count) {
            try await database.insertModule(module)
            return module.id
        } claimed: {
            try await database.creatingPersonalModule(kind: .devotional) {
                try await library.createEditableModule(
                    kind: .devotional, name: module.name, description: module.description,
                    author: module.author, version: module.version
                )
            }
        }
    }

    @concurrent nonisolated func updateModule(_ module: Module, since count: Int) async throws {
        guard module.type == .devotional else { throw ModuleSyncError.moduleNotEditable(module.id) }
        try await write(since: count) {
            try database.saveModule(module)
        } claimed: {
            guard try await library.editableModule(id: module.id)?.kind == .devotional else {
                throw ModuleSyncError.moduleNotEditable(module.id)
            }
            try await library.updateEditableModule(
                id: module.id, name: module.name, description: module.description,
                author: module.author, version: module.version
            )
            await database.refreshWritingList()
        }
    }

    @concurrent nonisolated func publish(moduleId: String) async throws {
        let inLibrary = usesLibrary
        try await beforeWrite()
        if inLibrary { await manager.scheduleLibraryPass() } else { try await exportLegacy(moduleId) }
    }

    @concurrent nonisolated func importStore(
        newWritingsInto moduleId: String, planned: [String: Data]? = nil, since count: Int
    ) async throws -> ImportStore {
        let old = usesLibrary ? nil : try PhoneWritingImportStore(
            store: self, newWritingModuleID: moduleId, planned: planned
        )
        return ImportStore(store: self, legacy: old, destination: moduleId, since: count)
    }

    /// A plan or an apply owns one adapter. Core calls it serially. A
    /// conversion between two files can only move the import to the library.
    final class ImportStore: LampWritingImportStore {
        private let store: WritingStore
        let legacy: PhoneWritingImportStore?
        private let claimed: any LampWritingImportStore
        private var changedLibrary = false
        /// What this device had ended before the plan was read. Each write is
        /// one of its own, so a long import doesn't outlast a wipe's patience.
        private let since: Int
        // A picture goes in before the writing it's for, whose ID can be one
        // deleted before.
        private var files: [LampExactID: OpenFiles.Hold] = [:]

        fileprivate init(store: WritingStore, legacy: PhoneWritingImportStore?, destination: String, since: Int) {
            self.store = store
            self.since = since
            self.legacy = legacy
            claimed = store.library.writingImportStore(
                newWritingsInto: WritingStore.libraryID(destination), supportingDecks: false
            )
        }

        private var active: any LampWritingImportStore {
            if let legacy, !store.usesLibrary { return legacy }
            return claimed
        }

        var seen: [String: Data] { legacy?.seen ?? [:] }

        func publishChanges() async {
            files = [:]
            let modules = legacy?.touchedModuleIDs ?? []
            if changedLibrary || (store.usesLibrary && !modules.isEmpty) {
                await store.manager.scheduleLibraryPass()
                return
            }
            for id in modules.sorted() {
                do { try await store.publish(moduleId: id) }
                catch { print("[WritingImport] Export of \(id) failed: \(error)") }
            }
        }

        @concurrent nonisolated func importableWritings() async throws -> [LampDevotional] {
            do { return try await active.importableWritings() }
            catch ModuleDatabase.PersonalWriteError.claimed(.devotional) {
                return try await claimed.importableWritings()
            }
        }

        @concurrent nonisolated func writingDeletion(id: String) async throws -> LampPersonalDeletionLedger.Entry? {
            try await active.writingDeletion(id: id)
        }

        @concurrent nonisolated func writingRefusal(id: String) async throws -> String? {
            if let legacy, !store.usesLibrary {
                do { return try legacy.writingRefusal(id: id) }
                catch ModuleDatabase.PersonalWriteError.claimed(.devotional) {}
            }
            guard let refusal = try await claimed.writingRefusal(id: id) else { return nil }
            // A folder collision need not be an exact installed ID. Only
            // name a writing when we can identify that writing itself.
            for module in try await store.library.installedModules() where module.kind == .devotional {
                if let row = try await store.library.devotional(moduleID: module.id, id: id),
                   LampExactID.same(row.moduleID, module.id), LampExactID.same(row.id, id) {
                    return PhoneWritingImportStore.refusal(title: row.title)
                }
            }
            return refusal
        }

        @concurrent nonisolated func saveImportedWriting(
            _ writing: LampDevotional, expecting current: LampDevotional?
        ) async throws -> LampDevotional? {
            let write = try await store.database.personalWrites.entry(since: since)
            defer { write.end() }
            if let legacy, !store.usesLibrary {
                do { return try legacy.saveImportedWriting(writing, expecting: current) }
                catch ModuleDatabase.PersonalWriteError.claimed(.devotional) {}
            }
            if try legacy?.movePendingMedia(writingID: writing.id) == false { return nil }
            let saved = try await claimed.saveImportedWriting(writing, expecting: current)
            if saved != nil { changedLibrary = true }
            return saved
        }

        func recordWritingsPresent(_ ids: [String]) async throws {
            let write = try await store.database.personalWrites.entry(since: since)
            defer { write.end() }
            try await active.recordWritingsPresent(ids)
        }

        @concurrent nonisolated func deleteImportedWriting(id: String, expecting current: LampDevotional) async throws -> Bool {
            let write = try await store.database.personalWrites.entry(since: since)
            defer { write.end() }
            if let legacy, !store.usesLibrary {
                do { return try legacy.deleteImportedWriting(id: id, expecting: current) }
                catch ModuleDatabase.PersonalWriteError.claimed(.devotional) {}
            }
            let deleted = try await store.database.writingChanges.run {
                guard try await self.claimed.deleteImportedWriting(id: id, expecting: current) else { return false }
                self.store.database.personalWrites.deleted(writing: id)
                return true
            }
            if deleted { changedLibrary = true }
            return deleted
        }

        @concurrent nonisolated func storeImportedMedia(from url: URL, writingID: String) async throws -> String {
            let write = try await store.database.personalWrites.entry(since: since)
            defer { write.end() }
            if files[LampExactID(writingID)] == nil { files[LampExactID(writingID)] = .init(writing: writingID) }
            return try await active.storeImportedMedia(from: url, writingID: writingID)
        }

        @concurrent nonisolated func removeImportedMedia(writingID: String, filename: String) async throws {
            let write = await store.database.personalWrites.takingBack()
            defer { write?.end() }
            if try legacy?.removePendingMedia(writingID: writingID, filename: filename) == true { return }
            try await active.removeImportedMedia(writingID: writingID, filename: filename)
        }

        var supportsDecks: Bool { active.supportsDecks }
        func importableDecks() async throws -> [LampPresentationDeck] { try await active.importableDecks() }
        func saveImportedDeck(
            _ deck: LampPresentationDeck, assets: [String: URL], expecting current: LampPresentationDeck?
        ) async throws -> Bool {
            try await active.saveImportedDeck(deck, assets: assets, expecting: current)
        }
        func deleteImportedDeck(id: String, expecting current: LampPresentationDeck) async throws -> Bool {
            try await active.deleteImportedDeck(id: id, expecting: current)
        }
    }

    @concurrent nonisolated func reset(moduleId: String, since count: Int) async throws {
        try await write(since: count) {
            try database.resetPersonalModule(moduleId: moduleId)
        } claimed: {
            let owner = Self.libraryID(moduleId)
            guard try await canEdit(moduleId: moduleId) else { throw ModuleSyncError.moduleNotEditable(moduleId) }
            for row in try await libraryRows(moduleId: moduleId) where LampExactID.same(row.moduleID, owner) {
                try await deleteFromLibrary(id: row.id, moduleId: moduleId)
            }
        }
    }

    /// Settled conflicts are dropped as the list is read, but never waited
    /// for: a file being taken in can be waiting for the list.
    @concurrent nonisolated func conflicts(
        droppingSettled asked: Bool, since count: Int
    ) async throws -> (moduleId: String, conflicts: [DevotionalConflict])? {
        let sweep = asked ? database.personalWrites.sweep(since: count) : nil
        defer { sweep?.end() }
        let droppingSettled = sweep != nil
        let list: (moduleId: String, conflicts: [DevotionalConflict])?
        do {
            list = usesLibrary
                ? try await libraryConflicts(droppingSettled: droppingSettled)
                : try manager.oldWritingConflicts(droppingSettled: droppingSettled)
        } catch ModuleDatabase.PersonalWriteError.claimed(.devotional) {
            list = try await libraryConflicts(droppingSettled: droppingSettled)
        }
        await afterRead()
        return list
    }

    private func libraryConflicts(droppingSettled: Bool) async throws -> (String, [DevotionalConflict])? {
        if droppingSettled { try await library.sweepStaleSyncConflicts(kind: .devotional) }
        var groups: [LampExactID: [DevotionalConflict]] = [:]
        for (conflict, copies) in try await library.pendingSyncConflictPairs(kind: .devotional) {
            guard case let .devotional(local, other) = copies else { continue }
            let entry = try Self.entry(local)
            guard let here = entry.toDevotional(), let there = try Self.entry(other).toDevotional() else {
                throw LampLibraryError.invalidPersonalContent("Lamp couldn’t read both copies of this writing.")
            }
            groups[LampExactID(entry.moduleId), default: []].append(DevotionalConflict(
                id: local.id, localEntry: here, cloudEntry: there, libraryID: conflict.id, libraryCopies: copies
            ))
        }
        guard let first = groups.keys.min(), let list = groups[first] else { return nil }
        return (first.string, list.sorted { LampExactID($0.id) < LampExactID($1.id) })
    }

    /// A sheet opened before conversion has no library snapshot. Let the
    /// manager reload it instead of guessing which pair the reader saw.
    @concurrent nonisolated func resolve(
        _ conflict: DevotionalConflict, in moduleId: String, keeping choice: DevotionalConflictResolution,
        lastShown: Bool = true, since count: Int
    ) async throws -> Bool {
        try await write(since: count) {
            try manager.resolveOldWritingConflict(conflict, in: moduleId, keeping: choice)
        } claimed: {
            let owner = Self.libraryID(moduleId)
            guard let id = conflict.libraryID, let copies = conflict.libraryCopies,
                  case let .devotional(local, other) = copies,
                  LampExactID.same(local.moduleID, owner) else { return false }
            switch choice {
            case .keepLocal, .keepCloud:
                guard try await library.resolveWritingConflict(
                    id: id, matching: copies, keeping: choice == .keepLocal ? .thisDevice : .otherDevice
                ) != nil else { return false }
            case .keepBoth:
                guard try await library.resolveWritingConflictKeepingBoth(
                    id: id, matching: copies, otherTitled: "[From other device] \(other.title)"
                ) != nil else { return false }
            case .dismiss:
                guard try await library.discardSyncConflict(id: id, matching: copies) else { return false }
            }
            do {
                return try await hasPendingWriting(library, owner) == false
            } catch {
                // The write committed. If the new list cannot be read,
                // use the sheet's remaining count just for scheduling.
                // The manager still reloads and reports any read error.
                print("[DevotionalSync] Couldn’t check remaining conflicts: \(error)")
                return lastShown
            }
        }
    }

    var hasPendingWriting: @Sendable (LampLibrary, String) async throws -> Bool = { library, owner in
        for pair in try await library.pendingSyncConflictPairs(kind: .devotional) {
            if case let .devotional(held, _) = pair.copies,
               LampExactID.same(held.moduleID, owner) { return true }
        }
        return false
    }

    // When only the export meets the claim, retry publication, never
    // the edit or deletion that already committed in the old store.
    private func exportLegacy(_ moduleId: String) async throws {
        do { try await Task.detached { try await manager.exportModule(id: moduleId) }.value }
        catch ModuleDatabase.PersonalWriteError.claimed(.devotional) {
            await manager.scheduleLibraryPass()
        }
    }

    /// A save returns its revision without waiting for publication. The
    /// export finishes even if the caller goes away.
    private func exportInBackground(_ moduleId: String) {
        let task = Task.detached {
            do {
                try await exportLegacy(moduleId)
            } catch {
                print("[WritingStore] Background export failed: \(error)")
            }
        }
        didScheduleExport(task)
    }
}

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

/// Writing in the library. Until it has moved there, what only decorates a
/// screen shows nothing, and everything else throws `KindNotReady`, so no
/// editor opens on a writing that can't be saved. Nothing here asks the old
/// store.
struct WritingStore {
    let database: ModuleDatabase
    let manager: ModuleSyncManager
    var afterRead: @Sendable () async -> Void = {}

    var beforePutBack: @Sendable () async -> Void = {}
    var afterRefreshRead: @Sendable (Devotional?) async -> Void = { _ in }
    var waitingToDelete: @Sendable () -> Void = {}
    var beforeWrite: @Sendable () async throws -> Void = {}

    static let shared = WritingStore(database: .shared, manager: .shared)

    // The picker logs WRITING OPEN after decoding the whole writing.
    static let logger = Logger(subsystem: "com.neus.Lamp-Bible", category: "WritingStore")

    private var media: DevotionalMediaStorage {
        DevotionalMediaStorage(writingDocuments: database.documentsURL)
    }

    /// Every call to the library comes this way, so none reaches one that
    /// writing hasn't moved to.
    private var library: LampLibrary {
        get throws {
            try database.requireClaimed(.devotional)
            return database.phone.library
        }
    }

    /// The way in for a save that can wait, a document's beside a writing too.
    /// Words typed stay with whoever asked, as nothing has been written.
    func enter(since count: Int) async throws -> PersonalWriteDoor.Entry {
        try database.requireClaimed(.devotional)
        return try await database.personalWrites.entry(since: count)
    }

    func mediaFolder(writingId: String, moduleId: String) throws -> URL {
        guard let folder = LampPortableDevotionalMedia.folderURL(
            rootURL: try library.rootURL, scope: .devotional, ownerID: writingId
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
        guard let library = try? library else { return nil }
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
        (try? await library.isWritingWaiting(writingId, inModule: Self.libraryID(moduleId))) == true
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

    /// A file can have been added before the claim, and its reference first
    /// saved afterwards. Keep the old file and never replace a library copy.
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
        try copyEarlierMedia(Self.libraryWriting(draft, moduleId: moduleId, moduleName: moduleId), moduleId: moduleId)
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

    /// None before writing has moved. The registry would name the old store's.
    @concurrent nonisolated func modules() async throws -> [Module] {
        do { try database.requireClaimed(.devotional) } catch { return [] }
        return try database.registry.getAllModules(type: .devotional)
    }

    @concurrent nonisolated func canEdit(moduleId: String) async throws -> Bool {
        try await editorAccess(moduleId: moduleId).editable
    }

    /// Remember the name with the access check. It may already be gone by
    /// the time the editor needs to say where a recovered draft went.
    @concurrent nonisolated func editorAccess(moduleId: String) async throws -> (editable: Bool, name: String?) {
        let library = try library
        let result: (Bool, String?)
        if LampExactID.same(moduleId, WritingCollection.id) {
            result = (true, LampPersonalModule.writing.name)
        } else {
            let module = try await library.editableModule(id: moduleId)
            result = (module?.kind == .devotional, module?.name)
        }
        await afterRead()
        return result
    }

    // An installed file can linger after adoption. Never open that copy
    // (even when the held collection no longer contains this writing).
    @concurrent nonisolated func writing(id: String, in moduleId: String) async throws -> DevotionalEntry? {
        let key = Self.libraryID(moduleId)
        let writing: LampDevotional?
        if try await library.editableModule(id: key)?.kind == .devotional {
            writing = try await library.heldWriting(id: id)
        } else {
            writing = try await library.devotional(moduleID: key, id: id)
        }
        let entry = try writing.flatMap { LampExactID.same($0.moduleID, key) ? try Self.entry($0) : nil }
        await afterRead()
        return entry
    }

    @concurrent nonisolated func heldWriting(id: String) async throws -> LampDevotional? {
        try await library.heldWriting(id: id)
    }

    /// The writing with exactly this id: one of the person's own or, where
    /// `isInstalled`, one in a module that can only be read. Neither stands in
    /// for the other.
    @concurrent nonisolated func writing(id: String, isInstalled: Bool) async throws -> DevotionalEntry? {
        let library = try library
        let found = isInstalled ? try await library.installedWriting(id: id) : try await library.heldWriting(id: id)
        let entry = try found.map { try Self.entry($0) }
        await afterRead()
        return entry
    }

    // A link can spell a UUID differently.
    @concurrent nonisolated func heldWriting(spelled id: String) async throws -> LampDevotional? {
        for spelling in [id, id.uppercased(), id.lowercased()] {
            if let writing = try await library.heldWriting(id: spelling) { return writing }
        }
        return nil
    }

    @concurrent nonisolated func held(spelled id: String) async throws -> DevotionalEntry? {
        let entry = try await heldWriting(spelled: id).map { try Self.entry($0) }
        await afterRead()
        return entry
    }

    @concurrent nonisolated func storedSecond(id: String) async throws -> Int? {
        let second = try await library.heldWritingSavedAt(id: id).map { Int($0.timeIntervalSince1970) }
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
                for module in try await library.checkedModules() where module.kind == .devotional {
                    ids.insert(LampExactID(module.id))
                }
            }
        }
        return try await library.devotionals(moduleIDs: Set(ids.map(\.string)), preferringEditable: editable)
            .filter { ids.contains(LampExactID($0.moduleID)) }
    }

    struct Titles: Equatable {
        let held: [LampExactID: String]

        init(held: [LampExactID: String]) {
            self.held = held
        }

        init(heldRows: [(id: String, title: String)]) {
            held = Dictionary(heldRows.map { (LampExactID($0.id), $0.title) }, uniquingKeysWith: { first, _ in first })
        }

        subscript(id: String) -> String? {
            if let title = held[LampExactID(id)] { return title }
            // Decks written on another platform can spell UUIDs in capitals.
            guard let uuid = UUID(uuidString: id) else { return nil }
            return held[LampExactID(uuid.uuidString)] ?? held[LampExactID(uuid.uuidString.lowercased())]
        }
    }

    @concurrent nonisolated func titles() async throws -> Titles {
        let titles = Titles(heldRows: try await library.heldWritingTitles())
        await afterRead()
        return titles
    }

    /// The dates for Continue, across editable modules without reading the bodies.
    @concurrent nonisolated func modificationDates() async throws -> [(id: String, modified: Date)] {
        let dates = try await library.heldWritingModificationDates()
        await afterRead()
        return dates
    }

    // Only the two title sorts follow the person's language and ignore case.
    // Writings of one date, and an export's, are put in order by their bytes.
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
        let rows = try await libraryRows(moduleId: moduleId).map { try Self.entry($0, forList: true) }
        let writings = rows.sorted { Self.precedes($0, $1, sort: sort) }.compactMap { $0.toListDevotional() }
        let tags = Set(rows.flatMap(\.tagsArray)).sorted()
        let categories = LampWritingCategory.kindsHeld(rows.map(\.category))
        let ms = Double(DispatchTime.now().uptimeNanoseconds - start) / 1_000_000
        Self.logger.notice("WRITING LIST ms=\(ms, format: .fixed(precision: 2), privacy: .public)")
        await afterRead()
        return (writings, tags, categories)
    }

    @concurrent nonisolated func all(moduleId: String) async throws -> [DevotionalEntry] {
        let rows = try await libraryRows(moduleId: moduleId).map { try Self.entry($0) }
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
        let categories = try await LampWritingCategory.kindsHeld(libraryRows(includingInstalled: true).map(\.category))
        await afterRead()
        return categories
    }

    /// It goes through the door before joining `writingChanges`.
    private func write<T>(since count: Int, _ operation: () async throws -> T) async throws -> T {
        let write = try await enter(since: count)
        defer { write.end() }
        try await beforeWrite()
        return try await operation()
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

    private func writingWasDeletedHere(_ id: String, after deletions: Int) -> Bool {
        database.personalWrites.wasDeleted(writing: id, after: deletions)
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
                  !writingWasDeletedHere(writing.id, after: deletions) else { return .notStored }
            await beforePutBack()
            guard let saved = try await library.savePersonalDevotional(writing, ifNotNewerThan: revision)
            else { return .newer }
            return .putBack(Self.second(saved))
        }
    }

    /// Puts back a writing whose row has gone, for a document the person saved
    /// beside it. Core says whether it may come back: never one deleted here,
    /// nor one whose module was, even if a module has its ID again.
    @concurrent nonisolated func putBack(
        _ draft: Devotional, moduleId: String, over base: Int?, openedAfter deletions: Int, since count: Int,
        stopped: @MainActor @Sendable (StopReason) async -> Void = { _ in }
    ) async throws -> ModuleDatabase.HeldWritingSave {
        let write = try await enter(since: count)
        defer { write.end() }
        let result: ModuleDatabase.HeldWritingSave = try await database.writingChanges.run {
            let owner = Self.libraryID(moduleId)
            guard !moduleWasDeletedHere(moduleId, after: deletions) else {
                try await noteDeletedHere(draft, moduleId: moduleId)
                await stopped(.moduleDeleted)
                throw LampLibraryError.moduleNotFound(owner)
            }
            guard !writingWasDeletedHere(draft.id, after: deletions) else {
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

    /// Tells core what it may not know, where another device's deletion took
    /// the row first: the writing was deleted here too. It then answers for
    /// the next save itself, and stops keeping the files. Asked to delete a
    /// copy that can't be the stored one, it deletes nothing if there is a
    /// row after all.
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
        guard !LampExactID.same(missing, LampPersonalModule.writing.id) else { throw error }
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
        let write = try await enter(since: count)
        defer { write.end() }
        let result: LampWritingRecovery? = try await database.writingChanges.run {
            guard try await library.editableModule(id: missing) == nil else { throw error }
            if try await library.checkedModules().contains(where: { LampExactID.same($0.id, missing) }) {
                await stopped(.readOnly)
                throw error
            }
            guard !moduleWasDeletedHere(moduleId, after: deletions) else {
                await stopped(.moduleDeleted)
                throw error
            }
            guard !writingWasDeletedHere(draft.id, after: deletions) else {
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

    @concurrent nonisolated func delete(id: String, moduleId: String, since count: Int) async throws {
        try await write(since: count) {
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
        try database.requireClaimed(.devotional)
        try await beforeWrite()
        await manager.scheduleLibraryPass()
    }

    @concurrent nonisolated func importStore(newWritingsInto moduleId: String, since count: Int) async throws -> ImportStore {
        let writings = try library.writingImportStore(newWritingsInto: Self.libraryID(moduleId), supportingDecks: false)
        return ImportStore(store: self, writings: writings, since: count)
    }

    /// Core's own import store, with each write let in by the door and what
    /// changed remembered. A plan or an apply owns one. Core calls it serially.
    final class ImportStore: LampWritingImportStore {
        private let store: WritingStore
        private let writings: any LampWritingImportStore
        private var changedLibrary = false
        /// What this device had ended before the plan was read. Each write is
        /// one of its own, so a long import doesn't outlast a wipe's patience.
        private let since: Int
        // A picture goes in before the writing it's for, whose ID can be one
        // deleted before.
        private var files: [LampExactID: OpenFiles.Hold] = [:]

        fileprivate init(store: WritingStore, writings: any LampWritingImportStore, since: Int) {
            self.store = store
            self.writings = writings
            self.since = since
        }

        func publishChanges() async {
            files = [:]
            if changedLibrary { await store.manager.scheduleLibraryPass() }
        }

        @concurrent nonisolated func importableWritings() async throws -> [LampDevotional] {
            try await writings.importableWritings()
        }

        @concurrent nonisolated func writingDeletion(id: String) async throws -> LampPersonalDeletionLedger.Entry? {
            try await writings.writingDeletion(id: id)
        }

        @concurrent nonisolated func writingRefusal(id: String) async throws -> String? {
            guard let refusal = try await writings.writingRefusal(id: id) else { return nil }
            // A folder collision need not be an exact installed ID. Only
            // name a writing when we can identify that writing itself.
            for module in try await store.library.checkedModules() where module.kind == .devotional {
                if let row = try await store.library.devotional(moduleID: module.id, id: id),
                   LampExactID.same(row.moduleID, module.id), LampExactID.same(row.id, id) {
                    return "“\(row.title)” belongs to a subscription or a collection you can’t edit, so an import can’t change it."
                }
            }
            return refusal
        }

        @concurrent nonisolated func saveImportedWriting(
            _ writing: LampDevotional, expecting current: LampDevotional?
        ) async throws -> LampDevotional? {
            let write = try await store.enter(since: since)
            defer { write.end() }
            let saved = try await writings.saveImportedWriting(writing, expecting: current)
            if saved != nil { changedLibrary = true }
            return saved
        }

        func recordWritingsPresent(_ ids: [String]) async throws {
            let write = try await store.enter(since: since)
            defer { write.end() }
            try await writings.recordWritingsPresent(ids)
        }

        @concurrent nonisolated func deleteImportedWriting(id: String, expecting current: LampDevotional) async throws -> Bool {
            let write = try await store.enter(since: since)
            defer { write.end() }
            let deleted = try await store.database.writingChanges.run {
                guard try await self.writings.deleteImportedWriting(id: id, expecting: current) else { return false }
                self.store.database.personalWrites.deleted(writing: id)
                return true
            }
            if deleted { changedLibrary = true }
            return deleted
        }

        @concurrent nonisolated func storeImportedMedia(from url: URL, writingID: String) async throws -> String {
            let write = try await store.enter(since: since)
            defer { write.end() }
            if files[LampExactID(writingID)] == nil { files[LampExactID(writingID)] = .init(writing: writingID) }
            return try await writings.storeImportedMedia(from: url, writingID: writingID)
        }

        @concurrent nonisolated func removeImportedMedia(writingID: String, filename: String) async throws {
            let write = await store.database.personalWrites.takingBack()
            defer { write?.end() }
            try await writings.removeImportedMedia(writingID: writingID, filename: filename)
        }

        var supportsDecks: Bool { writings.supportsDecks }
        func importableDecks() async throws -> [LampPresentationDeck] { try await writings.importableDecks() }
        func saveImportedDeck(
            _ deck: LampPresentationDeck, assets: [String: URL], expecting current: LampPresentationDeck?
        ) async throws -> Bool {
            try await writings.saveImportedDeck(deck, assets: assets, expecting: current)
        }
        func deleteImportedDeck(id: String, expecting current: LampPresentationDeck) async throws -> Bool {
            try await writings.deleteImportedDeck(id: id, expecting: current)
        }
    }

    @concurrent nonisolated func reset(moduleId: String, since count: Int) async throws {
        try await write(since: count) {
            let owner = Self.libraryID(moduleId)
            guard try await canEdit(moduleId: moduleId) else { throw ModuleSyncError.moduleNotEditable(moduleId) }
            for row in try await libraryRows(moduleId: moduleId) where LampExactID.same(row.moduleID, owner) {
                try await deleteFromLibrary(id: row.id, moduleId: moduleId)
            }
        }
    }

    /// Settled conflicts are dropped as the list is read, but never waited
    /// for: a file being taken in can be waiting for the list. There are none
    /// before writing has moved, which is no failure to read them.
    @concurrent nonisolated func conflicts(
        droppingSettled asked: Bool, since count: Int
    ) async throws -> (moduleId: String, conflicts: [DevotionalConflict])? {
        do { try database.requireClaimed(.devotional) } catch { return nil }
        let sweep = asked ? database.personalWrites.sweep(since: count) : nil
        defer { sweep?.end() }
        let list = try await libraryConflicts(droppingSettled: sweep != nil)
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

    /// A pair without the library's own copies isn't one it listed. Let the
    /// manager reload it instead of guessing which pair the reader saw.
    @concurrent nonisolated func resolve(
        _ conflict: DevotionalConflict, in moduleId: String, keeping choice: DevotionalConflictResolution,
        lastShown: Bool = true, since count: Int
    ) async throws -> Bool {
        try await write(since: count) {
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
}

//
//  ModuleSyncManager.swift
//  Lamp Bible
//
//  Created by Claude on 2024-12-30.
//

import Foundation
import GRDB
import Compression
import Combine
import LampCore
import LampModuleKit

/// A module file picked to import, read once (`ModuleSyncManager.readDocument`):
/// a book's JSON, or a `.lamp` streamed to a temporary database that lives as
/// long as this does. The type, the duplicate check and the import read it.
final class ModuleDocument: @unchecked Sendable {
    enum Body {
        /// A book's JSON, compiled when it is imported: `snapshot` is the
        /// file as picked, copied once.
        case bookJSON(snapshot: URL)
        /// A `.lamp`: `snapshot` is the file as picked, copied once, which
        /// `databaseURL` was unpacked from and `digest` is of.
        /// `inspected`: core's identity rules read it, `quick_check` with them.
        case lamp(snapshot: URL, databaseURL: URL, digest: String, inspected: Bool)
    }

    /// The file as picked, under the name it was given.
    let source: URL
    /// The module's ID, as the file's contents give it.
    let id: String
    let type: ModuleType
    let body: Body
    /// What this device had ended when the file was received. One from before
    /// a wipe isn't taken in after it.
    let since: Int
    /// The temporary folder holding the unpacked database.
    private let folder: URL?

    /// The most a picked `.lamp` may expand to: the media-carrying lamp
    /// plan's 6 GiB (its D4).
    static let maximumExpandedBytes: Int64 = 6 << 30

    init(source: URL, id: String, type: ModuleType, body: Body, folder: URL?, since: Int) {
        self.source = source
        self.id = id
        self.type = type
        self.body = body
        self.since = since
        self.folder = folder
    }

    deinit {
        if let folder { try? FileManager.default.removeItem(at: folder) }
    }
}

/// Why a picked file isn't read as a module.
enum ModuleDocumentError: LocalizedError, Equatable {
    /// Not a module's `.lamp`: a shared writing, say, which opens elsewhere.
    case notAModule(String)
    /// It would expand past `ModuleDocument.maximumExpandedBytes`.
    case tooLarge(String)

    var errorDescription: String? {
        switch self {
        case .notAModule(let name): "\(name) isn't a Lamp module."
        case .tooLarge(let name): "\(name) is larger than Lamp Bible can take in."
        }
    }
}

/// A collection can go away between loads, even in the same session.
/// Only callers that overlap share the check. The database work runs
/// off the main actor in insertModule.
@MainActor
private final class DefaultCollectionCreation {
    nonisolated init() {}

    private var current: Task<Void, Error>?

    func run(_ create: @escaping @MainActor () async throws -> Void) async throws {
        try Task.checkCancellation()
        while let attempt = current {
            let result = await attempt.result
            try Task.checkCancellation()
            // Only the owner left its screen. Start or join a fresh attempt.
            if case .failure(is CancellationError) = result { continue }
            return try result.get()
        }

        let attempt = Task {
            defer { current = nil }
            try Task.checkCancellation()
            try await create()
        }
        current = attempt
        let result = await withTaskCancellationHandler {
            await attempt.result
        } onCancel: {
            attempt.cancel()
        }
        try Task.checkCancellation()
        try result.get()
    }
}

/// Takes translations in one at a time, so whether one is here can't change
/// between asking and installing it.
@MainActor
private final class TranslationImports {
    nonisolated init() {}

    private var isBusy = false
    private var waiting: [CheckedContinuation<Void, Never>] = []

    func run<Result>(_ take: () async throws -> Result) async throws -> Result {
        while isBusy { await withCheckedContinuation { waiting.append($0) } }
        isBusy = true
        defer {
            isBusy = false
            waiting.forEach { $0.resume() }
            waiting = []
        }
        return try await take()
    }
}

class ModuleSyncManager: ObservableObject {
    static let shared = ModuleSyncManager(database: .shared)

    private let translationImports = TranslationImports()
    #if DEBUG
    /// Holds a file being taken in, for a test.
    var beforeInstall: (() async throws -> Void)?
    #endif

    /// Imports and exports must use the same store as the pass's records.
    static func forPass(in database: ModuleDatabase) -> ModuleSyncManager {
        database.isAppDatabase ? shared : ModuleSyncManager(database: database)
    }

    /// Get the explicitly configured remote storage provider.
    @MainActor
    func getStorage() -> ModuleStorage? {
        SyncCoordinator.shared.activeStorage
    }

    let database: ModuleDatabase
    private let moduleMedia: ModuleMediaStorage

    /// One pass at a time, archive or library.
    var isSyncing = false
    private let notesCreation = DefaultCollectionCreation()
    private let devotionalCreation = DefaultCollectionCreation()

    @MainActor @Published private(set) var rescueNotice: LampRescueNotice?
    @MainActor @Published private(set) var phoneWorkspaceNoticeID: UUID?
    @MainActor private var noticeRead = 0

    // Notices link to the new copies. Only the rescue ledger maps those
    // back to the original IDs used by the phone's separate document store.
    @concurrent private func phoneWorkspace(for notice: LampRescueNotice?) async throws -> UUID? {
        guard let notice, notice.kind == .devotional, !notice.workspaceStayedUnderOldID,
              !notice.writingIDs.isEmpty else { return nil }
        let file = database.phone.library.rootURL.appendingPathComponent("UserData.sqlite")
        var config = Configuration()
        config.readonly = true
        config.busyMode = .timeout(5)
        let queue = try DatabaseQueue(path: file.path, configuration: config)
        let copies = String(decoding: try JSONEncoder().encode(notice.writingIDs), as: UTF8.self)
        let originals = try await queue.read { db in
            try String.fetchAll(db, sql: """
                SELECT item_key FROM rescued_items
                WHERE kind = ? AND new_key IN (SELECT value FROM json_each(?))
                """, arguments: [LampModuleKind.devotional.rawValue, copies])
        }
        guard !originals.isEmpty else { return nil }
        let roots = database.readRoots
        let documents = roots.documentStore
        for id in originals {
            var folder: ObjCBool = false
            if FileManager.default.fileExists(atPath: documents.folderURL(writingID: id).path,
                                              isDirectory: &folder), folder.boolValue { return notice.id }
        }
        let ids = Set(originals.map(LampExactID.init))
        let reviews = roots.reviewStore
        for (id, key) in try reviews.reviewed() where ids.contains(LampExactID(id)) {
            if let review = try? reviews.review(writingID: id, documentKey: key), !review.isEmpty { return notice.id }
        }
        return nil
    }

    @concurrent func oldestRescueNotice() async throws -> LampRescueNotice? {
        try await database.phone.library.pendingRescueNotices().first { database.isClaimed($0.kind) }
    }

    @MainActor func readRescueNotices() async {
        guard database.isClaimed(.notes) || database.isClaimed(.devotional) else { return }
        noticeRead &+= 1
        let read = noticeRead
        do {
            let next = try await oldestRescueNotice()
            // A failed workspace check must never hide the rescue itself.
            let workspace = try? await phoneWorkspace(for: next)
            guard read == noticeRead else { return }
            if workspace != phoneWorkspaceNoticeID { phoneWorkspaceNoticeID = workspace }
            if next != rescueNotice { rescueNotice = next }
        } catch {
            print("[Sync] Failed to read rescue notices: \(PhoneLibrary.errorCase(error))")
        }
    }

    @MainActor func dismissRescueNotice(id: UUID) async {
        guard let rescueNotice, database.isClaimed(rescueNotice.kind), rescueNotice.id == id else { return }
        do {
            try await database.phone.library.acknowledgeRescueNotice(id: id)
            await readRescueNotices()
        } catch {
            print("[Sync] Failed to dismiss rescue notice: \(PhoneLibrary.errorCase(error))")
        }
    }

    /// Pending note conflicts that need user resolution
    @Published var pendingConflicts: [NoteConflict] = []

    /// Module ID for pending note conflicts
    @Published var conflictModuleId: String? = nil

    var writingConflictError: String? {
        let messages = pendingDevotionalConflicts.compactMap { pair -> String? in
            guard let refusal = pair.refusal else { return nil }
            return pendingDevotionalConflicts.count == 1 ? refusal : "“\(pair.title)” — \(refusal)"
        }
        return messages.isEmpty ? nil : messages.joined(separator: "\n")
    }

    /// Pending devotional conflicts that need user resolution
    @Published var pendingDevotionalConflicts: [DevotionalConflict] = []

    /// Module ID for pending devotional conflicts
    @Published var devotionalConflictModuleId: String? = nil

    // SwiftUI can observe the restored lists and the end of the initial
    // load in one update. Only a previously empty list can open a sheet.
    enum ConflictState {
        case loading, empty, pending

        func shouldPresent(after previous: Self) -> Bool {
            previous == .empty && self == .pending
        }
    }

    @Published private var restoredConflicts = false
    var noteConflictState: ConflictState {
        restoredConflicts ? (pendingConflicts.isEmpty ? .empty : .pending) : .loading
    }
    var devotionalConflictState: ConflictState {
        restoredConflicts ? (pendingDevotionalConflicts.isEmpty ? .empty : .pending) : .loading
    }

    private let now: @Sendable () -> Date

    private var writingStore: WritingStore { WritingStore(database: database, manager: self) }
    private var notesStore: NotesStore { NotesStore(database: database, manager: self) }
    private(set) var initialConflictLoad: Task<Void, Never>?
    @MainActor private(set) var conflictTask: Task<Void, Error>?
    @MainActor private var resolvingWritings: [LampExactID: Set<LampExactID>] = [:]
    @MainActor private var resolving: [LampExactID: Set<LampExactID>] = [:]

    init(database source: ModuleDatabase, now: @escaping @Sendable () -> Date = { Date() }) {
        self.now = now
        database = source
        moduleMedia = ModuleMediaStorage(database: source, forInstallation: true)
        // The read-only launch diagnostic needs only the exporters.
        guard !source.readOnly else { return }
        initialConflictLoad = Task.detached { [weak self] in
            do {
                try await self?.loadConflicts()
            } catch {
                print("[Sync] Failed to restore pending module conflicts: \(error)")
                await MainActor.run { [weak self] in self?.restoredConflicts = true }
            }
            if let self, self.notesStore.claimed || self.writingStore.usesLibrary {
                await self.readRescueNotices()
            }
        }
    }

    /// What this device had ended as the conflicts on screen were read.
    @MainActor private var conflictsRead = 0

    /// A wipe took both copies of every one.
    @MainActor func forgetConflicts() {
        conflictModuleId = nil
        devotionalConflictModuleId = nil
        pendingConflicts = []
        pendingDevotionalConflicts = []
    }

    /// A choice goes through the door before it joins the line: a file being
    /// taken in is inside already, and waits in line for the list.
    @MainActor private func enqueueChoice(_ work: @escaping @MainActor (Result<Void, Error>) async throws -> Void) {
        let door = database.personalWrites
        switch door.enter(since: conflictsRead) {
        case .enter(let entry): enqueueConflictWork { try await door.run(as: entry) { try await work(.success(())) } }
        case .refused(let why): enqueueConflictWork { try await work(.failure(why)) }
        case .wait:
            Task { [since = conflictsRead] in
                do {
                    let entry = try await door.entry(since: since)
                    enqueueConflictWork { try await door.run(as: entry) { try await work(.success(())) } }
                } catch { enqueueConflictWork { try await work(.failure(error)) } }
            }
        }
    }

    // Serialize reads with choices, including the very first read. Otherwise
    // an older list can land after a newer one and undo a resolution on screen.
    @MainActor @discardableResult
    private func enqueueConflictWork(
        _ work: @escaping @MainActor () async throws -> Void
    ) -> Task<Void, Error> {
        let previous = conflictTask
        let task = Task {
            if let previous { _ = await previous.result }
            else { await initialConflictLoad?.value }
            try await work()
        }
        conflictTask = task
        return task
    }

    @concurrent nonisolated func reloadPendingModuleConflicts() async throws {
        try await enqueueConflictWork { try await self.loadConflicts() }.value
    }

    var dropsSettledConflicts: Bool { database.isAppDatabase }

    @concurrent nonisolated private func loadConflicts() async throws {
        // Publish each successful read even when the other kind is unreadable.
        // Report the error after updating the lists, retaining the failed list.
        let since = database.personalWrites.count
        let notes: Result<(moduleId: String, conflicts: [NoteConflict])?, Error>
        do {
            notes = .success(try await notesStore.conflicts(droppingSettled: dropsSettledConflicts, since: since))
        } catch { notes = .failure(error) }
        let devotionals: Result<(moduleId: String, conflicts: [DevotionalConflict])?, Error>
        do {
            devotionals = .success(try await writingStore.conflicts(droppingSettled: dropsSettledConflicts, since: since))
        } catch { devotionals = .failure(error) }
        await MainActor.run {
            // Read before a wipe that has since committed: it empties both.
            guard since == database.personalWrites.count else { return }
            conflictsRead = since
            if case .success(let list) = notes {
                self.conflictModuleId = list?.moduleId
                // Resolve All has already taken the remaining choices off screen.
                let hidden = list.flatMap { resolving[LampExactID($0.moduleId)] }
                self.pendingConflicts = list?.conflicts.filter { hidden?.contains(LampExactID($0.id)) != true } ?? []
            }
            if case .success(let list) = devotionals {
                self.devotionalConflictModuleId = list?.moduleId
                let hidden = list.flatMap { resolvingWritings[LampExactID($0.moduleId)] }
                var visible = list?.conflicts.filter { hidden?.contains(LampExactID($0.id)) != true } ?? []
                // Each queued choice reloads the list. Retain refusals only
                // for the same pair, never for a replacement under its ID.
                var refused: [LampExactID: DevotionalConflict] = [:]
                for pair in self.pendingDevotionalConflicts where pair.refusal != nil {
                    if let id = pair.libraryID { refused[LampExactID(id)] = pair }
                }
                for index in visible.indices {
                    guard let id = visible[index].libraryID, let prior = refused[LampExactID(id)],
                          prior.libraryCopies == visible[index].libraryCopies else { continue }
                    visible[index].refusal = prior.refusal
                }
                self.pendingDevotionalConflicts = visible
            }
            if !restoredConflicts { restoredConflicts = true }
        }
        _ = try notes.get()
        _ = try devotionals.get()
    }

    // MARK: - Availability

    /// Check if configured storage is available
    func isAvailable() async -> Bool {
        guard let storage = await getStorage() else { return false }
        return await storage.isAvailable()
    }

    struct PortableArchiveModuleState: Codable {
        let path: String
        let id: String
        let type: ModuleType
        let digest: String
    }

    /// What the last archive import installed, as an earlier version of the
    /// app recorded it. The library pass still reads it: the revision says
    /// cheaply whether an unmoved archive is still there, and the digests
    /// spare the first pass reinstalling what the archive installed.
    struct PortableArchiveImportState: Codable {
        let source: String
        var revision: String?
        let modules: [PortableArchiveModuleState]
    }

    static let portableArchiveImportStateKey = "ModuleSyncManager.portableArchiveImportState.v2"

    /// The file at `url` read for an import, once: a book's JSON decoded, a
    /// `.lamp` streamed to a temporary database (core's
    /// `LampZlib.decompress(fileAt:)`, never whole in memory) and named by
    /// what it holds, not by its file name, so a shared file renamed
    /// "ESVSB 2.lamp" still imports. The type, the duplicate check and the
    /// import all read the document; nothing unpacks the file again. Off the
    /// main actor.
    ///
    /// Throws `ModuleDocumentError.notAModule` for a `.lamp` that isn't a
    /// module's (a shared writing, which is JSON or a ZIP).
    ///
    /// `since` is the door's count from when the file was received, however
    /// long it has waited to be read.
    @concurrent nonisolated static func readDocument(at url: URL, since: Int) async throws -> ModuleDocument {
        let accessing = url.startAccessingSecurityScopedResource()
        defer { if accessing { url.stopAccessingSecurityScopedResource() } }

        let folder = FileManager.default.temporaryDirectory
            .appendingPathComponent("lamp-module-import-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
        do {
            // One copy of the file as picked, a plain file whatever a link
            // pointed at, which everything reads: the ID, the unpack, the
            // digest, the import and the publish, so a file changed in Files
            // while the overwrite question is open can't be installed or
            // published in place of the one asked about.
            let isJSON = url.pathExtension.lowercased() == "json"
            let snapshot = folder.appendingPathComponent(isJSON ? "picked.json" : "picked.lamp")
            try FileManager.default.copyItem(at: url.resolvingSymlinksInPath(), to: snapshot)

            if isJSON {
                // Lamp is offered for any JSON file; only a book module opens.
                let descriptor: BookJSONImportDescriptor
                do {
                    descriptor = try BookJSONImportDescriptor.decode(from: Data(contentsOf: snapshot, options: .mappedIfSafe))
                } catch {
                    throw ModuleSyncError.importFailed(
                        "\(url.lastPathComponent) isn't a book module, the only JSON file Lamp Bible opens."
                    )
                }
                return ModuleDocument(
                    source: url, id: descriptor.id, type: .book, body: .bookJSON(snapshot: snapshot), folder: folder,
                    since: since
                )
            }

            let databaseURL = folder.appendingPathComponent("module.sqlite")
            do {
                try LampZlib.decompress(
                    fileAt: snapshot, to: databaseURL, maximumBytes: ModuleDocument.maximumExpandedBytes
                )
            } catch LampZlib.DecompressionError.invalidData {
                throw ModuleDocumentError.notAModule(url.lastPathComponent)
            } catch LampZlib.DecompressionError.tooLarge {
                throw ModuleDocumentError.tooLarge(url.lastPathComponent)
            }
            try Task.checkCancellation()
            let (id, type, inspected) = try identity(of: databaseURL, pickedAs: url)
            try Task.checkCancellation()
            return ModuleDocument(
                source: url, id: id, type: type,
                body: .lamp(
                    snapshot: snapshot, databaseURL: databaseURL,
                    digest: try LampSyncContentRevision.digest(forFileAt: snapshot), inspected: inspected
                ),
                folder: folder, since: since
            )
        } catch {
            try? FileManager.default.removeItem(at: folder)
            throw error
        }
    }

    /// The module an unpacked `.lamp` holds, by core's identity rules
    /// (`inspected`: they ran `quick_check` too), its tables agreeing on
    /// the kind, so a file declaring one kind with another's tables, or none,
    /// is refused before anything is replaced.
    ///
    /// Only highlights with no identity go by the file's name: an older
    /// phone's export names its set, not its module. That is core's rule for
    /// a `.lamp` that arrives by sync (`inspectRemote`), and
    /// `validateOwnership` still holds the rows to the name.
    nonisolated private static func identity(
        of databaseURL: URL, pickedAs url: URL
    ) throws -> (id: String, type: ModuleType, inspected: Bool) {
        var configuration = Configuration()
        configuration.readonly = true
        let tables = try DatabaseQueue(path: databaseURL.path, configuration: configuration).read { db in
            Set(try String.fetchAll(db, sql: "SELECT name FROM sqlite_master WHERE type = 'table'"))
        }
        let detected = ModuleType.detected(fromTableNames: tables)
        do {
            let descriptor = try LampPortableModuleInspector.inspect(databaseAt: databaseURL)
            guard detected == descriptor.kind else {
                throw ModuleSyncError.importFailed(
                    "\(url.lastPathComponent) says it is a \(descriptor.kind.displayName) module but doesn't hold one."
                )
            }
            return (descriptor.id, descriptor.kind, true)
        } catch LampPortableModuleInspector.InspectionError.missingIdentity where detected == .highlights {
            return (url.deletingPathExtension().lastPathComponent, .highlights, false)
        } catch let error as ModuleSyncError {
            throw error
        } catch {
            throw ModuleSyncError.importFailed(
                "\(url.lastPathComponent) isn't a module Lamp Bible can read: \(error.localizedDescription)"
            )
        }
    }

    /// The name of the module already installed under the document's ID, if any.
    @concurrent nonisolated func existingModuleName(of document: ModuleDocument) async -> String? {
        do {
            if let name = try await HighlightStore(database: database).existingName(moduleID: document.id) {
                return name
            }
        } catch { return document.id }
        return existingModuleName(id: document.id)
    }

    /// Takes the document in: a book's JSON compiled, a `.lamp` from the
    /// database it was read into.
    /// Takes in a document read by `readDocument`, and says what became of
    /// the media a `.lamp` carried (`LampModuleMedia`).
    @discardableResult
    func importDocument(_ document: ModuleDocument) async throws -> LampModuleMediaReport {
        switch document.body {
        case .bookJSON(let snapshot):
            try await importBookJSONFromFile(snapshot: snapshot, pickedAs: document.source)
            return LampModuleMediaReport()
        case .lamp(let snapshot, let databaseURL, let digest, let inspected):
            func take() async throws -> LampModuleMediaReport {
                try await importLamp(
                    document, snapshot: snapshot, databaseURL: databaseURL, digest: digest, inspected: inspected
                )
            }
            return document.type == .translation ? try await translationImports.run(take) : try await take()
        }
    }

    /// Installs a translation Lamp offers, unless one has come another way.
    /// It waits for a pass under way, which can be bringing it, and for a
    /// file the reader picked. False, with nothing changed, if it is here;
    /// nothing is changed either if `isHeld` throws, unable to tell. `since`
    /// is the door's count from when the reader asked for the download.
    @MainActor func installOffered(from url: URL, since: Int, isHeld: () throws -> Bool) async throws -> Bool {
        let document = try await Self.readDocument(at: url, since: since)
        guard document.type == .translation,
              case .lamp(let snapshot, let databaseURL, let digest, let inspected) = document.body else {
            throw ModuleSyncError.importFailed("\(url.lastPathComponent) isn't a translation.")
        }
        return try await LibrarySyncPass.withPassGate(self, waiting: true, schedule: {
            Task { await scheduleLibraryPass() }
        }) {
            try await translationImports.run {
                guard try !isHeld() else { return false }
                // The pass this asks for sends it, and settles it with one
                // the server may hold already.
                _ = try await importLamp(
                    document, snapshot: snapshot, databaseURL: databaseURL, digest: digest, inspected: inspected,
                    publishing: false
                )
                return true
            }
        }
    }

    /// A book's JSON, its copy at `snapshot` compiled, its pictures taken
    /// from beside the file as it was picked (`url`).
    private func importBookJSONFromFile(snapshot: URL, pickedAs url: URL) async throws {
        let accessing = url.startAccessingSecurityScopedResource()
        defer { if accessing { url.stopAccessingSecurityScopedResource() } }

        let data = try Data(contentsOf: snapshot, options: .mappedIfSafe)
        let descriptor = try BookJSONImportDescriptor.decode(from: data)
        let temporaryDirectory = FileManager.default.temporaryDirectory
            .appendingPathComponent("lamp-book-import-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: temporaryDirectory, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: temporaryDirectory) }

        let lampURL = temporaryDirectory
            .appendingPathComponent(descriptor.id)
            .appendingPathExtension("lamp")
        let result = try LampModuleCompiler().compile(
            data: data,
            sourceFilename: url.lastPathComponent,
            destinationURL: lampURL
        )
        guard result.kind == .book else {
            throw ModuleSyncError.importFailed("The selected JSON document is not a book module.")
        }

        try await importModuleFromFile(url: lampURL, moduleType: .book)
        try ModuleMediaStorage.shared.importMediaFromBundle(
            bundleMediaDir: url.deletingLastPathComponent(),
            mediaRefs: descriptor.mediaReferences,
            moduleId: descriptor.id
        )
    }

    // MARK: - Bible import

    /// What reviewing a Bible import needs to know of the translations and
    /// modules installed here, read once rather than on every keystroke.
    struct TranslationImportLibrary {
        /// Translations the user imported; a new import can replace one.
        let replaceableTranslationIDs: Set<String>
        /// Everything else, bundled modules included, which an import avoids.
        let otherModuleIDs: Set<String>
        let abbreviationsByTranslationID: [String: String]
        let namesByTranslationID: [String: String]

        func destination(abbreviation: String) -> LampTranslationImportDestination {
            LampTranslationImporter.destination(
                abbreviation: abbreviation,
                replaceableTranslationIDs: replaceableTranslationIDs,
                otherModuleIDs: otherModuleIDs
            )
        }

        /// The translation already shown under `abbreviation`, other than
        /// the one an import would replace.
        func nameSharing(abbreviation: String, except destination: LampTranslationImportDestination) -> String? {
            LampTranslationImporter.translationID(
                sharingAbbreviation: abbreviation,
                abbreviationsByTranslationID: abbreviationsByTranslationID,
                except: destination
            ).flatMap { namesByTranslationID[$0] }
        }
    }

    func translationImportLibrary() throws -> TranslationImportLibrary {
        let reads = database.translations
        // A listed translation can be repaired even without a readable summary.
        let unreadable: [String]
        if let catalog = reads.catalog {
            guard let unavailable = catalog.unavailable, BundledModuleDatabase.shared.isReady else {
                throw PhoneLibrary.ReadError.unresolved
            }
            unreadable = unavailable.map(\.string)
        } else {
            unreadable = []
        }
        let fallbacks = unreadable.map { ($0, $0) }
        let imported = try reads.getAllTranslations()
        let bundled = try BundledModuleDatabase.shared.getAllTranslations()
        let moduleIDs = try database.registry.allIDs()
        let translations = bundled + imported
        return TranslationImportLibrary(
            replaceableTranslationIDs: Set(imported.map(\.id)).union(unreadable),
            otherModuleIDs: Set(bundled.map(\.id) + moduleIDs),
            abbreviationsByTranslationID: Dictionary(
                translations.map { ($0.id, $0.abbreviation) } + fallbacks, uniquingKeysWith: { first, _ in first }
            ),
            namesByTranslationID: Dictionary(
                translations.map { ($0.id, $0.name) } + fallbacks, uniquingKeysWith: { first, _ in first }
            )
        )
    }

    /// Installs a Bible read from another format: compiled into a `.lamp`
    /// and taken in like any module file, which also publishes it to the
    /// library for the user's other devices.
    func importTranslation(
        _ translation: LampImportedTranslation,
        into destination: LampTranslationImportDestination,
        name: String,
        abbreviation: String,
        language: String
    ) async throws {
        let temporaryDirectory = FileManager.default.temporaryDirectory
            .appendingPathComponent("lamp-translation-import-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: temporaryDirectory, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: temporaryDirectory) }

        let compiled = try translation.compile(
            into: temporaryDirectory,
            id: destination.moduleID,
            name: name,
            abbreviation: abbreviation,
            language: language
        )
        try await importModuleFromFile(url: compiled.outputURL, moduleType: .translation)
    }

    static func isCompressedModule(_ path: String) -> Bool {
        let lowercased = path.lowercased()
        return LampPath.hasSuffix(".lamp", in: lowercased) || LampPath.hasSuffix(".db.zlib", in: lowercased)
    }

    /// `replacingUnchangedSince`: a highlight set taken in without merging
    /// is replaced only while its change count is still this, read in the
    /// replacement's own transaction; one edited since is merged instead,
    /// and the result says so (true).
    @discardableResult
    func importRemoteModuleSnapshot(
        fileInfo: ModuleFileInfo,
        type: ModuleType,
        snapshot: LampSyncRemoteFile,
        storage: ModuleStorage,
        mergingHighlights: Bool = true,
        replacingUnchangedSince: Int64? = nil,
        libraryPaths: [String] = []
    ) async throws -> Bool {
        let pairedInfo = ModuleFileInfo(
            id: fileInfo.id,
            type: type,
            filePath: fileInfo.filePath,
            fileHash: snapshot.revision,
            modificationDate: fileInfo.modificationDate
        )

        // Only module files the library holds, one per module: a .lamp, or
        // the uncompressed SQLite an import may hand over.
        let fileExtension = (fileInfo.filePath as NSString).pathExtension.lowercased()
        guard fileExtension == "db" || Self.isCompressedModule(fileInfo.filePath) else {
            throw ModuleSyncError.importFailed("Not a module file: \(fileInfo.filePath)")
        }
        try validateRemoteSQLiteIdentity(
            fileInfo: pairedInfo, type: type, data: snapshot.data
        )
        return try await importModuleFromSQLite(
            fileInfo: pairedInfo,
            type: type,
            compressedData: snapshot.data,
            mediaStorage: storage,
            mergingHighlights: mergingHighlights,
            replacingUnchangedSince: replacingUnchangedSince,
            forSync: true,
            libraryPaths: libraryPaths
        ).mergedEditsMadeMeanwhile
    }

    private func validateRemoteSQLiteIdentity(
        fileInfo: ModuleFileInfo,
        type: ModuleType,
        data: Data
    ) throws {
        let kind = type
        let descriptor = try LampPortableModuleInspector.inspectRemote(
            data: data, filename: fileInfo.filePath,
            fallbackID: fileInfo.id, expectedKind: kind
        )
        guard LampSyncModuleFiles.matchesContentIdentity(
                listedID: fileInfo.id,
                contentID: descriptor.id,
                isNotes: type == .notes
              ) else {
            throw ModuleSyncError.importFailed(
                "Remote module \(fileInfo.filePath) contains a different module identity"
            )
        }
    }

    @discardableResult
    private func importModuleFromSQLite(
        fileInfo: ModuleFileInfo,
        type: ModuleType,
        compressedData data: Data,
        mediaStorage: ModuleStorage?,
        mergingHighlights: Bool = true,
        replacingUnchangedSince: Int64? = nil,
        forSync: Bool = false,
        libraryPaths: [String] = []
    ) async throws -> CarriedMediaImport {
        // A folder of its own, named for the launch sweep
        // (`TemporaryFileSweeper`): the unpacked module, and any media it
        // carries, staged.
        let folder = FileManager.default.temporaryDirectory
            .appendingPathComponent("lamp-module-import-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: folder) }
        let tempURL = folder.appendingPathComponent("module.sqlite")

        if Self.isCompressedModule(fileInfo.filePath) {
            try unpackModule(data, to: tempURL)
        } else {
            try data.write(to: tempURL)
        }
        return try await importModule(
            fromDatabaseAt: tempURL, fileInfo: fileInfo, type: type, mediaStorage: mediaStorage,
            archive: {
                guard Self.isCompressedModule(fileInfo.filePath) else { return nil }
                let archive = folder.appendingPathComponent("download.lamp")
                try data.write(to: archive)
                return archive
            },
            mergingHighlights: mergingHighlights, replacingUnchangedSince: replacingUnchangedSince,
            forSync: forSync, libraryPaths: libraryPaths, workFolder: folder
        )
    }

    /// What taking in a module did with the media it carried
    /// (`LampModuleMedia`): what became of each file, and the module
    /// without its table, in the import's work folder, when it carried one.
    struct CarriedMediaImport {
        var report = LampModuleMediaReport()
        var strippedDatabaseURL: URL?
        /// A highlight set to be replaced was edited meanwhile, and merged
        /// instead (`replacingUnchangedSince`).
        var mergedEditsMadeMeanwhile = false
    }

    /// The module unpacked at `tempURL`, taken in as `importModuleFromSQLite`
    /// says. `tempURL` and `workFolder` are the caller's, who removes them:
    /// the media a module carries is staged in `workFolder`, and its table
    /// is dropped from `tempURL`. `integrityChecked`: core's inspection
    /// already ran `quick_check` on this same file.
    ///
    /// A book's, commentary's or dictionary's carried pictures are placed where this
    /// device's sync pass would put the same files, never over anything,
    /// before the rows go in, so the next pass sends them as the module's.
    /// If the rows then fail, what was placed is removed, each file only
    /// while it is still the one placed. Once the rows are in, the pictures
    /// are theirs.
    @discardableResult
    @concurrent private func importModule(
        fromDatabaseAt tempURL: URL,
        fileInfo: ModuleFileInfo,
        type: ModuleType,
        mediaStorage: ModuleStorage?,
        archive: () throws -> URL?,
        mergingHighlights: Bool = true,
        replacingUnchangedSince: Int64? = nil,
        forSync: Bool = false,
        libraryPaths: [String] = [],
        workFolder: URL,
        integrityChecked: Bool = false
    ) async throws -> CarriedMediaImport {
        try database.conversionGate.beginEdit(type)
        defer { database.conversionGate.endEdit(type) }
        defer {
            // The reader's highlights are cached by chapter: what this
            // wrote isn't in them.
            if type == .highlights, database.isAppDatabase {
                Task { @MainActor in await HighlightManager.shared.reloadAfterExternalChange() }
            }
            // A writing open now may have a newer copy: the assistant's
            // change, or another device's.
            if type == .devotional, database.isAppDatabase {
                Task { @MainActor in NotificationCenter.default.post(name: .writingsDidChange, object: nil) }
            }
        }

        let claims = database.claimedKinds
        let claimed = claims.contains(type)
        if claimed, type == .highlights {
            // A hand pick already passed readDocument's identity and kind checks.
            // Older files name only a set. Give core the picked filename for
            // its fallback, never the temporary snapshot's name.
            guard !forSync, let snapshot = try archive() else {
                throw ModuleSyncError.importFailed("Expected a personal highlights archive.")
            }
            try LampPortableModuleInspector.validateOwnership(
                databaseURL: tempURL, expectedID: fileInfo.id, kind: type, verifyIntegrity: !integrityChecked
            )
            var source = snapshot
            if !integrityChecked {
                let folder = workFolder.appendingPathComponent(UUID().uuidString, isDirectory: true)
                try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
                source = folder.appendingPathComponent(fileInfo.id + ".lamp")
                try FileManager.default.copyItem(at: snapshot, to: source)
            }
            try await HighlightStore(database: database).importFile(source, unpacked: tempURL, moduleID: fileInfo.id)
            return CarriedMediaImport()
        }
        if claimed {
            // Core names the installation by its content. A filename fallback
            // could put it under another ID, or leave it out of the inventory.
            let content = try LampPortableModuleInspector.inspect(databaseAt: tempURL)
            let conflict: Bool
            do {
                if type == .translation, !forSync {
                    let catalog = database.phone.translationCatalog()
                    guard catalog.unavailable != nil else { throw PhoneLibrary.ReadError.unresolved }
                    // A listed but unreadable ID is a replacement. An unlisted
                    // database must not be overwritten.
                    if case .unknown = catalog.entry(LampExactID(fileInfo.id)) {
                        throw PhoneLibrary.ReadError.unresolved
                    }
                }
                conflict = try database.checkForAnotherKind(id: fileInfo.id, than: type, claims: claims)
            } catch {
                throw ModuleSyncError.importFailed("The library could not be read. Please try again.")
            }
            guard content.kind == type, LampExactID.same(content.id, fileInfo.id), !conflict else {
                throw ModuleSyncError.importFailed("Conflicting module identity for \(fileInfo.id).")
            }
        } else {
            if try database.claimedModules(in: claims).contains(where: {
                LampExactID.same($0.module.id, fileInfo.id)
            }) {
                throw ModuleSyncError.importFailed("Another kind of module already uses \(fileInfo.id).")
            }
        }
        try LampPortableModuleInspector.validateOwnership(
            databaseURL: tempURL, expectedID: fileInfo.id, kind: type,
            verifyIntegrity: !integrityChecked && !claimed
        )

        let here = await LibrarySyncPass.here
        let prepared = try LampModuleMedia.prepare(
            databaseAt: tempURL, moduleID: fileInfo.id, kind: type,
            stagingFolder: workFolder.appendingPathComponent("media", isDirectory: true),
            beforeStaging: { try Self.requireFreeSpace($0, at: workFolder, here: here) }
        )
        var carried = CarriedMediaImport(strippedDatabaseURL: prepared.strippedDatabaseURL)
        var placed: [LampModuleMedia.Placed] = []
        do {
            carried.report = try placeCarriedMedia(
                prepared, of: fileInfo.id, type: type, libraryPaths: libraryPaths, claims: claims,
                stagingFolder: workFolder.appendingPathComponent("placing", isDirectory: true), placed: &placed
            )
            if claimed {
                // Keep the exact bytes the pass records, even across a kill
                // before it saves the record. Only repack a bare database or
                // one whose carried pictures now live in the phone's cache.
                let library = database.phone.library
                let installing: URL
                if prepared.strippedDatabaseURL == nil, let original = try archive() {
                    installing = original
                } else {
                    installing = try Self.repackForInstall(
                        prepared.strippedDatabaseURL ?? tempURL, id: fileInfo.id, in: workFolder
                    )
                }
                // Core copies the source date. A download (even repacked)
                // is no local choice. A hand pick dates the private copy,
                // but the pass ignores that date for already agreed bytes.
                let date = forSync ? Date(timeIntervalSince1970: 0) : now()
                try FileManager.default.setAttributes([.modificationDate: date], ofItemAtPath: installing.path)
                try await library.installReporting(from: installing)
            } else {
                carried.mergedEditsMadeMeanwhile = try await copyModuleRows(
                    fromDatabaseAt: tempURL, fileInfo: fileInfo, type: type,
                    mergingHighlights: mergingHighlights, replacingUnchangedSince: replacingUnchangedSince,
                    forSync: forSync
                )
            }
        } catch {
            placed.forEach { $0.removeIfStillHere() }
            throw error
        }

        // A failed refresh must not roll back pictures of an installed file.
        if claimed {
            await database.phone.refreshAfterChange()
            if type == .translation {
                database.phone.planMetadata.invalidate(translationID: fileInfo.id)
            }
        }
        print("Imported \(type.rawValue) module \(fileInfo.id) from SQLite")

        // Download media files the library holds for the module
        if let mediaStorage {
            switch type {
            case .notes:
                try await downloadNoteMedia(moduleId: fileInfo.id, from: mediaStorage)
            case .devotional:
                try await downloadDevotionalMedia(moduleId: fileInfo.id, from: mediaStorage)
            case .book:
                try await downloadBookMedia(moduleId: fileInfo.id, from: mediaStorage, claims: claims)
            case .commentary:
                try await downloadCommentaryMedia(moduleId: fileInfo.id, from: mediaStorage,
                                                  libraryPaths: libraryPaths, claims: claims)
            case .dictionary:
                try await downloadDictionaryMedia(moduleId: fileInfo.id, from: mediaStorage,
                                                  libraryPaths: libraryPaths, claims: claims)
            default:
                break
            }
        }
        return carried
    }

    /// The module's rows, from the database at `tempURL`, into this
    /// device's: an editable module reconciled with the copy here, any other
    /// replacing it in one transaction.
    ///
    /// Returns true if a concurrent edit forced a merge instead of replacement.
    @discardableResult
    private func copyModuleRows(
        fromDatabaseAt tempURL: URL,
        fileInfo: ModuleFileInfo,
        type: ModuleType,
        mergingHighlights: Bool,
        replacingUnchangedSince: Int64? = nil,
        forSync: Bool
    ) async throws -> Bool {
        // Editable modules need reconciliation before any local rows are removed.
        if type == .notes {
            try await importNoteModuleFromSQLite(
                fileInfo: fileInfo,
                tempURL: tempURL
            )
            return false
        }
        if type == .devotional {
            try await importDevotionalModuleFromSQLite(
                fileInfo: fileInfo,
                tempURL: tempURL
            )
            return false
        }
        if type == .highlights, mergingHighlights,
           let local = try database.getHighlightSets(forModule: fileInfo.id).first {
            try mergeHighlightSet(local, from: tempURL, forSync: forSync)
            return false
        }
        let expectedChanges = type == .highlights ? replacingUnchangedSince : nil

        // Use ATTACH DATABASE for fast bulk import
        // Use a unique alias to avoid conflicts with concurrent imports
        let dbAlias = "import_\(UUID().uuidString.prefix(8).replacingOccurrences(of: "-", with: ""))"

        do {
            // Attach before the transaction and detach after it. A source
            // queried during the copy remains locked until the commit.
            try database.writeWithoutTransaction { db in
                // Attach the module database with unique alias
                try db.execute(sql: "ATTACH DATABASE '\(tempURL.path)' AS \(dbAlias)")

                do {
                    // Wrap the actual inserts in a transaction for performance
                    try db.execute(sql: "BEGIN IMMEDIATE TRANSACTION")

                    try ModuleDatabase.requireUnclaimed(type, in: db)

                    // Asked inside the transaction, so no edit lands between
                    // the check and the rows it would erase.
                    if let expectedChanges {
                        let now = try ModuleDatabase.collectionChanges(moduleID: fileInfo.id, in: db)
                        guard now == expectedChanges else { throw EditedBeforeReplacement() }
                    }

                    // Retire the previous module inside the same transaction
                    // as the replacement. A failed source copy rolls back both.
                    try prepareModuleReplacement(
                        id: fileInfo.id, type: type,
                        filePath: fileInfo.filePath, in: db
                    )

                    try ExternalContentSearchIndex.acrossABulkImport(
                        in: db, touching: ExternalContentSearchIndex.indexes(touchedBy: type)
                    ) {
                        try copySQLiteModuleRows(
                            fileInfo: fileInfo, type: type, dbAlias: dbAlias, in: db
                        )
                    }
                    try saveImportedModuleMetadata(
                        fileInfo: fileInfo, type: type, dbAlias: dbAlias, in: db
                    )

                    try db.execute(sql: "COMMIT")
                } catch {
                    try? db.execute(sql: "ROLLBACK")
                    throw error
                }

                // Detach after transaction is complete
                try db.execute(sql: "DETACH DATABASE \(dbAlias)")
            }
        } catch {
            // Try to detach on error (may fail if attach failed)
            try? database.writeWithoutTransaction { db in
                try? db.execute(sql: "DETACH DATABASE \(dbAlias)")
            }
            if error is EditedBeforeReplacement,
               let local = try database.getHighlightSets(forModule: fileInfo.id).first {
                try mergeHighlightSet(local, from: tempURL, forSync: forSync)
                return true
            }
            throw error
        }

        if type == .translation, database.isAppDatabase {
            PlanMetaDataCache.shared.invalidate(translationID: fileInfo.id)
        }
        return false
    }

    /// A highlight set changed here after the pass found it as last agreed.
    private struct EditedBeforeReplacement: Error {}

    /// Core uses the filename as its fallback ID. Pack in a separate
    /// folder so even an ID of "picked" leaves the snapshot untouched.
    static func repackForInstall(_ database: URL, id: String, in workFolder: URL) throws -> URL {
        guard LampModuleIdentifier.isValid(id) else { throw LampLibraryError.unsafeModuleIdentifier(id) }
        let folder = workFolder.appendingPathComponent("repacked", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
        let archive = folder.appendingPathComponent("\(id).lamp")
        try LampPublishedSQLite.pack(fileAt: database, to: archive)
        return archive
    }

    /// The file a module taken in from `snapshot` goes into the library as:
    /// the very file, when it carried no media, or the module without its
    /// table, packed again in `folder`, so the library never holds the
    /// table and each picture goes up once, as itself.
    nonisolated static func libraryCopy(of snapshot: URL, carried: CarriedMediaImport, in folder: URL) throws -> URL {
        guard let stripped = carried.strippedDatabaseURL else { return snapshot }
        let packed = folder.appendingPathComponent("stripped-\(UUID().uuidString).lamp")
        try LampZlib.compress(fileAt: stripped, to: packed)
        return packed
    }

    /// The name in `url`'s folder that the volume takes for `url`'s own but
    /// that isn't it byte for byte, if one is there. Plain media names
    /// are ASCII, so case is the only way two can differ and be one file.
    nonisolated static func otherSpelling(of url: URL) -> String? {
        let name = url.lastPathComponent
        let entries = (try? FileManager.default.contentsOfDirectory(atPath: url.deletingLastPathComponent().path)) ?? []
        let key = LampBookMediaFiles.fileSystemKey(name)
        return entries.first { LampBookMediaFiles.fileSystemKey($0) == key && !LampExactID.same($0, name) }
    }

    /// Place carried media only in an unambiguous folder for this module.
    /// Include the library's names when checking for other modules of the kind.
    func placeCarriedMedia(
        _ prepared: LampModuleMedia.Prepared,
        of id: String,
        type: ModuleType,
        libraryPaths: [String],
        claims: Set<ModuleType>? = nil,
        conversionCache: ModuleMediaStorage? = nil,
        stagingFolder: URL,
        placed: inout [LampModuleMedia.Placed]
    ) throws -> LampModuleMediaReport {
        // Conversion owns the pass gate and stages in the old cache before
        // the move copies it. An independent import must pin its destination.
        let media = conversionCache ?? moduleMedia
        let destination: (String) -> URL?
        // A case-only collision would let the reader show the wrong picture.
        let isNameTaken: (URL) -> Bool = type == .commentary || type == .dictionary
            ? { Self.otherSpelling(of: $0) != nil } : { _ in false }
        switch type {
        case .book:
            let otherModules = try database.moduleIDs(otherThan: .book, claims: claims)
            destination = { path in
                guard let remotePath = try? LampSyncFolderLayout.bookMediaPath(moduleID: id, path: path) else { return nil }
                return LampBookMediaFiles.installURL(
                    forRemotePath: remotePath, folders: media.bookFolders(for:),
                    otherModules: otherModules
                )
            }
        case .commentary:
            let reads = CommentaryReads(store: database, claimed: (claims ?? database.claimedKinds).contains(.commentary))
            let commentaries = try reads.commentaryIDs()
            let ids = LampBookMediaFiles.CommentaryIDs(
                commentaries: commentaries.contains(where: { $0.utf8.elementsEqual(id.utf8) }) ? commentaries : commentaries + [id],
                remotePaths: libraryPaths
            )
            destination = { path in
                guard let remotePath = try? LampSyncFolderLayout.commentaryMediaPath(moduleID: id, filename: path)
                else { return nil }
                return LampBookMediaFiles.installURL(
                    forCommentaryRemotePath: remotePath, ids: ids,
                    folders: media.commentaryFolders(for:among:)
                )
            }
        case .dictionary:
            let reads = DictionaryReads(store: database, claimed: (claims ?? database.claimedKinds).contains(.dictionary))
            let dictionaries = try reads.dictionaryIDs()
            let ids = LampBookMediaFiles.DictionaryIDs(
                dictionaries: dictionaries.contains(where: { $0.utf8.elementsEqual(id.utf8) }) ? dictionaries : dictionaries + [id],
                remotePaths: libraryPaths
            )
            destination = { path in
                guard let remotePath = try? LampSyncFolderLayout.dictionaryMediaPath(moduleID: id, filename: path)
                else { return nil }
                return LampBookMediaFiles.installURL(
                    forDictionaryRemotePath: remotePath, ids: ids,
                    folders: media.dictionaryFolders(for:among:)
                )
            }
        default:
            destination = { _ in nil }
        }
        return try LampModuleMedia.place(
            prepared, destination: destination, isNameTaken: isNameTaken,
            placement: LampExclusivePlacement(stagingFolder: stagingFolder), placed: &placed
        )
    }

    /// Refuses an import this device hasn't `bytes` free for, beside
    /// `folder`, with room to spare, where the volume says how much it has.
    nonisolated static func requireFreeSpace(_ bytes: Int64, at folder: URL, here: String) throws {
        let values = try? folder.resourceValues(forKeys: [.volumeAvailableCapacityForImportantUsageKey])
        if let available = values?.volumeAvailableCapacityForImportantUsage, available < bytes + (64 << 20) {
            throw ModuleSyncError.importFailed(
                "There isn't enough free space on \(here) to take in this module and its pictures."
            )
        }
    }

    /// Copies a commentary module's units, with the footnote text a module
    /// carries for search; one from before it gets its text written here. A
    /// standalone module's units are named for it (`standaloneModuleId`),
    /// having no module of their own.
    static func copyCommentaryUnits(
        from dbAlias: String,
        standaloneModuleId: String?,
        in db: Database
    ) throws {
        let carriesFootnotesText = try Row.fetchAll(db, sql: "PRAGMA \(dbAlias).table_info(commentary_units)")
            .contains { ($0["name"] as String?) == "footnotes_text" }
        let lastRowid = try Int64.fetchOne(db, sql: "SELECT max(rowid) FROM commentary_units") ?? 0
        try copyCompiled(
            "commentary_units", of: .commentary, from: dbAlias,
            filling: standaloneModuleId == nil ? [:] : [
                "id": ":module || ':' || id", "module_id": ":module",
                // The parent named as its unit now is; none stays none.
                "parent_id": ":module || ':' || parent_id",
            ],
            arguments: ["module": standaloneModuleId], in: db
        )
        if !carriesFootnotesText {
            try CommentaryFootnoteSearchText.fill(in: db, after: lastRowid)
        }
    }

    /// Copies a commentary volume's front-matter sections, where it has
    /// them: one built before core's step 4 has no such table, and a 2.2
    /// volume's is empty. A series file's rows are named for the module
    /// they're installed as, as its units are, and so is the parent each
    /// names.
    static func copyCommentaryFrontMatter(
        from dbAlias: String,
        standaloneModuleId: String?,
        in db: Database
    ) throws {
        let present = try Bool.fetchOne(db, sql: """
            SELECT EXISTS (SELECT 1 FROM \(dbAlias).sqlite_master WHERE type = 'table' AND name = 'commentary_front_matter')
            """) ?? false
        guard present else { return }
        try copyCompiled(
            "commentary_front_matter", of: .commentary, from: dbAlias,
            filling: standaloneModuleId == nil ? [:] : [
                "id": ":module || ':' || id", "module_id": ":module",
                "parent_id": ":module || ':' || parent_id",
            ],
            order: "rowid",
            arguments: ["module": standaloneModuleId], in: db
        )
    }

    /// Copies a dictionary's articles, where it has them: one compiled before
    /// core's lexicon 3.1 has no such table, and a 3.0 or earlier one an
    /// empty one. Each row names its module, as its entries do.
    static func copyDictionaryArticles(from dbAlias: String, in db: Database) throws {
        let present = try Bool.fetchOne(db, sql: """
            SELECT EXISTS (SELECT 1 FROM \(dbAlias).sqlite_master WHERE type = 'table' AND name = 'dictionary_articles')
            """) ?? false
        guard present else { return }
        try copyCompiled("dictionary_articles", of: .dictionary, from: dbAlias, order: "rowid", in: db)
    }

    /// A dictionary's own account of its publication, kept beside its
    /// entry in `modules`.
    static let dictionaryBibliography = ["editor", "publisher", "year", "isbn", "language"]

    /// Copies one table of an attached module: every column it shares with
    /// this database's `destination`, so a column both have arrives without
    /// a list to edit, less those this database numbers itself
    /// (`excluding`), and with `filling` giving, as SQL over the source row,
    /// the columns this database sets for itself. Named arguments in
    /// `filling` and `filter` bind from `arguments`.
    private static func copyRows(
        from alias: String,
        table: String,
        into destination: String,
        excluding: Set<String> = [],
        filling: [String: String] = [:],
        filter: String? = nil,
        order: String? = nil,
        arguments: [String: (any DatabaseValueConvertible)?] = [:],
        in db: Database
    ) throws {
        func columns(_ schema: String, _ table: String) throws -> [String] {
            try Row.fetchAll(db, sql: "PRAGMA \(schema).table_info(\(table))").compactMap { $0["name"] as String? }
        }
        let held = Set(try columns("main", destination))
        let shared = try columns(alias, table).filter {
            held.contains($0) && !excluding.contains($0) && filling[$0] == nil
        }
        let filled = filling.sorted { $0.key < $1.key }
        let sql = """
            INSERT INTO \(destination) (\((shared + filled.map(\.key)).joined(separator: ", ")))
            SELECT \((shared + filled.map(\.value)).joined(separator: ", "))
            FROM \(alias).\(table)
            \(filter.map { "WHERE \($0)" } ?? "")
            \(order.map { "ORDER BY \($0)" } ?? "")
            """
        // Only the arguments the statement names: SQLite refuses others.
        let named = arguments.filter { sql.contains(":\($0.key)") }
        try db.execute(sql: sql, arguments: StatementArguments(named))
    }

    /// `copyRows` for a table core says a compiled module holds, into where
    /// `CompiledModuleLanding` says this database keeps it.
    static func copyCompiled(
        _ table: String,
        of kind: ModuleType,
        from alias: String,
        filling: [String: String] = [:],
        filter: String? = nil,
        order: String? = nil,
        arguments: [String: (any DatabaseValueConvertible)?] = [:],
        in db: Database
    ) throws {
        guard let landing = CompiledModuleLanding.table(table, of: kind) else {
            throw ModuleSyncError.importFailed("No place here for a \(kind.rawValue) module's \(table)")
        }
        try ModuleDatabase.requireUnclaimed(kind, in: db)
        try copyRows(
            from: alias, table: table, into: landing.destination,
            excluding: Set(landing.notKept.keys), filling: filling, filter: filter, order: order,
            arguments: arguments, in: db
        )
    }

    /// Copy one validated source into the caller's active transaction.
    private func copySQLiteModuleRows(
        fileInfo: ModuleFileInfo,
        type: ModuleType,
        dbAlias: String,
        in db: Database
    ) throws {
        // Import based on module type
        switch type {
        case .dictionary:
            // Copy dictionary entries, with the search text a compiled module
            // carries; one from before it gets its text written here.
            try Self.copyCompiled("dictionary_entries", of: .dictionary, from: dbAlias, in: db)
            try DictionarySearchText.fill(in: db, moduleId: fileInfo.id)
            try Self.copyDictionaryArticles(from: dbAlias, in: db)

        case .commentary:
            // Check which schema the source database uses
            let commTables = try Row.fetchAll(db, sql: "SELECT name FROM \(dbAlias).sqlite_master WHERE type IN ('table', 'view')")
            let commTableNames = commTables.compactMap { $0["name"] as String? }

            let now = Int(Date().timeIntervalSince1970)
            let filePath = "\(fileInfo.id).lamp"

            if commTableNames.contains("series_meta") {
                // Standalone commentary module with series_meta table
                // First, import or update the series metadata
                if let seriesRow = try Row.fetchOne(db, sql: "SELECT * FROM \(dbAlias).series_meta LIMIT 1") {
                    let seriesId: String = seriesRow["id"]
                    let metadataName: String? = seriesRow["name"]
                    let seriesName = metadataName ?? seriesId
                    let seriesAbbrev: String? = seriesRow["abbreviation"]

                    // Update shared series metadata without deleting
                    // other modules' foreign-key references.
                    try db.execute(sql: """
                        INSERT INTO commentary_series
                        (id, name, abbreviation, description, editor, publisher, testament, language, website,
                         editor_preface_json, introduction_json, abbreviations_json, bibliography_json, volumes_json)
                        SELECT id, name, abbreviation, description, editor, publisher, testament, language, website,
                               editor_preface_json, introduction_json, abbreviations_json, bibliography_json, volumes_json
                        FROM \(dbAlias).series_meta
                        WHERE id = ?
                        ON CONFLICT(id) DO UPDATE SET
                            name = excluded.name,
                            abbreviation = excluded.abbreviation,
                            description = excluded.description,
                            editor = excluded.editor,
                            publisher = excluded.publisher,
                            testament = excluded.testament,
                            language = excluded.language,
                            website = excluded.website,
                            editor_preface_json = excluded.editor_preface_json,
                            introduction_json = excluded.introduction_json,
                            abbreviations_json = excluded.abbreviations_json,
                            bibliography_json = excluded.bibliography_json,
                            volumes_json = excluded.volumes_json
                        """, arguments: [seriesId])

                    // Create module record linked to series
                    // Get book info for module name, use series name for description
                    let bookRow = try Row.fetchOne(db, sql: "SELECT title, author FROM \(dbAlias).commentary_books LIMIT 1")
                    let moduleName = try CommentaryRows.moduleName(
                        bookTitle: bookRow?["title"], seriesName: metadataName, schema: dbAlias, in: db
                    )
                    let bookAuthor: String? = bookRow?["author"]

                    try db.execute(sql: """
                        INSERT OR REPLACE INTO modules
                        (id, type, name, description, author, file_path, file_hash, last_synced, is_editable, series_id, created_at, updated_at)
                        VALUES (?, 'commentary', ?, ?, ?, ?, ?, ?, 0, ?, ?, ?)
                        """, arguments: [fileInfo.id, moduleName, seriesName, bookAuthor, filePath, fileInfo.fileHash, now, seriesId, now, now])

                    // Copy commentary books (standalone format - no module_id, series_full, series_abbrev columns)
                    // Use series info from series_meta instead
                    try Self.copyCompiled(
                        "commentary_books", of: .commentary, from: dbAlias,
                        filling: [
                            "id": ":module || ':' || book_number", "module_id": ":module",
                            "series_full": ":seriesFull", "series_abbrev": ":seriesAbbrev",
                        ],
                        arguments: ["module": fileInfo.id, "seriesFull": seriesName, "seriesAbbrev": seriesAbbrev],
                        in: db
                    )

                    // Copy commentary units (standalone format - no module_id column)
                    try Self.copyCommentaryUnits(from: dbAlias, standaloneModuleId: fileInfo.id, in: db)
                    try Self.copyCommentaryFrontMatter(from: dbAlias, standaloneModuleId: fileInfo.id, in: db)
                }
            } else {
                // Traditional format with module_id in tables
                // First create the module record
                let bookRow = try Row.fetchOne(db, sql: "SELECT title, author, series_full, series_abbrev FROM \(dbAlias).commentary_books LIMIT 1")
                let bookTitle: String = bookRow?["title"] ?? "Unknown"
                let bookAuthor: String? = bookRow?["author"]
                let seriesFull: String? = bookRow?["series_full"]
                let seriesAbbrev: String? = bookRow?["series_abbrev"]

                try db.execute(sql: """
                    INSERT OR REPLACE INTO modules
                    (id, type, name, description, author, file_path, file_hash, last_synced, is_editable, series_full, series_abbrev, created_at, updated_at)
                    VALUES (?, 'commentary', ?, ?, ?, ?, ?, ?, 0, ?, ?, ?, ?)
                    """, arguments: [fileInfo.id, bookTitle, seriesFull, bookAuthor, filePath, fileInfo.fileHash, now, seriesFull, seriesAbbrev, now, now])

                // Copy commentary book metadata
                try Self.copyCompiled("commentary_books", of: .commentary, from: dbAlias, in: db)

                // Copy commentary units
                try Self.copyCommentaryUnits(from: dbAlias, standaloneModuleId: nil, in: db)
                try Self.copyCommentaryFrontMatter(from: dbAlias, standaloneModuleId: nil, in: db)
            }

        case .book:
            try Self.copyCompiled(
                "book_modules", of: .book, from: dbAlias,
                filter: "id = :module", arguments: ["module": fileInfo.id], in: db
            )
            // Compiler/bundler output stores parents before children.
            // Preserve that order so the self-referencing FK is valid.
            try Self.copyCompiled(
                "book_sections", of: .book, from: dbAlias,
                filter: "module_id = :module", order: "rowid", arguments: ["module": fileInfo.id], in: db
            )

        case .notes, .devotional:
            // Taken in as records and reconciled with what is here
            // (`importNoteModuleFromSQLite`, `importDevotionalModuleFromSQLite`),
            // never copied: a copy naming its own columns is how a column
            // nobody listed goes missing.
            throw ModuleSyncError.importFailed("Editable modules require reconciliation")

        case .plan:
            // Check if this is a plan database with plan_meta and days tables
            let tables = try Row.fetchAll(db, sql: "SELECT name FROM \(dbAlias).sqlite_master WHERE type IN ('table', 'view')")
            let tableNames = tables.compactMap { $0["name"] as String? }

            if tableNames.contains("plan_meta") && tableNames.contains("days") {
                // Compact plan schema with plan_meta, days tables
                let now = Int(Date().timeIntervalSince1970)
                let filePath = "\(fileInfo.id).lamp"

                // Get plan ID from plan_meta
                guard let metaRow = try Row.fetchOne(db, sql: "SELECT id FROM \(dbAlias).plan_meta LIMIT 1"),
                      let planId: String = metaRow["id"] else {
                    throw ModuleSyncError.importFailed("Could not read plan ID from plan_meta")
                }

                // Copy plan metadata
                try db.execute(sql: """
                    INSERT INTO plans (id, name, description, author, full_description, duration, readings_per_day,
                        file_path, file_hash, last_synced, created_at, updated_at)
                    SELECT id, name, description, author, full_description, duration, readings_per_day,
                        ?, ?, ?, ?, ?
                    FROM \(dbAlias).plan_meta
                    """, arguments: [filePath, fileInfo.fileHash, now, now, now])

                // Copy plan days
                try db.execute(sql: """
                    INSERT INTO plan_days (plan_id, day, readings_json)
                    SELECT ?, day, readings_json
                    FROM \(dbAlias).days
                    """, arguments: [planId])
            } else if tableNames.contains("plans") && tableNames.contains("plan_days") {
                // Both compiled plans and full GRDB exports use these content
                // columns. The local installation owns its path and revision.
                try Self.copyCompiled(
                    "plans", of: .plan, from: dbAlias,
                    filling: [
                        "file_path": ":filePath", "file_hash": ":hash", "last_synced": ":now",
                        "created_at": ":now", "updated_at": ":now",
                    ],
                    arguments: [
                        "filePath": "\(fileInfo.id).lamp", "hash": fileInfo.fileHash,
                        "now": Int(Date().timeIntervalSince1970),
                    ],
                    in: db
                )
                try Self.copyCompiled("plan_days", of: .plan, from: dbAlias, in: db)
            } else {
                throw ModuleSyncError.importFailed("Unknown plan database schema")
            }

        case .highlights:
            // Check if this is a highlight database with highlight_meta and highlights tables
            let tables = try Row.fetchAll(db, sql: "SELECT name FROM \(dbAlias).sqlite_master WHERE type IN ('table', 'view')")
            let tableNames = tables.compactMap { $0["name"] as String? }

            if tableNames.contains("highlight_meta") && tableNames.contains("highlights") {
                let now = Int(Date().timeIntervalSince1970)
                let filePath = "\(fileInfo.id).lamp"

                // Gethighlight set metadata
                guard let metaRow = try Row.fetchOne(db, sql: "SELECT * FROM \(dbAlias).highlight_meta LIMIT 1"),
                      let fileSetId: String = metaRow["id"],
                      let setName: String = metaRow["name"],
                      let translationId: String = metaRow["translation_id"] else {
                    throw ModuleSyncError.importFailed("Could not read highlight metadata")
                }
                // The set the file says it is. One written before sets said
                // so carries the module's id instead, and only then is the
                // Mac's default set read back as the Mac reads it, colon and
                // all: a set named otherwise than its module was named so.
                let setId = fileSetId == fileInfo.id
                    ? LampLibrary.canonicalHighlightSetID(fileSetId, translationID: translationId)
                    : fileSetId

                // Create module if not exists
                try db.execute(sql: """
                    INSERT OR REPLACE INTO modules (id, type, name, description, file_path, file_hash, last_synced, is_editable, created_at, updated_at)
                    VALUES (?, 'highlights', ?, ?, ?, ?, ?, 1, ?, ?)
                    """, arguments: [fileInfo.id, setName, metaRow["description"] as String?, filePath, fileInfo.fileHash, now, now, now])

                // Copy highlight set metadata. A set that gives no times is
                // stamped with its arrival here, which the deletion ledger
                // reads as when it was saved here.
                try Self.copyCompiled(
                    "highlight_meta", of: .highlights, from: dbAlias,
                    filling: [
                        "id": ":set",
                        "module_id": ":module",
                        "created": "COALESCE(created, :now)",
                        "last_modified": "COALESCE(last_modified, :now)",
                    ],
                    arguments: ["set": setId, "module": fileInfo.id, "now": now], in: db
                )

                // Copy highlights
                try Self.copyCompiled(
                    "highlights", of: .highlights, from: dbAlias,
                    filling: ["set_id": ":set"], arguments: ["set": setId], in: db
                )

                // Copy themes if table exists, each keyed by its set, colour
                // and style
                if tableNames.contains("highlight_themes") {
                    try Self.copyCompiled(
                        "highlight_themes", of: .highlights, from: dbAlias,
                        filling: [
                            "id": ":set || '_' || upper(COALESCE(color, '')) || '_' || COALESCE(style, 0)",
                            "set_id": ":set",
                            "color": "upper(COALESCE(color, ''))",
                            "style": "COALESCE(style, 0)",
                            "name": "COALESCE(name, '')",
                        ],
                        arguments: ["set": setId], in: db
                    )
                }
            } else if tableNames.contains("highlight_sets") && tableNames.contains("highlights") {
                // Full GRDB schema - copy directly. Only an import by hand
                // reaches here: core's compiler and this app's export both
                // write highlight_meta. Unlike that branch, this makes no
                // `modules` row, so a pass could not claim what it brought.
                try db.execute(sql: """
                    INSERT INTO highlight_sets (id, module_id, name, description, translation_id, created, last_modified)
                    SELECT id, module_id, name, description, translation_id, created, last_modified
                    FROM \(dbAlias).highlight_sets
                    """)
                try db.execute(sql: """
                    INSERT INTO highlights (id, set_id, ref, sc, ec, style, color)
                    SELECT id, set_id, ref, sc, ec, style, color
                    FROM \(dbAlias).highlights
                    """)
            } else {
                throw ModuleSyncError.importFailed("Unknown highlights database schema")
            }

        case .quiz:
            // Copy quiz module metadata
            try Self.copyCompiled("quiz_modules", of: .quiz, from: dbAlias, in: db)

            // Copy quiz questions
            try Self.copyCompiled("quiz_questions", of: .quiz, from: dbAlias, in: db)

        case .translation:
            // Check which schema the source database uses
            let tables = try Row.fetchAll(db, sql: "SELECT name FROM \(dbAlias).sqlite_master WHERE type IN ('table', 'view')")
            let tableNames = tables.compactMap { $0["name"] as String? }

            // Check which schema the source database uses
            let hasTranslationsTable = tableNames.contains("translations")
            let hasVersesTable = tableNames.contains("verses")

            if hasTranslationsTable {
                // New GRDB schema - copy directly
                // Always set is_bundled=0 since synced translations are user-imported, not bundled
                try Self.copyRows(
                    from: dbAlias, table: "translations", into: "translations",
                    filling: [
                        "last_synced": ":now", "is_bundled": "0", "created_at": ":now", "updated_at": ":now",
                    ],
                    arguments: ["now": Int(Date().timeIntervalSince1970)], in: db
                )

                // Copy translation books (if table exists)
                if tableNames.contains("translation_books") {
                    try Self.copyRows(from: dbAlias, table: "translation_books", into: "translation_books", in: db)
                }

                // Copy translation verses and headings, numbered here
                for table in ["translation_verses", "translation_headings"] where tableNames.contains(table) {
                    try Self.copyRows(from: dbAlias, table: table, into: table, excluding: ["id"], in: db)
                }
            } else if tableNames.contains("translation_meta") && hasVersesTable {
                // Compact schema with translation_meta, books, verses, headings tables
                // This matches the schema used by the translation export tool
                // In compact schema, translation_id is not repeated in every table

                let now = Int(Date().timeIntervalSince1970)
                let filePath = "\(fileInfo.id).lamp"

                // Get translation ID from translation_meta
                guard let metaRow = try Row.fetchOne(db, sql: "SELECT id FROM \(dbAlias).translation_meta LIMIT 1"),
                      let translationId: String = metaRow["id"] else {
                    throw ModuleSyncError.importFailed("Could not read translation ID from translation_meta")
                }

                // Copy translation metadata from translation_meta
                // Source table has content columns; we add app-specific columns ourselves
                try Self.copyCompiled(
                    "translation_meta", of: .translation, from: dbAlias,
                    filling: [
                        "file_path": ":filePath", "file_hash": ":hash", "last_synced": ":now",
                        "is_bundled": "0", "created_at": ":now", "updated_at": ":now",
                    ],
                    arguments: ["filePath": filePath, "hash": fileInfo.fileHash, "now": now], in: db
                )

                // Copy books - compact schema: id=book_number, book_id=book_id string
                if tableNames.contains("books") {
                    try Self.copyCompiled(
                        "books", of: .translation, from: dbAlias,
                        filling: [
                            "id": ":translation || ':' || id", "translation_id": ":translation", "book_number": "id",
                        ],
                        arguments: ["translation": translationId], in: db
                    )
                }

                // Copy verses and headings - compact schema doesn't have a
                // translation_id column
                for table in ["verses", "headings"] where tableNames.contains(table) {
                    try Self.copyCompiled(
                        table, of: .translation, from: dbAlias,
                        filling: ["translation_id": ":translation"],
                        arguments: ["translation": translationId], in: db
                    )
                }

                print("Imported translation from compact schema")
            } else {
                throw ModuleSyncError.importFailed("Unknown translation database schema. Tables found: \(tableNames)")
            }
        }
    }

    /// Save registry metadata before the row-copy transaction commits, so a
    /// failed metadata write also restores the previous module and its rows.
    private func saveImportedModuleMetadata(
        fileInfo: ModuleFileInfo,
        type: ModuleType,
        dbAlias: String,
        in db: Database
    ) throws {
        let id = fileInfo.id
        let filePath = "\(id).lamp"
        let now = Int(Date().timeIntervalSince1970)
        switch type {
        case .dictionary:
            var name = id
            var description: String?
            var author: String?
            var version: String?
            var keyType: String?
            var seriesFull: String?
            var seriesAbbrev: String?
            var bibliography: [(any DatabaseValueConvertible)?] = Self.dictionaryBibliography.map { _ in nil }
            do {
                let tables = Set(try String.fetchAll(
                    db, sql: "SELECT name FROM \(dbAlias).sqlite_master WHERE type IN ('table', 'view')"
                ))
                let table = tables.contains("module_meta") ? "module_meta"
                    : (tables.contains("module_metadata") ? "module_metadata" : nil)
                if let table, let row = try Row.fetchOne(
                    db, sql: "SELECT * FROM \(dbAlias).\(table) WHERE id = ?",
                    arguments: [id]
                ) {
                    name = row["name"] ?? id
                    description = row["description"]
                    author = row["author"]
                    version = row["version"]
                    keyType = row["key_type"]
                    seriesFull = row["series_full"]
                    seriesAbbrev = row["series_abbrev"]
                    bibliography = Self.dictionaryBibliography.map { row[$0] as DatabaseValue? }
                }
            } catch {
                print("Could not read module metadata from source database for dictionary: \(error)")
            }
            try Module(
                id: id, type: .dictionary, name: name,
                description: description, author: author, version: version,
                filePath: filePath, fileHash: fileInfo.fileHash,
                lastSynced: now, isEditable: false, keyType: keyType,
                seriesFull: seriesFull, seriesAbbrev: seriesAbbrev
            ).save(db)
            // What else the dictionary says of itself, where it says it.
            try db.execute(
                sql: "UPDATE modules SET "
                    + Self.dictionaryBibliography.map { "\($0) = ?" }.joined(separator: ", ")
                    + " WHERE id = ?",
                arguments: StatementArguments(bibliography + [id])
            )

        case .book:
            var name = id
            var description: String?
            var author: String?
            var version: String?
            var isEditable = false
            do {
                if let row = try Row.fetchOne(
                    db,
                    sql: "SELECT title, description, author, version, is_editable "
                        + "FROM \(dbAlias).book_modules WHERE id = ?",
                    arguments: [id]
                ) {
                    name = row["title"] ?? id
                    description = row["description"]
                    author = row["author"]
                    version = row["version"]
                    let editable: Int = row["is_editable"] ?? 0
                    isEditable = editable != 0
                }
            } catch {
                print("Could not read book metadata from source database: \(error)")
            }
            try Module(
                id: id, type: .book, name: name,
                description: description, author: author, version: version,
                filePath: filePath, fileHash: fileInfo.fileHash,
                lastSynced: now, isEditable: isEditable
            ).save(db)

        default:
            break
        }
    }

    private func prepareModuleReplacement(
        id: String,
        type: ModuleType,
        filePath: String,
        in db: Database
    ) throws {
        switch type {
        case .translation:
            try db.execute(sql: "DELETE FROM translation_headings WHERE translation_id = ?", arguments: [id])
            try db.execute(sql: "DELETE FROM translation_verses WHERE translation_id = ?", arguments: [id])
            try db.execute(sql: "DELETE FROM translation_books WHERE translation_id = ?", arguments: [id])
            try db.execute(sql: "DELETE FROM translations WHERE id = ?", arguments: [id])

        case .commentary:
            let oldSeriesID = try ModuleRegistry.oldModule(id: id, excluding: [], in: db)?.seriesId
            let seriesMemberCount = try oldSeriesID.flatMap { seriesID in
                try Int.fetchOne(
                    db,
                    sql: "SELECT COUNT(*) FROM modules WHERE series_id = ?",
                    arguments: [seriesID]
                )
            } ?? 0
            try ModuleDatabase.deleteAllEntriesForModule(moduleId: id, in: db)
            try db.execute(sql: "DELETE FROM sync_pending_module_conflicts WHERE module_id = ?", arguments: [id])
            try db.execute(sql: "DELETE FROM sync_pending_module_publications WHERE module_id = ?", arguments: [id])
            _ = try Module.deleteOne(db, key: id)
            if let oldSeriesID, seriesMemberCount <= 1 {
                try db.execute(sql: "DELETE FROM commentary_series WHERE id = ?", arguments: [oldSeriesID])
            }

        case .dictionary, .book:
            if try ModuleRegistry.oldModule(id: id, excluding: [], in: db) == nil {
                try Module(
                    id: id, type: type, name: id, filePath: filePath,
                    fileHash: nil, isEditable: false
                ).insert(db)
            }
            try ModuleDatabase.deleteAllEntriesForModule(moduleId: id, in: db)

        case .plan:
            try db.execute(sql: "DELETE FROM plan_days WHERE plan_id = ?", arguments: [id])
            try db.execute(sql: "DELETE FROM plans WHERE id = ?", arguments: [id])
            try ModuleDatabase.deleteAllEntriesForModule(moduleId: id, in: db)

        case .highlights, .quiz:
            try ModuleDatabase.deleteAllEntriesForModule(moduleId: id, in: db)

        case .notes, .devotional:
            throw ModuleSyncError.importFailed("Editable modules require reconciliation")
        }
    }

    private func importNoteModuleFromSQLite(
        fileInfo: ModuleFileInfo,
        tempURL: URL
    ) async throws {
        let remoteQueue = try DatabaseQueue(path: tempURL.path)
        let (fetched, carriesMedia) = try await remoteQueue.read { db in
            (try NoteEntry.fetchAll(db),
             try db.columns(in: "note_entries").contains { $0.name == "media_json" })
        }
        // Searched as a note here is searched, footnotes and all: a file's
        // search text is its writer's, and core's leaves footnotes out.
        let isCollection = fileInfo.id == LampSyncLocalDeletion.notesCollectionID
        let remoteEntries = fetched.map { entry in
            var entry = entry
            entry.searchText = NoteEntry.searchText(content: entry.content, footnotes: entry.footnotes)
            // Named as a note here is named, as the Mac names it: a note that
            // won the merge would otherwise keep the name an older device
            // gave it, and match nothing in the ledger.
            if isCollection { entry.id = NoteEntry.panelID(moduleId: fileInfo.id, verseId: entry.verseId) }
            return entry
        }
        let metadata = try await editableModuleMetadata(
            id: fileInfo.id, type: .notes,
            hash: fileInfo.fileHash, tempURL: tempURL
        )
        let mergeResult = try database.writePersonal(.notes) { db in
            // One note a verse: one twice under two names keeps its newest,
            // where the merge, keying by verse, would keep whichever came
            // first; within one second, by the exact time each was saved.
            let saved = Dictionary(try Row.fetchAll(db, sql: """
                SELECT item_key, present_since FROM personal_sync_ledger
                WHERE kind = ? AND present_since IS NOT NULL
                """, arguments: [LampPersonalItemKind.note.rawValue]).map {
                    (LampExactID($0["item_key"]), $0["present_since"] as Int64)
                }, uniquingKeysWith: max)
            let localEntries = Dictionary(
                grouping: try NoteEntry.filter(Column("module_id") == fileInfo.id).fetchAll(db), by: \.verseId
            ).values.compactMap { copies in
                copies.max {
                    ($0.lastModified ?? 0, saved[LampExactID($0.id)] ?? 0)
                        < ($1.lastModified ?? 0, saved[LampExactID($1.id)] ?? 0)
                }
            }
            let result = mergeNoteEntries(
                local: localEntries,
                cloud: carriesMedia ? remoteEntries : Self.keepingLocalMedia(remoteEntries, from: localEntries),
                moduleId: fileInfo.id,
                deletions: try ModuleDatabase.personalDeletionLedger(in: db)
            )
            try saveEditableReconciliation(
                in: db, module: metadata, type: .notes,
                entries: result.entriesToSave, conflicts: result.conflicts,
                key: { $0.id }, keptLocal: result.needsPublish
            )
            return result
        }
        try await reloadPendingModuleConflicts()

        print(
            "[NoteSync] SQLite merge: \(mergeResult.cloudMergeCount) remote, "
            + "\(mergeResult.localKeptCount) local, \(mergeResult.conflicts.count) conflicts"
        )
    }

    private func importDevotionalModuleFromSQLite(
        fileInfo: ModuleFileInfo,
        tempURL: URL
    ) async throws {
        let remoteQueue = try DatabaseQueue(path: tempURL.path)
        let fetched = try await remoteQueue.read { db in
            try DevotionalEntry.fetchAll(db)
        }
        // Searched as a writing here is searched: a file's search text is
        // its writer's, and core's is built differently.
        let remoteEntries = fetched.map { entry in
            var entry = entry
            if let devotional = entry.toDevotional() { entry.searchText = devotional.searchText }
            return entry
        }
        let metadata = try await editableModuleMetadata(
            id: fileInfo.id, type: .devotional,
            hash: fileInfo.fileHash, tempURL: tempURL
        )
        let mergeResult = try database.writePersonal(.devotional) { db in
            let localEntries = try DevotionalEntry
                .filter(Column("module_id") == fileInfo.id)
                .fetchAll(db)
            let result = try mergeDevotionalEntries(
                local: localEntries, cloud: remoteEntries, moduleId: fileInfo.id,
                deletions: try ModuleDatabase.personalDeletionLedger(in: db)
            )
            try saveEditableReconciliation(
                in: db, module: metadata, type: .devotional,
                entries: result.entriesToSave, conflicts: result.conflicts,
                key: { $0.id }, keptLocal: result.needsPublish
            )
            return result
        }
        try await reloadPendingModuleConflicts()

        print(
            "[DevotionalSync] SQLite merge: \(mergeResult.cloudMergeCount) remote, "
            + "\(mergeResult.localKeptCount) local, \(mergeResult.conflicts.count) conflicts"
        )
    }

    private func saveEditableReconciliation<Entry: PersistableRecord, Conflict: Encodable>(
        in db: Database,
        module: Module,
        type: ModuleType,
        entries: [Entry],
        conflicts: [Conflict],
        key: (Conflict) -> String,
        keptLocal: Bool
    ) throws {
        let encoded = try conflicts.map { (key($0), try JSONEncoder().encode($0)) }
        try ModuleDatabase.requireUnclaimedModule(module.id, in: db)
        try module.save(db)
        try ModuleDatabase.deleteAllEntriesForModule(moduleId: module.id, in: db)
        for entry in entries { try entry.insert(db) }
        if keptLocal {
            try db.execute(sql: """
                INSERT OR REPLACE INTO sync_pending_module_publications (module_id, type)
                VALUES (?, ?)
                """, arguments: [module.id, type.rawValue])
        }
        try db.execute(sql: """
            DELETE FROM sync_pending_module_conflicts WHERE module_id = ? AND type = ?
            """, arguments: [module.id, type.rawValue])
        for (entryKey, payload) in encoded {
            try db.execute(sql: """
                INSERT INTO sync_pending_module_conflicts (module_id, type, entry_key, payload)
                VALUES (?, ?, ?, ?)
                """, arguments: [module.id, type.rawValue, entryKey, payload])
        }
    }

    /// Another copy of a highlight set taken into the one here, highlight by
    /// highlight, as the Mac takes it: each highlight not here is added,
    /// unless the deletion ledger says it was deleted, and none here is taken
    /// away for being missing there. A highlight is a small thing on its own,
    /// and a set kept or replaced whole lost whichever side's new highlights
    /// the other copy lacked. The ledger is what keeps the union from
    /// bringing back a deletion, so a sync checks it first; a file taken in
    /// by hand doesn't, and what it brings counts as saved here.
    ///
    /// The set's name and description, and each theme's, go to whichever
    /// copy was changed last.
    private func mergeHighlightSet(_ local: HighlightSet, from tempURL: URL, forSync: Bool) throws {
        let (meta, highlights, themes) = try DatabaseQueue(path: tempURL.path).read { db in
            let tables = try String.fetchSet(db, sql: "SELECT name FROM sqlite_master WHERE type = 'table'")
            return (
                try Row.fetchOne(db, sql: "SELECT * FROM highlight_meta LIMIT 1"),
                try Row.fetchAll(db, sql: "SELECT ref, sc, ec, style, color FROM highlights"),
                tables.contains("highlight_themes")
                    ? try Row.fetchAll(db, sql: "SELECT color, style, name, description FROM highlight_themes")
                    : []
            )
        }
        try database.writePersonal(.highlights) { db in
            let ledger = try ModuleDatabase.personalDeletionLedger(in: db)
            let incomingModified: Int? = meta?["last_modified"]
            // This copy predates the set's deletion; the set here was made again since.
            if forSync, ledger.isDeleted(.highlightSet, local.id, itemModified: incomingModified) { return }
            let incomingIsNewer = (incomingModified ?? 0) > local.lastModified

            if incomingIsNewer, let meta, let name: String = meta["name"] {
                try ModuleDatabase.requireUnclaimedModule(local.moduleId, in: db)
                try db.execute(sql: """
                    UPDATE highlight_sets SET name = ?, description = ?, last_modified = ? WHERE id = ?
                    """, arguments: [name, meta["description"] as String?, incomingModified, local.id])
                try db.execute(sql: "UPDATE modules SET name = ?, description = ? WHERE id = ?",
                               arguments: [name, meta["description"] as String?, local.moduleId])
            }

            for row in highlights {
                var entry = HighlightEntry(setId: local.id, ref: row["ref"], sc: row["sc"], ec: row["ec"])
                entry.style = row["style"] ?? 0
                entry.color = Self.normalizedHighlightColor(row["color"])
                guard entry.sc >= 0, entry.ec > entry.sc else { continue }
                let key = ModuleDatabase.ledgerKey(entry)
                if forSync, ledger.isDeleted(.highlight, key, itemModified: nil) { continue }
                let here = try Bool.fetchOne(db, sql: """
                    SELECT EXISTS(
                        SELECT 1 FROM highlights
                        WHERE set_id = ? AND ref = ? AND sc = ? AND ec = ? AND style = ?
                          AND COALESCE(color, '') = COALESCE(?, '')
                    )
                    """, arguments: [entry.setId, entry.ref, entry.sc, entry.ec, entry.style, entry.color]) ?? false
                if here { continue }
                try entry.insert(db)
                if !forSync { try ModuleDatabase.recordPersonalPresence(db, .highlight, key) }
            }

            for row in themes {
                let theme = HighlightTheme(
                    setId: local.id, color: row["color"] ?? "", style: row["style"] ?? 0,
                    name: row["name"] ?? "", description: row["description"]
                )
                let key = ModuleDatabase.ledgerKey(theme)
                if forSync, ledger.isDeleted(.highlightTheme, key, itemModified: nil) { continue }
                if try HighlightTheme.exists(db, key: theme.id) {
                    if incomingIsNewer { try theme.update(db) }
                } else {
                    try theme.insert(db)
                }
                if !forSync { try ModuleDatabase.recordPersonalPresence(db, .highlightTheme, key) }
            }
        }
    }

    /// A highlight's colour as the Mac keys it: hex without its `#`, in
    /// capitals, and anything else as it came.
    static func normalizedHighlightColor(_ color: String?) -> String? {
        guard var color else { return nil }
        if color.hasPrefix("#") { color.removeFirst() }
        let isHex = [6, 8].contains(color.count) && color.allSatisfy(\.isHexDigit)
        return isHex ? color.uppercased() : color
    }

    private func editableModuleMetadata(
        id: String, type: ModuleType, hash: String?, tempURL: URL
    ) async throws -> Module {
        guard type == .notes || type == .devotional else {
            throw ModuleSyncError.importFailed("Expected editable SQLite module")
        }
        var name = id
        var description: String?
        var author: String?
        var version: String?
        var isEditable = true

        do {
            var config = Configuration()
            config.readonly = true
            let source = try DatabaseQueue(path: tempURL.path, configuration: config)
            try await source.read { db in
                let tables = Set(try String.fetchAll(
                    db, sql: "SELECT name FROM sqlite_master WHERE type = 'table'"
                ))
                let metaTable = tables.contains("module_meta") ? "module_meta" : "module_metadata"
                if tables.contains(metaTable), let row = try Row.fetchOne(
                    db, sql: "SELECT * FROM \(metaTable) WHERE id = ?", arguments: [id]
                ) {
                    if let value: String = row["name"] { name = value }
                    description = row["description"]
                    author = row["author"]
                    version = row["version"]
                    if let value: Int = row["is_editable"] { isEditable = value == 1 }
                }
            }
        } catch {
            print("Could not read \(type.rawValue) metadata from temp database: \(error)")
        }

        return Module(
            id: id, type: type, name: name, description: description,
            author: author, version: version, filePath: "\(id).lamp",
            fileHash: hash, lastSynced: Int(Date().timeIntervalSince1970),
            isEditable: isEditable
        )
    }

    // MARK: - Commentary Import Helpers

    /// Merge local and cloud devotional entries with conflict detection
    private func mergeDevotionalEntries(
        local allLocal: [DevotionalEntry], cloud allCloud: [DevotionalEntry], moduleId: String,
        deletions: LampPersonalDeletionLedger
    ) throws -> DevotionalMergeResult {
        // A copy older than a recorded deletion, on either side, is gone.
        let isLive = { (entry: DevotionalEntry) in
            !deletions.isDeleted(.devotional, entry.id, itemModified: entry.lastModified)
        }
        let local = allLocal.filter(isLive)
        let cloud = allCloud.filter(isLive)
        // Match the merge's first copy of each byte-exact ID when migrating media.
        let incomingByID = Dictionary(
            cloud.lazy.map { (LampExactID($0.id), $0) }, uniquingKeysWith: { first, _ in first }
        )
        let migratedLocal = local.map { current -> DevotionalEntry in
            guard let incoming = incomingByID[LampExactID(current.id)],
                  current.mediaJson == nil,
                  incoming.mediaJson != nil,
                  let markdown = LampPortableDevotionalMedia.plainMarkdown(
                    from: current.contentJson
                  ),
                  markdown == incoming.contentJson else { return current }
            var migrated = current
            migrated.contentJson = markdown
            migrated.mediaJson = incoming.mediaJson
            return migrated
        }
        let merged = LampSyncMerge.records(
            local: migratedLocal,
            incoming: cloud,
            key: { LampExactID($0.id) },
            modified: { $0.lastModified },
            sameContent: Self.sameDevotionalContent
        )
        let conflicts = try merged.conflicts.map { conflict -> DevotionalConflict in
            guard let local = conflict.local.toDevotional(),
                  let cloud = conflict.incoming.toDevotional() else {
                throw ModuleSyncError.importFailed("Cannot decode conflicting devotional \(conflict.key)")
            }
            return DevotionalConflict(id: conflict.key.string, localEntry: local, cloudEntry: cloud)
        }
        return DevotionalMergeResult(
            entriesToSave: merged.recordsToSave,
            conflicts: conflicts,
            cloudMergeCount: merged.incomingCount,
            localKeptCount: merged.localCount,
            deletedCount: (allLocal.count - local.count) + (allCloud.count - cloud.count)
        )
    }

    /// Result of a devotional sync merge operation
    struct DevotionalMergeResult {
        var entriesToSave: [DevotionalEntry]
        var conflicts: [DevotionalConflict]
        var cloudMergeCount: Int
        var localKeptCount: Int
        /// Copies dropped because they predate a recorded deletion.
        var deletedCount = 0
        /// The server copy differs from what this device now holds.
        var needsPublish: Bool { localKeptCount > 0 || deletedCount > 0 }
    }

    /// Merge local and cloud note entries with conflict detection
    private func mergeNoteEntries(
        local: [NoteEntry], cloud: [NoteEntry], moduleId: String,
        deletions: LampPersonalDeletionLedger
    ) -> NoteSyncMergeResult {
        // A copy older than a recorded deletion, on either side, is gone.
        let isLive = { (entry: NoteEntry) in
            !deletions.isDeleted(.note, entry.id, itemModified: entry.lastModified)
        }
        let liveLocal = local.filter(isLive)
        let liveCloud = cloud.filter(isLive)
        let merged = LampSyncMerge.records(
            local: liveLocal,
            incoming: liveCloud,
            key: { $0.verseId },
            modified: { $0.lastModified },
            sameContent: Self.sameNoteContent
        )
        return NoteSyncMergeResult(
            entriesToSave: merged.recordsToSave,
            conflicts: merged.conflicts.map {
                NoteConflict(
                    id: String($0.key),
                    verseId: $0.key,
                    localEntry: $0.local,
                    cloudEntry: $0.incoming
                )
            },
            cloudMergeCount: merged.incomingCount,
            localKeptCount: merged.localCount,
            deletedCount: (local.count - liveLocal.count) + (cloud.count - liveCloud.count)
        )
    }

    // MARK: - Comparing editable entries

    // JSON columns compare by value through core's LampSyncJSONComparison, the
    // rule the Mac's merges use too. The Mac writes object keys sorted and an
    // empty list as `[]`; this device writes keys in declaration order and
    // leaves an absent list nil. Compared as text, every note that crossed
    // between them looked edited on both sides at the same moment.

    /// Whether two copies of a note say the same thing.
    static func sameNoteContent(_ local: NoteEntry, _ cloud: NoteEntry) -> Bool {
        local.title == cloud.title
            && local.content == cloud.content
            && LampSyncJSONComparison.sameValue(local.verseRefsJson, cloud.verseRefsJson)
            && LampSyncJSONComparison.sameValue(local.footnotesJson, cloud.footnotesJson)
            && LampSyncJSONComparison.sameValue(local.mediaJson, cloud.mediaJson)
    }

    /// Notes from a file written before notes carried pictures. Its missing
    /// column says nothing about a note's pictures, so each note keeps the
    /// ones it has here; taken as an empty list, a note edited on a device
    /// that can't hold pictures would arrive without them.
    static func keepingLocalMedia(_ incoming: [NoteEntry], from local: [NoteEntry]) -> [NoteEntry] {
        let media = Dictionary(
            local.compactMap { entry in entry.mediaJson.map { (entry.verseId, $0) } },
            uniquingKeysWith: { first, _ in first }
        )
        return incoming.map { entry in
            var entry = entry
            entry.mediaJson = media[entry.verseId]
            return entry
        }
    }

    /// Both copies' pictures, for a note that keeps both texts: the local
    /// list first, then each of the other's it lacks. Entries are kept as
    /// written, so a field a newer Lamp wrote survives.
    static func combinedMedia(_ local: String?, _ cloud: String?) -> String? {
        func entries(_ json: String?) -> [[String: Any]] {
            guard let data = json?.data(using: .utf8),
                  let list = try? JSONSerialization.jsonObject(with: data) as? [Any] else { return [] }
            return list.compactMap { $0 as? [String: Any] }
        }
        let ours = entries(local)
        func mediaID(_ entry: [String: Any]) -> LampExactID? {
            (entry["id"] as? String).map(LampExactID.init)
        }
        let seen = Set(ours.compactMap(mediaID))
        let theirs = entries(cloud).filter { mediaID($0).map { !seen.contains($0) } ?? false }
        guard !theirs.isEmpty else { return local ?? cloud }
        guard let data = try? JSONSerialization.data(withJSONObject: ours + theirs, options: [.sortedKeys]) else {
            return local
        }
        return String(decoding: data, as: UTF8.self)
    }

    /// A peer may already have converted this writing. Compare the two
    /// spellings here so an equal-time match keeps the exact local row.
    static func sameDevotionalContent(_ local: DevotionalEntry, _ cloud: DevotionalEntry) -> Bool {
        func storedTags(_ tags: String?) -> [String] {
            LampDevotional.storedTags((tags ?? "").split(separator: ",").map(String.init))
        }
        // The library has no separate series ID. It writes the name in
        // both columns. A distinct ID on the phone still matters.
        func independentSeriesID(_ entry: DevotionalEntry) -> String? {
            LampExactID.same(entry.seriesId, entry.seriesName) ? nil : entry.seriesId
        }
        func emptyOrRepeated(_ entry: DevotionalEntry) -> Bool {
            guard let field = entry.footnotesJson else { return true }
            if LampSyncJSONComparison.sameValue(field, nil) { return true }
            if let text = try? JSONDecoder().decode(String.self, from: Data(field.utf8)),
               text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty { return true }
            return LampPersonalWritingFile.Row.footnotesRepeatBody(field, content: entry.contentJson)
        }
        let sameSecond = (local.lastModified ?? 0) == (cloud.lastModified ?? 0)
        func sameMedia() -> Bool {
            if LampSyncJSONComparison.sameValue(local.mediaJson, cloud.mediaJson) { return true }
            guard sameSecond else { return false }
            if let rebuilt = local.rebuiltMediaJSON {
                return LampSyncJSONComparison.sameValue(rebuilt, cloud.mediaJson)
            }
            if let rebuilt = cloud.rebuiltMediaJSON {
                return LampSyncJSONComparison.sameValue(rebuilt, local.mediaJson)
            }
            return false
        }
        // A save can supply a title for a blank. A real edit advances lastModified.
        let sameTitle = sameWritingField(local.title, cloud.title)
            || (sameSecond && (LampExactID.same(LampDevotional.storedTitle(local.title), cloud.title)
                || LampExactID.same(local.title, LampDevotional.storedTitle(cloud.title))))
        return sameTitle
            && sameWritingField(local.subtitle, cloud.subtitle)
            && sameWritingField(local.author, cloud.author)
            && sameWritingField(local.date, cloud.date)
            && storedTags(local.tags).elementsEqual(storedTags(cloud.tags)) { LampExactID.same($0, $1) }
            && sameWritingField(local.category, cloud.category)
            && LampExactID.same(independentSeriesID(local), independentSeriesID(cloud))
            && sameWritingField(local.seriesName, cloud.seriesName)
            && local.seriesOrder == cloud.seriesOrder
            && LampSyncJSONComparison.sameValue(local.keyScripturesJson, cloud.keyScripturesJson)
            && sameWritingSummary(local.summaryJson, cloud.summaryJson)
            && (LampSyncJSONComparison.sameValue(local.contentJson, cloud.contentJson)
                || LampExactID.same(LampPortableDevotionalMedia.plainMarkdown(from: local.contentJson), cloud.contentJson)
                || LampExactID.same(LampPortableDevotionalMedia.plainMarkdown(from: cloud.contentJson), local.contentJson))
            && (LampSyncJSONComparison.sameValue(local.footnotesJson, cloud.footnotesJson)
                || (emptyOrRepeated(local) && emptyOrRepeated(cloud)))
            && sameMedia()
            && LampExactID.same(local.relatedIds ?? "", cloud.relatedIds ?? "")
    }

    /// Only accept a difference if one side is exactly what
    /// writePersonalDevotional would store for the other.
    private static func sameWritingField(_ a: String?, _ b: String?) -> Bool {
        func stored(_ value: String?) -> String? {
            guard let text = value?.trimmingCharacters(in: .whitespacesAndNewlines),
                  !text.isEmpty else { return nil }
            return text
        }
        return LampExactID.same(a, b) || LampExactID.same(stored(a), b) || LampExactID.same(a, stored(b))
    }

    /// A summary can arrive as a JSON string for the phone's plain text
    /// object. Never discard annotations, references or unknown fields.
    private static func sameWritingSummary(_ a: String?, _ b: String?) -> Bool {
        if LampSyncJSONComparison.sameValue(a, b) { return true }
        func exports(_ original: String?, as other: String?) -> Bool {
            guard let original, let value = try? JSONSerialization.jsonObject(
                with: Data(original.utf8), options: .fragmentsAllowed
            ) else { return false }
            let text: String
            if let string = value as? String {
                text = string
            } else if let object = value as? [String: Any], let string = object["text"] as? String,
                      object.allSatisfy({ key, value in
                          key == "text" || (["annotations", "footnote_refs"].contains(key) && (value as? [Any])?.isEmpty == true)
                      }) {
                text = string
            } else { return false }
            let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
            guard let other else { return trimmed.isEmpty }
            guard !trimmed.isEmpty, let plain = try? JSONDecoder().decode(String.self, from: Data(other.utf8))
            else { return false }
            return LampExactID.same(trimmed, plain)
        }
        return exports(a, as: b) || exports(b, as: a)
    }

    /// Conflicts stored before the comparison above knew better: both sides
    /// say the same thing, so there is nothing for anyone to choose. They
    /// would otherwise stay until the remote file changed again, and block
    /// publishing the module meanwhile.
    private func dropSettledPendingConflicts(_ kind: ModuleType) throws {
        if kind == .notes, let notes = try database.firstPendingModuleConflicts(type: .notes, as: NoteConflict.self) {
            for conflict in notes.conflicts
            where Self.sameNoteContent(conflict.localEntry, conflict.cloudEntry) {
                _ = try database.removePendingModuleConflict(
                    moduleId: notes.moduleId, type: .notes, key: conflict.id
                )
            }
        }
        if kind == .devotional, let devotionals = try database.firstPendingModuleConflicts(
            type: .devotional, as: DevotionalConflict.self
        ) {
            for conflict in devotionals.conflicts where Self.sameDevotionalContent(
                DevotionalEntry(from: conflict.localEntry, moduleId: devotionals.moduleId),
                DevotionalEntry(from: conflict.cloudEntry, moduleId: devotionals.moduleId)
            ) {
                _ = try database.removePendingModuleConflict(
                    moduleId: devotionals.moduleId, type: .devotional, key: conflict.id
                )
            }
        }
    }

    func oldNoteConflicts(droppingSettled: Bool) throws -> (moduleId: String, conflicts: [NoteConflict])? {
        if droppingSettled && dropsSettledConflicts { try dropSettledPendingConflicts(.notes) }
        return try database.firstPendingModuleConflicts(type: .notes, as: NoteConflict.self)
    }

    /// True only when this choice settled the last conflict in its module.
    func resolveOldNoteConflict(
        _ conflict: NoteConflict, in moduleId: String, keeping choice: ConflictResolution
    ) throws -> Bool {
        guard try database.pendingModuleConflictExists(
            moduleId: moduleId, type: .notes, key: conflict.id
        ) else { return false }
        try saveNoteChoice(conflict, resolution: choice, moduleId: moduleId)
        return try !database.removePendingModuleConflict(moduleId: moduleId, type: .notes, key: conflict.id)
    }

    @MainActor
    func resolveConflict(_ conflict: NoteConflict, resolution: ConflictResolution) {
        guard let moduleId = conflictModuleId,
              let index = pendingConflicts.firstIndex(where: { LampExactID.same($0.id, conflict.id) })
        else { return }
        let module = LampExactID(moduleId), key = LampExactID(conflict.id)
        resolving[module, default: []].insert(key)
        pendingConflicts.remove(at: index)

        let since = conflictsRead
        enqueueChoice { [self] door in
            var last: Bool?
            do {
                try door.get()
                last = try await notesStore.resolve(conflict, in: moduleId, keeping: resolution, since: since)
            } catch PersonalWriteEnded.wiped {
                resolving[module] = nil
                return
            } catch {
                print("[NoteSync] Failed to resolve conflict: \(error)")
            }
            resolving[module]?.remove(key)
            if resolving[module]?.isEmpty == true { resolving[module] = nil }
            do {
                try await loadConflicts()
            } catch {
                // A refusal can also prevent the reload (e.g. a claim).
                if last == nil, LampExactID.same(conflictModuleId, moduleId),
                   !pendingConflicts.contains(where: { LampExactID.same($0.id, conflict.id) }) {
                    // Resolve All removes every row at index zero. Restore
                    // in the same binary key order as the pending list.
                    let place = pendingConflicts.firstIndex { key < LampExactID($0.id) }
                    pendingConflicts.insert(conflict, at: place ?? pendingConflicts.endIndex)
                }
                print("[NoteSync] Failed to reload conflicts: \(error)")
            }
            if last == true {
                do { try await notesStore.publish(moduleId: moduleId) }
                catch { print("[NoteSync] Failed to export resolved conflict: \(error)") }
            }
        }
    }

    /// Writes the note the person chose for a conflict, nothing more:
    /// as an edit made here is saved, by core, dated after both copies and
    /// any deletion, and recorded present at that time. Dated a second
    /// ahead with its presence at the clock, as before, a deletion made just
    /// after the choice on another device lost to it.
    func saveNoteChoice(_ conflict: NoteConflict, resolution: ConflictResolution, moduleId: String) throws {
        let bothCopies = [conflict.localEntry.lastModified, conflict.cloudEntry.lastModified]
            .compactMap { $0 }.max()
        // The note's id as it is now, which may have changed since the
        // conflict was set aside (`nameCollectionNotesAsTheMacDoes`):
        // saved under the old one, the choice would add a second note.
        let currentID = try database.read { db in
            try String.fetchOne(db, sql: """
                SELECT id FROM note_entries WHERE module_id = ? AND verse_id = ? ORDER BY id LIMIT 1
                """, arguments: [moduleId, conflict.verseId])
        } ?? conflict.localEntry.id
        switch resolution {
        case .keepLocal:
            var entry = conflict.localEntry
            entry.id = currentID
            try database.saveNoteEntry(entry, datedAfter: bothCopies)

        case .keepCloud:
            var entry = conflict.cloudEntry
            entry.id = currentID
            try database.saveNoteEntry(entry, datedAfter: bothCopies)

        case .keepBoth:
            let entry = Self.mergedNote(conflict, id: currentID, moduleId: moduleId)
            try database.saveNoteEntry(entry, datedAfter: bothCopies)
        }
    }

    static func mergedNote(_ conflict: NoteConflict, id: String, moduleId: String) -> NoteEntry {
        // Notes merge by verse ID, so retain both texts in one note.
        // A second row for the same verse would be dropped next pull.
        let localFootnotes = conflict.localEntry.footnotes ?? []
        let localFootnoteIDs = Set(localFootnotes.map { LampExactID($0.id) })
        let cloudFootnotes = (conflict.cloudEntry.footnotes ?? []).map { footnote in
            var copy = footnote
            if localFootnoteIDs.contains(LampExactID(copy.id)) {
                copy.id = "cloud:\(UUID().uuidString)"
            }
            return copy
        }
        let references = Array(Set(
            (conflict.localEntry.verseRefs ?? [])
                + (conflict.cloudEntry.verseRefs ?? [])
        )).sorted()
        return NoteEntry(
            id: id,
            moduleId: moduleId,
            verseId: conflict.verseId,
            title: conflict.localEntry.title ?? conflict.cloudEntry.title,
            content: conflict.localEntry.content
                + "\n\n[From other device]\n"
                + conflict.cloudEntry.content,
            verseRefs: references,
            lastModified: nil,
            footnotes: localFootnotes + cloudFootnotes,
            mediaJson: Self.combinedMedia(
                conflict.localEntry.mediaJson, conflict.cloudEntry.mediaJson
            )
        )
    }

    /// Resolve all conflicts with the same choice
    @MainActor
    func resolveAllConflicts(resolution: ConflictResolution) {
        let conflicts = pendingConflicts
        for conflict in conflicts {
            resolveConflict(conflict, resolution: resolution)
        }
    }

    // MARK: - Devotional Conflict Resolution

    func oldWritingConflicts(droppingSettled: Bool) throws -> (moduleId: String, conflicts: [DevotionalConflict])? {
        if droppingSettled && dropsSettledConflicts { try dropSettledPendingConflicts(.devotional) }
        return try database.firstPendingModuleConflicts(type: .devotional, as: DevotionalConflict.self)
    }

    /// True only when this choice settled the last conflict in its module.
    func resolveOldWritingConflict(
        _ conflict: DevotionalConflict, in moduleId: String, keeping choice: DevotionalConflictResolution
    ) throws -> Bool {
        guard choice != .dismiss else { return false }
        return try database.writePersonal(.devotional) { db in
            guard let payload = try Data.fetchOne(db, sql: """
                SELECT payload FROM sync_pending_module_conflicts
                WHERE module_id = ? AND type = ? AND entry_key = ?
                """, arguments: [moduleId, ModuleType.devotional.rawValue, conflict.id])
            else { return false }

            // A pass can replace the pair under the same key while the choice
            // waits. Compare every field by bytes, independent of JSON key order.
            let pending = try JSONDecoder().decode(DevotionalConflict.self, from: payload)
            let encoder = JSONEncoder()
            encoder.outputFormatting = .sortedKeys
            guard try encoder.encode(pending) == encoder.encode(conflict) else { return false }

            try saveDevotionalChoice(conflict, resolution: choice, moduleId: moduleId, in: db)
            return try !ModuleDatabase.removePendingModuleConflict(
                moduleId: moduleId, type: .devotional, key: conflict.id, in: db
            )
        }
    }

    @MainActor
    func resolveDevotionalConflict(_ conflict: DevotionalConflict, resolution: DevotionalConflictResolution) {
        guard let moduleId = devotionalConflictModuleId,
              let index = pendingDevotionalConflicts.firstIndex(where: { LampExactID.same($0.id, conflict.id) })
        else { return }
        let module = LampExactID(moduleId), key = LampExactID(conflict.id)
        resolvingWritings[module, default: []].insert(key)
        pendingDevotionalConflicts.remove(at: index)

        let since = conflictsRead
        enqueueChoice { [self] door in
            var last: Bool?
            var refusal: String?
            do {
                try door.get()
                // Resolve All hides queued choices before writing any of them.
                let lastShown = pendingDevotionalConflicts.isEmpty && resolvingWritings[module]?.count == 1
                last = try await writingStore.resolve(
                    conflict, in: moduleId, keeping: resolution, lastShown: lastShown, since: since
                )
            } catch PersonalWriteEnded.wiped {
                resolvingWritings[module] = nil
                return
            } catch {
                if conflict.libraryID != nil { refusal = error.localizedDescription }
                print("[DevotionalSync] Failed to resolve conflict: \(error)")
            }
            resolvingWritings[module]?.remove(key)
            if resolvingWritings[module]?.isEmpty == true { resolvingWritings[module] = nil }
            do {
                try await loadConflicts()
            } catch {
                // A refusal can also prevent the reload (e.g. a claim).
                if last == nil, LampExactID.same(devotionalConflictModuleId, moduleId),
                   !pendingDevotionalConflicts.contains(where: { LampExactID.same($0.id, conflict.id) }) {
                    // Resolve All removes every row at index zero. Restore
                    // in the same binary key order as the pending list.
                    let place = pendingDevotionalConflicts.firstIndex { key < LampExactID($0.id) }
                    pendingDevotionalConflicts.insert(conflict, at: place ?? pendingDevotionalConflicts.endIndex)
                }
                print("[DevotionalSync] Failed to reload conflicts: \(error)")
            }
            if let refusal, let index = pendingDevotionalConflicts.firstIndex(where: {
                LampExactID.same($0.libraryID, conflict.libraryID) && $0.libraryCopies == conflict.libraryCopies
            }) {
                pendingDevotionalConflicts[index].refusal = refusal
            }
            if last == true {
                do { try await writingStore.publish(moduleId: moduleId) }
                catch { print("[DevotionalSync] Failed to export resolved conflict: \(error)") }
            }
        }
    }

    /// Writes the copy, or copies, the person chose for a writing's conflict,
    /// nothing more: as an edit made here is saved, by core, dated after both
    /// copies and any deletion, and recorded present at that time. Dated a
    /// second ahead with its presence at the clock, as before, a deletion
    /// made just after the choice on another device lost to it.
    func saveDevotionalChoice(
        _ conflict: DevotionalConflict, resolution: DevotionalConflictResolution, moduleId: String
    ) throws {
        try database.writePersonal(.devotional) { db in
            try saveDevotionalChoice(conflict, resolution: resolution, moduleId: moduleId, in: db)
        }
    }

    private func saveDevotionalChoice(
        _ conflict: DevotionalConflict, resolution: DevotionalConflictResolution, moduleId: String, in db: Database
    ) throws {
        let bothCopies = [conflict.localEntry.meta.lastModified, conflict.cloudEntry.meta.lastModified]
            .compactMap { $0 }.max()
        switch resolution {
        case .dismiss:
            return
        case .keepLocal:
            guard let entry = try DevotionalEntry.fetchOne(db, key: conflict.id) else {
                throw ModuleSyncError.moduleNotFound(conflict.id)
            }
            _ = try ModuleDatabase.saveNewDevotionalEntry(entry, datedAfter: bothCopies, in: db)

        case .keepCloud:
            // Replace local with cloud version
            let entry = DevotionalEntry(from: conflict.cloudEntry, moduleId: moduleId)
            _ = try ModuleDatabase.saveNewDevotionalEntry(entry, datedAfter: bothCopies, in: db)

        case .keepBoth:
            guard let localEntry = try DevotionalEntry.fetchOne(db, key: conflict.id) else {
                throw ModuleSyncError.moduleNotFound(conflict.id)
            }
            _ = try ModuleDatabase.saveNewDevotionalEntry(localEntry, datedAfter: bothCopies, in: db)
            // Keep local, add cloud as new entry with modified ID.
            var cloudDevotional = conflict.cloudEntry
            cloudDevotional.meta.id = UUID().uuidString
            cloudDevotional.meta.title = "[From other device] \(conflict.cloudEntry.meta.title)"
            let entry = DevotionalEntry(from: cloudDevotional, moduleId: moduleId)
            _ = try ModuleDatabase.saveNewDevotionalEntry(entry, in: db)
        }
    }

    /// Resolve all devotional conflicts with the same choice
    @MainActor
    func resolveAllDevotionalConflicts(resolution: DevotionalConflictResolution) {
        let conflicts = pendingDevotionalConflicts
        for conflict in conflicts {
            resolveDevotionalConflict(conflict, resolution: resolution)
        }
    }

    // MARK: - Export to Cloud (for editable modules)

    /// The name of the module installed under `moduleId`, if any: books,
    /// plans and quizzes are kept in tables of their own.
    func existingModuleName(id moduleId: String) -> String? {
        let claims = database.claimedKinds
        if claims.contains(.devotional) {
            do {
                if let writing = try database.registry.getAllModules(type: .devotional)
                    .first(where: { LampExactID.same($0.id, moduleId) }) { return writing.name }
            } catch { return moduleId }
        }
        guard let files = try? database.claimedModules(in: claims) else { return moduleId }
        if let file = files.first(where: { LampExactID.same($0.module.id, moduleId) }) {
            // The file listing names even a single volume by its series.
            if file.module.kind == .commentary {
                let reads = CommentaryReads(store: database, claimed: true)
                return (try? reads.getModule(id: moduleId)?.name) ?? file.module.name
            }
            return file.module.name
        }
        if let existing = try? database.registry.oldModule(id: moduleId, excluding: claims) {
            return existing.name
        }
        if !claims.contains(.translation), let existing = try? database.getTranslation(id: moduleId) {
            return existing.name
        }
        if !claims.contains(.book), let existing = try? BookReads(store: database, claimed: false).getBookModule(id: moduleId) {
            return existing.title
        }
        if !claims.contains(.plan), let existing = try? database.plans.getPlan(id: moduleId) {
            return existing.name
        }
        if !claims.contains(.quiz), let existing = try? database.quizzes.getQuizModule(id: moduleId) {
            return existing.name
        }
        return nil
    }

    /// Imports the `.lamp` at `url`, which must hold a module of
    /// `moduleType`, read once (`readDocument`). If cloud storage is
    /// available, also writes it to the library for sync.
    func importModuleFromFile(url: URL, moduleType: ModuleType) async throws {
        let since = database.personalWrites.count
        let document = try await Self.readDocument(at: url, since: since)
        guard document.type == moduleType else {
            throw ModuleSyncError.importFailed(
                "\(url.lastPathComponent) holds a \(document.type.displayName) module, not a \(moduleType.displayName) module."
            )
        }
        try await importDocument(document)
    }

    /// A `.lamp` read into `databaseURL`, taken in under the ID it holds,
    /// then published under that ID's file name, without any media it
    /// carried: the pictures go up from where they were placed, in the pass.
    private func importLamp(
        _ document: ModuleDocument, snapshot: URL, databaseURL: URL, digest: String, inspected: Bool,
        publishing: Bool = true
    ) async throws -> LampModuleMediaReport {
        // Keep the edit open through publication too.
        try database.conversionGate.beginEdit(document.type)
        defer { database.conversionGate.endEdit(document.type) }
        #if DEBUG
        try await beforeInstall?()
        #endif
        // The document's own folder, which it removes when it is let go.
        let folder = snapshot.deletingLastPathComponent()
        let since = document.since
        let fileName = "\(document.id).lamp"
        let fileInfo = ModuleFileInfo(
            id: document.id,
            type: document.type,
            filePath: fileName,
            fileHash: digest,
            modificationDate: Date()
        )
        func install() async throws -> CarriedMediaImport {
            try await importModule(
                fromDatabaseAt: databaseURL, fileInfo: fileInfo, type: document.type, mediaStorage: nil,
                archive: { snapshot }, workFolder: folder, integrityChecked: inspected
            )
        }
        let carried: CarriedMediaImport
        if [.notes, .devotional].contains(document.type), database.isClaimed(document.type) {
            carried = try await installAndAdopt(id: document.id, kind: document.type, since: since, install)
        } else if PersonalConversionPreflight.kinds.contains(document.type) {
            carried = try await database.personalWrites.write(since: since) { try await install() }
        } else {
            carried = try await install()
        }

        guard database.isAppDatabase else { return carried.report }
        if let endpoint = libraryEndpoint(for: await getStorage()), await LibrarySyncPass.isInUse(at: endpoint) {
            // Sent from here, not by a pass: a wipe since took what it says.
            if PersonalConversionPreflight.kinds.contains(document.type) { try database.personalWrites.check(since: since) }
            if publishing {
                try await publishImportedFile(type: document.type, moduleId: document.id, fileName: fileName, to: endpoint) {
                    let published = try Self.libraryCopy(of: snapshot, carried: carried, in: folder)
                    return try Data(contentsOf: published, options: .mappedIfSafe)
                }
            }
            await LibrarySyncPass.schedule(on: endpoint)
        }

        print("[ModuleSyncManager] Imported module from file: \(document.id)")
        await SearchIndexMaintenance.refreshWordLists()
        return carried.report
    }

    // Keep a pass from seeing the dated hand pick before it becomes editable.
    @MainActor private func installAndAdopt(
        id: String, kind: ModuleType, since: Int, _ install: () async throws -> CarriedMediaImport
    ) async throws -> CarriedMediaImport {
        // The one write that waits for the gate, which a wipe holds while it
        // waits for the door. Holding it keeps a wipe off, so it only asks.
        assert(!database.personalWrites.isInside, "An import inside the door is waiting for the pass gate")
        return try await LibrarySyncPass.withPassGate(self, waiting: true, schedule: {
            if database.isAppDatabase, let endpoint = libraryEndpoint(for: getStorage()) {
                LibrarySyncPass.schedule(on: endpoint, after: 0)
            }
        }) {
            try database.personalWrites.check(since: since, holdingGate: true)
            let path = try LampExactID(LampSyncFolderLayout.modulePath(kind: .init(kind), moduleID: id))
            let snapshot = try await database.notesOutsidePass(importing: path, kind: kind)
            let carried = try await install()
            let endpoint = database.isAppDatabase ? libraryEndpoint(for: getStorage()) : nil
            await database.finishModuleImport(path, kind: kind, snapshot: snapshot, source: endpoint?.librarySource ?? "")
            return carried
        }
    }

    /// A pass soon, for a change kept outside the modules (a writing's review
    /// marks), where the library syncs.
    func scheduleLibraryPass() async {
        guard let storage = await getStorage(),
              let endpoint = libraryEndpoint(for: storage) else { return }
        await LibrarySyncPass.schedule(on: endpoint)
    }

    /// Marks an edited module for the library pass to publish, and asks for
    /// a pass. A library that has not moved yet keeps the mark until it has.
    @concurrent func exportModule(id: String) async throws {
        guard let module = try database.registry.getModule(id: id) else {
            throw ModuleSyncError.moduleNotFound(id)
        }
        try database.markPendingModulePublication(moduleId: id, type: module.type)
        guard database.isAppDatabase, let storage = await getStorage(),
              let endpoint = libraryEndpoint(for: storage) else { return }
        await LibrarySyncPass.schedule(on: endpoint)
    }

    // MARK: - SQLite Export Functions

    /// Export notes module to SQLite+zlib format
    ///
    /// The same content must export to the same bytes: whether to upload is
    /// decided against this device's last upload, so bytes that followed
    /// storage order would re-upload the module every pass. Rows are read in
    /// an order that ends on a unique column, as in the other two exports.
    func exportNoteModuleToSQLite(_ module: Module, excluding: Set<LampExactID> = []) throws -> Data {
        let entries = try database.read { db in
            try NoteEntry
                .filter(sql: "module_id = CAST(? AS TEXT)", arguments: [Data(module.id.utf8)])
                .order(Column("id"))
                .fetchAll(db).filter { !excluding.contains(LampExactID($0.id)) }
        }
        // Written by core, as the Mac writes it, so the same notes are the
        // same file on either device: the reader's collection under its name
        // on the server and the collection's own, as the Mac names it, a
        // module of their own making under its own.
        let isCollection = module.id == LampSyncLocalDeletion.notesCollectionID
        return try Self.notesArchive(
            entries, moduleID: module.id,
            name: isCollection ? LampPersonalModule.notes.name : module.name,
            description: isCollection ? nil : module.description,
            author: isCollection ? nil : module.author,
            version: isCollection ? nil : module.version
        )
    }

    /// Two texts in the order SQLite's BINARY collation puts them, by their
    /// bytes, as the Mac reads them; nil where they are the same bytes.
    /// Swift's own comparison takes "Café" and "Cafe\u{301}" for one text,
    /// which SQLite does not, and the two files would differ.
    static func byteOrder(_ lhs: String, _ rhs: String) -> Bool? {
        lhs.utf8.elementsEqual(rhs.utf8) ? nil : lhs.utf8.lexicographicallyPrecedes(rhs.utf8)
    }

    /// The notes file as core writes it, each note as the row it's stored
    /// as, so nothing this device keeps is flattened on the way out (a
    /// footnote's annotations, its kind), and in the order the Mac hands
    /// notes over, so the same notes are the Mac's bytes.
    static func notesArchive(
        _ entries: [NoteEntry], moduleID: String, name: String = LampPersonalModule.notes.name,
        description: String? = nil, author: String? = nil, version: String? = nil
    ) throws -> Data {
        let ordered = entries.sorted { lhs, rhs in
            if (lhs.book, lhs.chapter, lhs.verse, lhs.lastModified ?? 0) != (rhs.book, rhs.chapter, rhs.verse, rhs.lastModified ?? 0) {
                return (lhs.book, lhs.chapter, lhs.verse, lhs.lastModified ?? 0) < (rhs.book, rhs.chapter, rhs.verse, rhs.lastModified ?? 0)
            }
            return Self.byteOrder(lhs.id, rhs.id) ?? false
        }
        return try LampPersonalNotesFile.archive(
            rows: ordered.map { entry in
                LampPersonalNotesFile.Row(
                    id: entry.id, moduleID: moduleID, reference: entry.verseId,
                    title: entry.title, content: entry.content,
                    // No list is written as the Mac writes an empty one.
                    verseReferencesJSON: entry.verseRefsJson ?? "[]",
                    footnotesJSON: entry.footnotesJson ?? "[]",
                    mediaJSON: entry.mediaJson, lastModified: entry.lastModified,
                    recordChangeTag: entry.recordChangeTag
                )
            },
            moduleID: moduleID, name: name, description: description, author: author, version: version
        )
    }

    /// Export devotionals module to SQLite+zlib format
    func exportDevotionalModuleToSQLite(_ module: Module, excluding: Set<LampExactID> = []) throws -> Data {
        let entries = try database.read { db in
            try DevotionalEntry
                .filter(sql: "module_id = CAST(? AS TEXT)", arguments: [Data(module.id.utf8)])
                .fetchAll(db).filter { !excluding.contains(LampExactID($0.id)) }
        }
        // Written by core, as the Mac writes it: the reader's collection
        // under its name on the server and the collection's own, a module of
        // their own making under its own name and description.
        let isCollection = module.id == LampSyncLocalDeletion.writingCollectionID
        return try Self.writingsArchive(
            entries, moduleID: module.id,
            name: isCollection ? LampPersonalModule.writing.name : module.name,
            description: isCollection ? nil : module.description,
            author: isCollection ? nil : module.author,
            version: isCollection ? nil : module.version
        )
    }

    /// The writings file as core writes it, each writing as the row it is
    /// stored as, so nothing this device keeps is flattened on the way out,
    /// and in the order the Mac hands writings over.
    static func writingsArchive(
        _ entries: [DevotionalEntry], moduleID: String, name: String,
        description: String? = nil, author: String? = nil, version: String? = nil
    ) throws -> Data {
        // As SQLite orders them, which is how the Mac reads them: series by
        // its bytes, its order as a number, then the date, the title and the
        // id by their bytes.
        let ordered = entries.sorted { lhs, rhs in
            if let order = Self.byteOrder(lhs.seriesName ?? "", rhs.seriesName ?? "") { return order }
            if (lhs.seriesOrder ?? 0) != (rhs.seriesOrder ?? 0) { return (lhs.seriesOrder ?? 0) < (rhs.seriesOrder ?? 0) }
            return Self.byteOrder(lhs.date ?? "", rhs.date ?? "")
                ?? Self.byteOrder(lhs.title, rhs.title)
                ?? Self.byteOrder(lhs.id, rhs.id)
                ?? false
        }
        return try LampPersonalWritingFile.archive(
            rows: ordered.map { $0.writingFileRow(moduleID: moduleID) },
            moduleID: moduleID, name: name, description: description, author: author, version: version
        )
    }

    /// Export highlights module to SQLite+zlib format
    func exportHighlightModuleToSQLite(_ module: Module) throws -> Data {
        guard let set = try database.getHighlightSets(forModule: module.id).first else {
            throw ModuleSyncError.exportFailed("No highlight set found for module")
        }
        return try Self.highlightsArchive(
            set, moduleID: module.id,
            highlights: database.getAllHighlights(setId: set.id),
            themes: database.getHighlightThemes(setId: set.id)
        )
    }

    /// A highlight set's file as the Mac makes it: core's document for the
    /// set, saying which set it is apart from the module it travels as,
    /// compiled by core's compiler. The same set is the same file on either
    /// device. Core orders a verse's spans; the themes go in the Mac's order.
    static func highlightsArchive(
        _ set: HighlightSet, moduleID: String, highlights: [HighlightEntry], themes: [HighlightTheme]
    ) throws -> Data {
        let spans = highlights.map { highlight in
            LampVerseHighlight(
                id: highlight.id ?? 0, setID: set.id, translationID: set.translationId,
                reference: highlight.ref, startOffset: highlight.sc, endOffset: highlight.ec,
                style: LampHighlightStyle(rawValue: highlight.style) ?? .highlight, color: highlight.color
            )
        }
        let named = themes
            .sorted { lhs, rhs in
                Self.byteOrder(lhs.name, rhs.name) ?? Self.byteOrder(lhs.color, rhs.color) ?? (lhs.style < rhs.style)
            }
            .map { theme in
                LampHighlightTheme(
                    setID: set.id, color: theme.color,
                    style: LampHighlightStyle(rawValue: theme.style) ?? .highlight,
                    name: theme.name, description: theme.themeDescription
                )
            }
        let document = try LampPersonalHighlightsFile.document(for: .init(
            id: set.id, moduleID: moduleID, name: set.name, translationID: set.translationId,
            description: set.description, created: set.created, lastModified: set.lastModified,
            highlights: spans, themes: named
        ))
        let folder = FileManager.default.temporaryDirectory
            .appendingPathComponent("lamp-highlights-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let compiled = try LampModuleCompiler().compile(
            data: JSONSerialization.data(withJSONObject: document, options: [.sortedKeys, .withoutEscapingSlashes]),
            sourceFilename: "\(moduleID).json",
            destinationURL: folder.appendingPathComponent("\(moduleID).lamp")
        )
        return try Data(contentsOf: compiled.outputURL)
    }

    // MARK: - Default collections

    /// The insert also marks the new collection for publication.
    private func ensureDefaultCollection(_ module: Module) async throws {
        if try await database.insertModule(module, creation: .defaultCollection), database.isAppDatabase {
            await scheduleLibraryPass()
        }
    }

    @MainActor func ensureDefaultNotesModule() async throws {
        try await notesCreation.run {
            try await self.ensureDefaultCollection(Module(
                id: "notes",
                type: .notes,
                name: "My Notes",
                description: "Personal Bible study notes",
                filePath: "notes.lamp",
                isEditable: true,
                createdAt: Int(Date().timeIntervalSince1970)
            ))
        }
    }

    @MainActor func ensureDefaultDevotionalsModule() async throws {
        try await devotionalCreation.run {
            try await self.ensureDefaultCollection(Module(
                id: WritingCollection.id,
                type: .devotional,
                name: "My Devotionals",
                description: "Personal devotional writings",
                filePath: "\(WritingCollection.id).lamp",
                isEditable: true,
                createdAt: Int(Date().timeIntervalSince1970)
            ))
        }
    }

    // MARK: - Zlib Decompression

    /// Unpacks a module straight to disk. Unpacked in memory, a large module
    /// on top of the sync archive it came in is more than iOS allows an app.
    private func unpackModule(_ data: Data, to url: URL) throws {
        do {
            try LampZlib.decompress(data, to: url)
        } catch {
            throw ModuleSyncError.importFailed("Failed to decompress zlib data: \(error.localizedDescription)")
        }
    }

    // MARK: - Book Media Sync

    /// A fetch by name with a folder where one of its pictures goes: that
    /// picture isn't fetched, and the folder, which the reader may have
    /// made in Files, is left as it is (core's
    /// `LampSyncReferencedMedia.DownloadError.placeIsAFolder`). The rest
    /// arrive, and the module's install stands, as for a picture not on the
    /// server yet; the sync pass says so for that picture each time.
    private static func keepingFoldersInTheWay(_ fetch: () async throws -> Void) async throws {
        do {
            try await fetch()
        } catch let LampSyncReferencedMedia.DownloadError.placeIsAFolder(path) {
            logFolderInTheWay(path)
        }
    }

    private static func logFolderInTheWay(_ path: String) {
        print("[ModuleSync] \(path) not fetched: a folder on this device is where it would go.")
    }

    @concurrent func downloadBookMedia(
        moduleId: String, from storage: ModuleStorage, claims: Set<ModuleType>? = nil
    ) async throws {
        guard await storage.isAvailable() else { throw ModuleStorageError.notAvailable }
        let pictures = try bookMediaItems(moduleId: moduleId, claims: claims)
        let earlier = Dictionary(
            pictures.map { ($0.item.remotePath, $0.earlierPath) }, uniquingKeysWith: { first, _ in first }
        )
        try await Self.keepingFoldersInTheWay { try await LampSyncReferencedMedia.downloadMissing(pictures.map(\.item)) { path in
            do {
                return try await storage.readFile(path: path)
            } catch ModuleStorageError.fileNotFound {
                // One sent before pictures went up by the name they're kept
                // under is at the name as the book writes it. Only when the
                // server says there is none: one it failed to send may be
                // there, and the other name may be another picture.
                guard let earlierPath = earlier[path], earlierPath != path else {
                    throw ModuleStorageError.fileNotFound(path)
                }
                return try await storage.readFile(path: earlierPath)
            }
        } }
    }

    /// Each picture a book names: where a pass publishes it, as core names
    /// it, and where it is kept here; with the path as the book writes the
    /// name, where earlier versions sent it.
    func bookMediaItems(
        moduleId: String, claims: Set<ModuleType>? = nil
    ) throws -> [(item: LampSyncReferencedMedia.Item, earlierPath: String)] {
        guard BookMediaPath.isSafeFilename(moduleId) else {
            throw ModuleSyncError.importFailed("Invalid media module ID: \(moduleId)")
        }
        let reads = BookReads(store: database, claimed: (claims ?? database.claimedKinds).contains(.book))
        guard let book = try reads.getBookModule(id: moduleId) else {
            throw ModuleSyncError.moduleNotFound(moduleId)
        }
        return try book.mediaReferences.map { mediaRef in
            guard let relative = LampBookMediaFiles.relativePath(forFilename: mediaRef.filename),
                  let localURL = moduleMedia.bookMediaInstallURL(for: mediaRef, moduleId: moduleId)
            else {
                throw ModuleSyncError.importFailed("Invalid book media filename: \(mediaRef.filename)")
            }
            return (
                LampSyncReferencedMedia.Item(
                    remotePath: try LampSyncFolderLayout.bookMediaPath(moduleID: moduleId, path: relative),
                    localURL: localURL
                ),
                "BookMedia/\(moduleId)/\(mediaRef.filename)"
            )
        }
    }

    // MARK: - Commentary Media Sync

    /// A commentary's pictures, fetched by name when it is installed, as a
    /// book's are: every volume's, a file several name once, each only where
    /// it isn't here already. One the server hasn't got is not there yet,
    /// not a failed install: the pass fetches it once it is a member of the
    /// library. Any other failure fails the download, after the rest were
    /// tried. A commentary whose ID is not one plain name syncs no pictures,
    /// with core's reason (`LampBookMediaFiles.unsynced(commentaryID:)`), so
    /// nothing is fetched for it and its install stands.
    ///
    /// `libraryPaths`, the paths the library names, give the commentaries
    /// whose pictures it holds, which this one's folder is told apart from
    /// as well as those installed here: a removed `Study`'s pictures, on a
    /// server that ignores case, would otherwise be fetched as a new
    /// `study`'s.
    func downloadCommentaryMedia(
        moduleId: String, from storage: ModuleStorage, libraryPaths: [String] = [], claims: Set<ModuleType>? = nil
    ) async throws {
        if let unsynced = LampBookMediaFiles.unsynced(commentaryID: moduleId) {
            print("[ModuleSync] \(moduleId): no pictures fetched. \(unsynced.localizedDescription)")
            return
        }
        let pictures = try commentaryMediaItems(moduleId: moduleId, libraryPaths: libraryPaths, claims: claims)
        try await downloadPictures(pictures, from: storage)
    }

    /// Fetch only files named by the installed articles, including ones
    /// the library has not yet recorded in its manifest.
    @concurrent nonisolated func downloadDictionaryMedia(
        moduleId: String, from storage: ModuleStorage, libraryPaths: [String] = [], claims: Set<ModuleType>? = nil
    ) async throws {
        try Task.checkCancellation()
        if let unsynced = LampBookMediaFiles.unsynced(dictionaryID: moduleId) {
            print("[ModuleSync] \(moduleId): no pictures fetched. \(unsynced.localizedDescription)")
            return
        }
        let reads = DictionaryReads(store: database, claimed: (claims ?? database.claimedKinds).contains(.dictionary))
        let media = try reads.media(moduleID: moduleId)
        try Task.checkCancellation()
        guard !media.isEmpty else { return }
        let dictionaries = try reads.dictionaryIDs()
        let pictures = LampBookMediaFiles.referencedMedia(
            ofDictionary: moduleId, media: media,
            ids: .init(dictionaries: dictionaries, remotePaths: libraryPaths),
            folders: moduleMedia.dictionaryFolders(for:among:)
        )
        try await downloadPictures(pictures, from: storage)
    }

    private func downloadPictures(_ pictures: [LampSyncReferencedMedia.Item], from storage: ModuleStorage) async throws {
        try Task.checkCancellation()
        guard !pictures.isEmpty else { return }
        guard await storage.isAvailable() else { throw ModuleStorageError.notAvailable }
        var firstFailure: Error?
        for picture in pictures {
            try Task.checkCancellation()
            do {
                try await LampSyncReferencedMedia.downloadMissing([picture]) { path in
                    // The library providers stream to disk. Map the file for core's atomic write.
                    if let remote = storage as? any LampSyncRemoteStore {
                        return try await LampSyncScratchFile.with { scratch in
                            guard let file = try await remote.read(path: path, into: scratch) else {
                                throw ModuleStorageError.fileNotFound(path)
                            }
                            try Task.checkCancellation()
                            return try Data(contentsOf: file.url, options: .alwaysMapped)
                        }
                    }
                    let data = try await storage.readFile(path: path)
                    try Task.checkCancellation()
                    return data
                }
            } catch is CancellationError {
                throw CancellationError()
            } catch ModuleStorageError.fileNotFound {
                continue
            } catch let LampSyncReferencedMedia.DownloadError.placeIsAFolder(path) {
                Self.logFolderInTheWay(path)
            } catch {
                if firstFailure == nil { firstFailure = error }
            }
        }
        try Task.checkCancellation()
        if let firstFailure { throw firstFailure }
    }

    /// Use the same ownership snapshot for the pictures and the other
    /// commentaries that must be told apart on this filesystem.
    func commentaryMediaItems(
        moduleId: String, libraryPaths: [String] = [], claims: Set<ModuleType>? = nil
    ) throws -> [LampSyncReferencedMedia.Item] {
        let reads = CommentaryReads(store: database, claimed: (claims ?? database.claimedKinds).contains(.commentary))
        let commentaries = try reads.commentaryIDs()
        let media = try reads.media(moduleID: moduleId)
        return LampBookMediaFiles.referencedMedia(
            ofCommentary: moduleId, media: media,
            ids: LampBookMediaFiles.CommentaryIDs(commentaries: commentaries, remotePaths: libraryPaths),
            folders: moduleMedia.commentaryFolders(for:among:)
        )
    }

    // MARK: - Devotional Media Sync

    func downloadDevotionalMedia(moduleId: String, from storage: ModuleStorage) async throws {
        guard await storage.isAvailable() else {
            throw ModuleStorageError.notAvailable
        }
        let items = try devotionalMediaItems(moduleId: moduleId, forExport: false)
        try await Self.keepingFoldersInTheWay { try await LampSyncReferencedMedia.downloadMissing(items) { path in
            try await storage.readFile(path: path)
        } }
    }

    func devotionalMediaItems(
        moduleId: String, forExport: Bool
    ) throws -> [LampSyncReferencedMedia.Item] {
        guard BookMediaPath.isSafeFilename(moduleId) else {
            throw forExport
                ? ModuleSyncError.exportFailed("Invalid media module ID: \(moduleId)")
                : ModuleSyncError.importFailed("Invalid media module ID: \(moduleId)")
        }
        let entries = try database.read { db in
            try DevotionalEntry
                .filter(Column("module_id") == moduleId)
                .filter(Column("media_json") != nil)
                .fetchAll(db)
        }
        var items: [LampSyncReferencedMedia.Item] = []
        for entry in entries {
            guard BookMediaPath.isSafeFilename(entry.id) else {
                throw forExport
                    ? ModuleSyncError.exportFailed("Invalid media entry ID: \(entry.id)")
                    : ModuleSyncError.importFailed("Invalid media entry ID: \(entry.id)")
            }
            // By filename, not by reading each entry: one of a media type
            // this version has no name for still has its file carried.
            let filenames: [String]
            do {
                filenames = try LampPortableDevotionalMedia.filenames(in: entry.mediaJson)
            } catch {
                throw forExport
                    ? ModuleSyncError.exportFailed("Invalid devotional media in \(entry.id): \(error)")
                    : ModuleSyncError.importFailed("Invalid devotional media in \(entry.id): \(error)")
            }
            for filename in filenames {
                let path = try LampPortableDevotionalMedia.iOSRemotePath(
                    moduleID: moduleId, devotionalID: entry.id, filename: filename
                )
                items.append(LampSyncReferencedMedia.Item(
                    remotePath: path, localURL: database.documentsURL.appendingPathComponent(path)
                ))
            }
        }
        return items
    }

    /// Fetches the pictures a notes module's notes name that this device
    /// lacks. They come because the notes named them, so a note attached
    /// on another device brings its pictures with it.
    func downloadNoteMedia(moduleId: String, from storage: ModuleStorage) async throws {
        let items = try noteMediaItems(moduleId: moduleId)
        try await Self.keepingFoldersInTheWay { try await LampSyncReferencedMedia.downloadMissing(items) { path in
            try await storage.readFile(path: path)
        } }
    }

    /// Each picture a notes module's notes name, where it syncs and where it
    /// is kept here. Asked by filename rather than by reading each entry, so
    /// one of a media type this version has no name for still has its file
    /// carried. A note whose list can't be read, or names a file that can't
    /// be a path, costs its own pictures and no other note's.
    func noteMediaItems(moduleId: String) throws -> [LampSyncReferencedMedia.Item] {
        guard BookMediaPath.isSafeFilename(moduleId) else { return [] }
        let entries = try database.read { db in
            try NoteEntry
                .filter(Column("module_id") == moduleId)
                .filter(Column("media_json") != nil)
                .fetchAll(db)
        }
        return entries.flatMap { entry in
            ((try? LampPortableDevotionalMedia.filenames(in: entry.mediaJson)) ?? []).compactMap { filename in
                guard let remotePath = try? NoteMedia.remotePath(
                    filename: filename, moduleId: moduleId, verseId: entry.verseId
                ) else { return nil }
                return LampSyncReferencedMedia.Item(
                    remotePath: remotePath,
                    localURL: database.documentsURL.appendingPathComponent(remotePath)
                )
            }
        }
    }
}

// MARK: - Compiled Modules

/// What this database keeps of each table a compiled module holds: core's
/// `LampModuleCompiledSchema` declares what arrives, and this where it goes.
/// The import copies through it (`ModuleSyncManager.copyCompiled`), and
/// `CompiledModuleLandingTests` holds it to core's declaration and to this
/// database's tables, so a column a compiler adds fails a test here until it
/// has somewhere to go or is left behind on purpose.
enum CompiledModuleLanding {
    struct Table {
        /// The table that keeps the rows here.
        let destination: String
        /// Columns left behind, each with why.
        var notKept: [String: String] = [:]
        /// Columns whose NULL the import replaces with a value of its own,
        /// so the column here may refuse NULL.
        var filledWhenNull: Set<String> = []
    }

    private static let numberedHere = "This database numbers its own rows."

    static func table(_ compiled: String, of kind: ModuleType) -> Table? {
        switch (kind, compiled) {
        case (.book, "book_modules"), (.book, "book_sections"),
             (.commentary, "commentary_books"), (.commentary, "commentary_units"),
             (.commentary, "commentary_front_matter"),
             (.dictionary, "dictionary_entries"), (.dictionary, "dictionary_articles"),
             (.plan, "plans"), (.plan, "plan_days"),
             (.quiz, "quiz_modules"):
            return Table(destination: compiled)
        case (.quiz, "quiz_questions"):
            return Table(destination: compiled, notKept: ["id": numberedHere])
        case (.dictionary, "module_metadata"):
            // Written by `saveImportedModuleMetadata`, not copied.
            return Table(destination: "modules", notKept: [
                "schema_version": "The format's version, which inspecting the module has already read.",
            ])
        case (.translation, "translation_meta"):
            return Table(destination: "translations")
        case (.translation, "books"):
            return Table(destination: "translation_books")
        case (.translation, "verses"):
            return Table(destination: "translation_verses", notKept: ["id": numberedHere])
        case (.translation, "headings"):
            return Table(destination: "translation_headings", notKept: ["id": numberedHere])
        case (.highlights, "highlight_meta"):
            return Table(destination: "highlight_sets", filledWhenNull: ["created", "last_modified"])
        case (.highlights, "highlights"):
            return Table(destination: "highlights", notKept: ["id": numberedHere])
        case (.highlights, "highlight_themes"):
            return Table(destination: "highlight_themes")
        default:
            return nil
        }
    }
}

// MARK: - Sync Errors

enum ModuleSyncError: Error, LocalizedError {
    case moduleNotFound(String)
    case moduleNotEditable(String)
    case importFailed(String)
    case exportFailed(String)

    var errorDescription: String? {
        switch self {
        case .moduleNotFound(let id):
            return "Module not found: \(id)"
        case .moduleNotEditable(let id):
            return "Module is not editable: \(id)"
        case .importFailed(let reason):
            return "Import failed: \(reason)"
        case .exportFailed(let reason):
            return "Export failed: \(reason)"
        }
    }
}

//
//  LibrarySyncPass.swift
//  Lamp Bible
//
//  Design B's pass. Each module is its own file on the server, and those files
//  are the truth. A small settings bundle beside them carries the settings,
//  the preference and deletion ledgers, and the manifest saying which files
//  belong to the library. Once conversion claims sync, core runs the pass
//  against the phone's library.
//

import CryptoKit
import Foundation
import GRDB
import LampCore
import LampModuleKit
import os
import UIKit

let libraryPassLogger = Logger(subsystem: "com.neus.Lamp-Bible", category: "LibrarySyncPass")

/// A sync endpoint the library pass runs against: storage the importers
/// read modules from, and a remote store with conditional writes.
protocol LibraryEndpoint: ModuleStorage, LampSyncRemoteStore {
    /// Names the endpoint in this device's records: a revision or an upload
    /// recorded at one endpoint means nothing at another.
    var librarySource: String { get }
}

extension WebDAVModuleStorage: LibraryEndpoint {
    var librarySource: String { syncSourceIdentifier }
}

/// The library endpoint for a provider's storage, where it has one.
func libraryEndpoint(for storage: ModuleStorage?) -> (any LibraryEndpoint)? {
    switch storage {
    case let webDAV as WebDAVModuleStorage:
        return webDAV
    case let iCloud as ICloudModuleStorage:
        // An earlier folder waits for the Mac or for consent to move it here.
        return iCloud.libraryEndpoint()
    default:
        return nil
    }
}

/// The name of a provider's library. iCloud's is known without its container,
/// which can't be reached while signed out, and can block when it's looked up.
func librarySource(for storage: ModuleStorage?) -> String? {
    storage is ICloudModuleStorage ? ICloudLibraryStorage.librarySource : libraryEndpoint(for: storage)?.librarySource
}

/// A pass's work that did not all get done. The rest was, and is recorded;
/// the next pass picks up what is left.
enum LibrarySyncError: LocalizedError, Equatable {
    case incomplete([String])
    case safetyCopy
    case unreadableArchive(String)

    var errorDescription: String? {
        switch self {
        case .safetyCopy:
            return "Sync is paused because Lamp couldn’t save a safety copy in Files, under Lamp › Set Aside. "
                + "Nothing was deleted. Free up space or check the Set Aside folder, then tap Sync Now."
        case .unreadableArchive(let name):
            return "Sync is paused because Lamp couldn’t read “\(name)” to save a safety copy. "
                + "Nothing was deleted. Delete it here or import it again, then tap Sync Now."
        case .incomplete(let failures):
            let first = failures.first ?? ""
            return failures.count > 1
                ? "Some of the library didn't sync: \(first), and \(failures.count - 1) more."
                : "Some of the library didn't sync: \(first)"
        }
    }
}

/// The controller finishes conversion before handing live sync to
/// `LampSyncLibraryPass`.
@MainActor
struct LibrarySyncPass {
    enum Outcome: Equatable {
        /// The library waits for the Mac to move it to the settings bundle.
        case notMigrated(archiveRevision: String?)
        /// Nothing migrated, and only this device ever kept the library: the
        /// person may move it, after updating their other devices. Nothing
        /// syncs until they do.
        case phoneLibrary
        case moving(LibraryConversion.Pause?)
        case synced(bundleRevision: String, report: Report)
    }

    /// What a pass did, by path. A deletion here comes first: removing
    /// something of the person's is the last thing a pass should do without
    /// saying so, and without it a pass that deleted a highlight set reads
    /// exactly like one that did nothing.
    struct Report: Equatable {
        let missing: [String: MissingModule.Cause]
        var deletedHere: [String] = []
        var broughtDown: [String] = []
        var sent: [String] = []
        var deletionsSent: [String] = []
        var changedDuringPass: [String] = []
        /// Brought down although this phone already held those very bytes:
        /// something it holds without saying so, as plans once were. Each
        /// costs a download every pass, and a deletion elsewhere never
        /// reaches it.
        var fetchedAgain: [String] = []
        /// Deleted on another device and installed here, but held here
        /// without saying so, so this pass leaves them: why something
        /// deleted elsewhere is still on this phone pass after pass.
        var deletionsNotCarriedOut: [String] = []
        /// The notes, writings and highlights that went from here because
        /// another device deleted them, by kind and ID. They're in none of
        /// the paths above, and the files and decks that went with them, or
        /// a deck deleted on its own, aren't told.
        var removedItems: [String] = []
        /// The same, from passes before this one that stopped partway and
        /// so had no report. Told once, by the next pass that has one.
        var removedItemsEarlier: [String] = []

        init(_ result: LampSyncLibraryPass.Result) {
            self.init(result.outcome, preferred: Set(result.keptLocal))
            func names(_ removals: LampSyncLibraryPass.Removals) -> [String] {
                removals.items.map { "\($0.kind.rawValue) \($0.id.string)" }
            }
            removedItems = names(result.removed)
            removedItemsEarlier = names(result.removedByFailedPasses)
        }

        init(_ outcome: LampSyncBundlePass.Outcome, preferred: Set<String>) {
            missing = outcome.missing.mapValues(MissingModule.Cause.init)
            deletedHere = outcome.deletedLocally.sorted()
            // Core counts a comparison as reconciled even when the local
            // copy won and the server refused its conditional upload.
            broughtDown = (outcome.installed + outcome.reconciled.filter { !preferred.contains($0) }).sorted()
            sent = outcome.uploaded.sorted()
            deletionsSent = outcome.tombstoned.sorted()
            changedDuringPass = outcome.changedDuringPass.sorted()
            fetchedAgain = outcome.fetchedAgain.sorted()
            deletionsNotCarriedOut = outcome.deletionsNotCarriedOut.sorted()
        }

        var movedFiles: Bool {
            !deletedHere.isEmpty || !broughtDown.isEmpty || !sent.isEmpty
                || !deletionsSent.isEmpty || !fetchedAgain.isEmpty
                || !removedItems.isEmpty
        }

        var isQuiet: Bool {
            !movedFiles && changedDuringPass.isEmpty && deletionsNotCarriedOut.isEmpty && missing.isEmpty
                && removedItemsEarlier.isEmpty
        }

        var categories: [(String, [String])] {
            [
                ("deleted here", deletedHere),
                ("items deleted elsewhere, removed here", removedItems),
                ("items removed by a pass that stopped", removedItemsEarlier),
                ("brought down", broughtDown), ("sent", sent),
                ("deletions sent", deletionsSent), ("changed during the pass", changedDuringPass),
                ("fetched again, though held here", fetchedAgain),
                ("deleted elsewhere, but kept here", deletionsNotCarriedOut),
                ("missing", missing.filter { $0.value != .unrecordedTombstone }.keys.sorted()),
                ("blocked by a deletion", missing.filter { $0.value == .unrecordedTombstone }.keys.sorted()),
            ].filter { !$0.1.isEmpty }
        }

        var line: String {
            let parts = categories.map { "\($0.0) \($0.1.count): \($0.1.joined(separator: ", "))" }
            return parts.isEmpty ? "nothing to do" : parts.joined(separator: "; ")
        }
    }

    typealias Store = any ModuleStorage & LampSyncRemoteStore

    private(set) var storage: Store
    /// The endpoint, as the settings sync names it. Revisions and records
    /// mean nothing at any other.
    let source: String
    /// How long a write the server took may take to show back. A Synology
    /// sends no ETag with a PUT and can answer a read with the body from
    /// before for a while after.
    var patience: LampSyncConditionalWrite.Patience = .standard

    /// The bundle changed before the write. Retry with the newer copy.
    struct BundleMoved: Error {}

    let database: ModuleDatabase
    let defaults: UserDefaults
    var coordinator: SyncCoordinator?
    var noticeManager: ModuleSyncManager?
    var highlightManager: HighlightManager?
    /// Takes what the app's screens are told, in place of the app's own
    /// notification centre, which only its own library posts to.
    var postNotice: (@MainActor (Notification.Name, [AnyHashable: Any]?) -> Void)?
    var claimedAttempt: ClaimedPassTally.Attempt?

    init(storage: Store, source: String) {
        self.init(storage: storage, source: source, database: .shared, defaults: .standard)
    }

    init(storage: Store, source: String, database: ModuleDatabase, defaults: UserDefaults) {
        self.defaults = defaults
        self.storage = storage
        self.source = source
        self.database = database
    }

    func run(knownArchiveRevision: String? = nil) async throws -> Outcome {
        try await run(knownArchiveRevision: knownArchiveRevision, claims: database.claimedKinds)
    }

    func run(knownArchiveRevision: String?, claims: Set<ModuleType>) async throws -> Outcome {
        // A rescue can commit before a later transfer fails. Include early
        // exits too, so a previously unreadable notice gets another chance.
        guard !claims.isDisjoint(with: [.notes, .devotional]),
              let manager = noticeManager ?? (database.isAppDatabase ? .shared : nil) else {
            return try await performPass(knownArchiveRevision: knownArchiveRevision)
        }
        let result: Result<Outcome, Error>
        do {
            result = .success(try await performPass(knownArchiveRevision: knownArchiveRevision))
        } catch {
            result = .failure(error)
        }
        // A merge can set aside a pair, or the ledger can remove one,
        // even when a later transfer fails or no module changed.
        do {
            try await manager.reloadPendingModuleConflicts()
        } catch {
            libraryPassLogger.warning("Could not reload conflicts after sync: \(PhoneLibrary.errorCase(error), privacy: .public)")
        }
        await manager.readRescueNotices()
        return try result.get()
    }

    private func performPass(knownArchiveRevision: String?) async throws -> Outcome {
        let started = ContinuousClock.now
        do {
            try await Self.checkRecords(database)
        } catch {
            claimedAttempt?.recordsError = ClaimedPassTally.Cause(error)
            throw error
        }
        // Whether the library has moved, asked first and cheaply: while the
        // archive is still there, at the revision this device imported, one
        // HEAD says so without the library being downloaded to learn it. A
        // truly empty library is claimed here before anything is written. A
        // folder this device has synced with and can't find is not one, and
        // one made here is not made again by the rest of the pass.
        var pass = self
        let bundle = try await awaitingBundle(knownArchiveRevision: knownArchiveRevision)
        if let pause = bundle.pause { return .moving(pause) }
        do {
            pass.storage = try await LampSyncLibraryPass.requiringItsFolder(storage, at: source, of: database.phone.library)
            if !bundle.isRead {
                _ = try await LampSyncSettingsStore.readOrClaim(
                    from: pass.storage, knownArchiveRevision: knownArchiveRevision, patience: patience
                )
            }
        } catch LampSyncSettingsStore.StoreError.notMigrated(let revision) {
            let phone = try await Self.isThisDevicesOwnLibrary(in: storage, source: source,
                                                               archiveRevision: revision, defaults: defaults)
            checks?.earlierLibrary(at: source, phone: phone)
            return phone ? .phoneLibrary : .notMigrated(archiveRevision: revision)
        }

        // The bundle exists even if the handover or first transfer fails.
        checks?.earlierLibrary(at: source, phone: nil)
        try await handOverQueuedDeletions()
        return try await pass.runCore(started: started)
    }

    nonisolated static let rejectedHighlightsKey = "LibrarySync.rejectedHighlights.v1"

    private static let settingsFileRevisionsKey = "LibrarySync.settingsFileRevisions.v1"

    /// A Lamp Bible before 1.2.0 on iCloud Drive never reads the bundle: it
    /// goes on writing the settings file the new sync left behind, and what
    /// it does there is not seen. That file moving since the last pass means
    /// such a device is still syncing here. Its first sighting only sets the
    /// baseline.
    func olderDeviceIsWriting() async -> Bool {
        guard let current = try? await storage.revision(path: LampSyncLayout.userSettingsPath) else {
            return false
        }
        var seen = (defaults.dictionary(forKey: Self.settingsFileRevisionsKey) as? [String: String]) ?? [:]
        let previous = seen[source]
        seen[source] = current
        defaults.set(seen, forKey: Self.settingsFileRevisionsKey)
        guard let previous else { return false }
        return !LampSyncConditionalWrite.namesSameRevision(previous, current)
    }

    /// Where the phone keeps its writings' documents, a folder for each
    /// writing as core names it. Every change goes through the store, which
    /// locks each file, so a save in the editor and a pass taking a download
    /// in never write over each other.
    nonisolated static var documentStore: LampWritingDocumentStore {
        ModuleDatabase.shared.roots.documentStore
    }

    nonisolated static func documentStore(in documents: URL) -> LampWritingDocumentStore {
        LampWritingDocumentStore(rootURL: documents.appendingPathComponent("WritingWorkspaces", isDirectory: true))
    }

    /// Held while a document is deleted here and while a pass takes one in.
    nonisolated static let documentChanges = NSLock()

    /// What a kept copy of this device's edits is named after.
    @MainActor static var deviceName: String { UIDevice.current.name }

    /// Refusals describe the device, even if the owner has renamed it.
    static var here: String { here(for: UIDevice.current.userInterfaceIdiom) }

    static func here(for idiom: UIUserInterfaceIdiom, onMac: Bool = ProcessInfo.processInfo.isiOSAppOnMac) -> String {
        if onMac { return "this Mac" }
        return idiom == .pad ? "this iPad" : "this iPhone"
    }

    /// A document the writer deleted here, as they last saw it (`seen`):
    /// removed, and its deletion recorded for the server this device syncs
    /// with (`source`, nil for none) and every other it was sent to or taken
    /// from, so every other device removes its copy too, and a server synced
    /// with again later doesn't bring it back. Checked and removed under the file's lock: a copy sync brought
    /// in since, which the writer never saw, is kept under a copy's name,
    /// and that name returned.
    @discardableResult
    nonisolated static func deleteDocument(
        writingID: String, name: String, seen: Data, source: String?, device: String,
        documents: LampWritingDocumentStore? = nil, reviews: LampWritingReviewStore? = nil,
        database: ModuleDatabase = .shared, in write: PersonalWriteDoor.Entry
    ) throws -> String? {
        let path = try LampWritingWorkspaceLayout.documentPath(writingID: writingID, name: name)
        // One at a time with a pass taking a download in, so a download
        // can't land between this deletion and its record.
        documentChanges.lock()
        defer { documentChanges.unlock() }
        let documents = documents ?? database.roots.documentStore
        let reviews = reviews ?? database.roots.reviewStore
        let copy: String?
        if database.isSyncClaimed {
            let date = Date()
            let removal = try documents.removeDocument(
                path: path, agreedDigest: LampSyncContentRevision.digest(for: seen), localDevice: device,
                at: date, source: .localRemoval
            )
            copy = removal.copy?.url.lastPathComponent.precomposedStringWithCanonicalMapping
            do {
                try LampSyncRemovedModules.update(inLibraryAt: database.phone.library.rootURL) {
                    $0.record(path, at: LampSyncSavedAt.milliseconds(date))
                }
            } catch {
                libraryPassLogger.error("Could not queue file removal: \(PhoneLibrary.errorCase(error), privacy: .public)")
                Notice.deletionNotRecorded()
            }
        } else {
            copy = try documents.remove(
                path: path, agreedDigest: LampSyncContentRevision.digest(for: seen), localDevice: device,
                source: .localRemoval
            )
            for endpoint in Set(try database.syncSources(recording: path)).union(source.map { [$0] } ?? []) {
                try database.recordSyncLocalDeletion(source: endpoint, path: path)
            }
        }
        // Its marks go with it, or with the copy sync brought in since,
        // whose body they were made of. The file has gone either way, so
        // marks left behind don't undo that.
        do {
            try documentMarks(
                writingID: writingID, document: name, keptAs: copy, source: source,
                reviews: reviews, database: database, in: write
            )
        } catch {
            libraryPassLogger.error("Could not clear a deleted file’s marks: \(PhoneLibrary.errorCase(error), privacy: .public)")
        }
        return copy
    }

    /// Where the phone keeps its writings' review marks: in its documents,
    /// laid out as the server lays them out, one file per writing. Every
    /// change goes through the store, which locks each file, so a clear in
    /// the editor and a pass taking a download in never write over each
    /// other.
    nonisolated static var reviewStore: LampWritingReviewStore {
        ModuleDatabase.shared.roots.reviewStore
    }

    /// A document's marks once its body moved or went (`LampWritingDocumentReview`):
    /// moved to the copy its body was kept as (`keptAs`), or gone with it.
    /// Either way the record left behind is deleted on the server this
    /// device syncs with (`source`) and every other the path was sent to or
    /// taken from; a pass deletes those of a document deleted here that never
    /// reached this device. Nothing where it has no marks here.
    nonisolated static func documentMarks(
        writingID: String, document: String, keptAs copy: String?, source: String?,
        reviews: LampWritingReviewStore = reviewStore, database: ModuleDatabase = .shared,
        in write: PersonalWriteDoor.Entry
    ) throws {
        // A writing whose id makes no review file's name has no marks to
        // move or sweep.
        guard let url = try? reviews.url(writingID: writingID, document: document),
              FileManager.default.fileExists(atPath: url.path) else { return }
        defer {
            if database.isAppDatabase {
                Task { @MainActor in NotificationCenter.default.post(name: .writingReviewsDidChange, object: nil) }
            }
        }
        let now = Int64(Date().timeIntervalSince1970 * 1_000)
        let deletions = try copy.map {
            try LampWritingDocumentReview.moved(document, to: $0, writingID: writingID, in: reviews, now: now)
        } ?? LampWritingDocumentReview.removed(document, writingID: writingID, in: reviews, now: now)
        if database.isSyncClaimed {
            do {
                try LampSyncRemovedModules.update(inLibraryAt: database.phone.library.rootURL) { queue in
                    for (path, at) in deletions { queue.record(path, at: at) }
                }
            } catch {
                libraryPassLogger.error("Could not queue marks’ removal: \(PhoneLibrary.errorCase(error), privacy: .public)")
                Notice.deletionNotRecorded()
            }
            return
        }
        for (path, at) in deletions {
            let time = Date(timeIntervalSince1970: Double(at) / 1_000)
            for endpoint in Set(try database.syncSources(recording: path)).union(source.map { [$0] } ?? []) {
                try database.recordSyncLocalDeletion(source: endpoint, path: path, at: time)
            }
        }
    }

    static func confirmsByReading(_ kind: LampSyncFileKind) -> Bool {
        switch kind {
        case .module(let content): [.notes, .devotionals, .highlights].contains(content)
        case .devotionalMedia, .noteMedia, .bookMedia, .commentaryMedia, .dictionaryMedia,
             .writingReview, .writingDocument: true
        case .deck, .deckAsset, .workspaceFile: false
        }
    }

    nonisolated static func isTemporaryMedia(_ url: URL) -> Bool {
        let name = url.lastPathComponent
        return name.hasPrefix(".") && name.hasSuffix(".tmp")
    }

    /// The files under `directory` of `documents`, by server path: the
    /// directory's own name, then each file's path within it. On a device the
    /// walk names each file under /private/var though Documents is under
    /// /var, so both are standardized before one is taken from the other, as
    /// core takes a book's pictures.
    nonisolated static func mediaFiles(
        in documents: URL, directory: String, under prefix: String? = nil
    ) -> [String: URL] {
        let root = documents.appendingPathComponent(directory, isDirectory: true)
        guard let files = FileManager.default.enumerator(
            at: root, includingPropertiesForKeys: [.isRegularFileKey]
        ) else { return [:] }
        var media: [String: URL] = [:]
        for case let url as URL in files
        where (try? url.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile) == true {
            guard !isTemporaryMedia(url), let relative = LampPath.relativePath(of: url, under: root) else { continue }
            let path = "\(directory)/\(relative)"
            if let prefix, LampPath.removingPrefix(prefix, from: path) == nil { continue }
            media[path] = url
        }
        return media
    }

    nonisolated static func moduleType(of path: String) -> ModuleType? {
        guard case .module(let kind) = LampSyncFolderLayout.kind(of: path) else { return nil }
        switch kind {
        case .translations: return .translation
        case .dictionaries: return .dictionary
        case .commentaries: return .commentary
        case .books: return .book
        case .devotionals: return .devotional
        case .notes: return .notes
        case .plans: return .plan
        case .highlights: return .highlights
        case .quizzes: return .quiz
        // No default: a kind core adds must be mapped here, or it would be
        // planned, installed as nothing and never claimed.
        }
    }

    nonisolated static func moduleType(of kind: LampPersonalItemKind) -> ModuleType {
        switch kind {
        case .note: .notes
        case .devotional: .devotional
        case .highlightSet, .highlight, .highlightTheme: .highlights
        }
    }

    /// Whether a wipe erases what this path holds. A notes or writing module
    /// counts by its folder: an installed one can't be told apart here.
    nonisolated static func isPersonal(_ path: String) -> Bool {
        switch LampSyncFolderLayout.kind(of: path) {
        case .module: moduleType(of: path).map(PersonalConversionPreflight.kinds.contains) ?? false
        case .writingDocument, .writingReview, .devotionalMedia, .noteMedia: true
        case .bookMedia, .commentaryMedia, .dictionaryMedia, .deck, .deckAsset, .workspaceFile, nil: false
        }
    }

    nonisolated static func digest(_ data: Data) -> String {
        SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    }
}

// MARK: - Removing a module

/// Sync's queue of deletions can't be read, so the module stays installed.
struct RemovalRefused: LocalizedError, Equatable {
    var errorDescription: String? { "Lamp couldn’t record the deletion for sync, so nothing was deleted." }
}

/// Removing the module failed partway, with its deletion queued, and what is
/// left can't be read.
struct RemovalUnfinished: LocalizedError, Equatable {
    var errorDescription: String? {
        "Lamp couldn’t finish. If it has gone from here, sync will delete it from your other devices too."
    }
}

extension ModuleDatabase {
    /// Records a personal module's removal for the server, in the write that
    /// removed it. Recorded any later, it could follow a wipe that forgot
    /// which servers had the module. It would then be for none of them, and
    /// the module would come back once.
    ///
    /// Not for one the library was asked to queue itself. `stamp` is the
    /// library's own for an editable module. `source` is the server this
    /// device syncs with, nil for none.
    @concurrent nonisolated func recordRemoval(
        of moduleID: String, type: ModuleType, source: String?, stamp: Int64? = nil, in write: PersonalWriteDoor.Entry
    ) async {
        guard let path = try? LampSyncFolderLayout.modulePath(kind: .init(type), moduleID: moduleID),
              LampSyncLocalDeletion.target(of: path).isAllowed else { return }
        do {
            #if DEBUG
            LibrarySyncPass.readingRecords?()
            #endif
            let recorded = try await recordingBeforeSyncClaim { db in
                if [.notes, .devotional].contains(type), isClaimed(type) {
                    try forgetPersonalModuleRecords(path, queuingAt: source, stamp: stamp, in: db)
                } else if let source {
                    try recordModuleRemoval(type: type, moduleId: moduleID, source: source, in: db)
                }
            }
            guard !recorded else { return }
        } catch {
            libraryPassLogger.error("Could not record module removal: \(PhoneLibrary.errorCase(error), privacy: .public)")
            return
        }
        do {
            try LampSyncRemovedModules.update(inLibraryAt: phone.library.rootURL) {
                $0.record(path, at: stamp ?? Self.nowMilliseconds())
            }
        } catch {
            libraryPassLogger.error("Could not queue module removal: \(PhoneLibrary.errorCase(error), privacy: .public)")
            Notice.deletionNotRecorded()
        }
    }

    /// Runs `record` where the old rows still hold what this device syncs.
    /// False says it didn't, and the library's queue has to hold it.
    ///
    /// The sync claim can land while this waits, so the write itself asks. One
    /// made before the claim is handed over with the rest, and may have been
    /// sent by the time this returns: queued again, it would have a later
    /// date, and delete what replaced it.
    @concurrent nonisolated fileprivate func recordingBeforeSyncClaim(
        _ record: (Database) throws -> Void
    ) async throws -> Bool {
        let claimed = isSyncClaimed
        #if DEBUG
        await LibrarySyncPass.beforeRecordingRemoval?()
        #endif
        guard !claimed else { return false }
        let recorded = try write { db in
            guard try Self.syncClaimed(in: db) == nil else { return false }
            try record(db)
            return true
        }
        #if DEBUG
        await LibrarySyncPass.afterRecordingRemoval?()
        #endif
        return recorded
    }

    /// Only what this device synced: a path it never had a record of
    /// is not its to tombstone.
    nonisolated func recordModuleRemoval(type: ModuleType, moduleId: String, source: String, in db: Database) throws {
        for record in try SyncFileRecord.filter(Column("source") == source).order(Column("path")).fetchAll(db)
        where record.isFor(moduleId, type: type) && LampSyncLocalDeletion.target(of: record.path).isAllowed {
            try recordSyncLocalDeletion(source: source, path: record.path, milliseconds: Self.nowMilliseconds(),
                                        in: db, onlyIfRecorded: true)
        }
    }

    /// Clears away what can't be read as the queue of removals, for a wipe.
    /// The queue itself stays: what was removed before the wipe still goes
    /// from the servers that had it, and from no other. One that names none
    /// is judged by the next pass, which has no record of what the wipe erased.
    ///
    /// Only once the erase has committed, and with the door shut. Each step
    /// leaves what the next needs, so a wipe stopped in between does it all
    /// again.
    func removeDamagedRemovals() throws {
        let root = phone.library.rootURL
        var files = FileManager.default
        #if DEBUG
        if let refusing = Self.removalFiles { files = refusing }
        #endif
        // `read` refuses a link or a folder, which would hold the wipe open,
        // and sets a damaged queue aside.
        try LampSyncRemovedModules.setAsideWhatIsNoQueue(inLibraryAt: root, fileManager: files)
        _ = try LampSyncRemovedModules.read(fromLibraryAt: root, fileManager: files)
        // What was set aside, now or by an earlier sync, names what was
        // erased. Removing a link leaves what it points to.
        let names: [String]
        do { names = try files.contentsOfDirectory(atPath: root.path) } catch CocoaError.fileReadNoSuchFile { return }
        for name in names where Self.isDamagedQueue(name) {
            try files.removeItem(at: root.appendingPathComponent(name))
        }
    }

    /// As core names a queue it sets aside.
    private static func isDamagedQueue(_ name: String) -> Bool {
        let prefix = ".lamp-sync-removed-modules-damaged-", suffix = ".json"
        return name.hasPrefix(prefix) && name.hasSuffix(suffix)
            && UUID(uuidString: String(name.dropFirst(prefix.count).dropLast(suffix.count))) != nil
    }

    #if DEBUG
    /// For a test to have core denied the queue.
    @TaskLocal static var removalFiles: FileManager?
    #endif
}

extension ModuleSyncManager {
    /// An installed module the user removed here, already gone from the
    /// database. A wipe leaves these alone, so this needs no place inside its
    /// door; `ModuleDatabase.recordRemoval` is for what a wipe erases, whose
    /// removal has to be recorded before one forgets the servers that had it.
    ///
    /// Each file this device synced for it is recorded as deleted, and the
    /// next pass tombstones it and reaps the copy. Deleting the files
    /// directly would leave no record of the deletion: absence never deletes
    /// anything, so another device would put its copy back. A library not
    /// moved yet is not this device's to change.
    func removeFromLibrary(
        type: ModuleType, moduleId: String, storage: ModuleStorage?
    ) async {
        guard !PersonalConversionPreflight.kinds.contains(type) else {
            libraryPassLogger.error("Refused to record a personal removal outside its write")
            return
        }
        await recordInstalledRemoval(type: type, moduleId: moduleId, source: await LibrarySyncPass.activeSource(for: storage))
        await scheduleRemoval(at: storage)
    }

    /// `source` is the server this device syncs with, nil for none.
    @concurrent func recordInstalledRemoval(type: ModuleType, moduleId: String, source: String?) async {
        guard let path = try? LampSyncFolderLayout.modulePath(kind: .init(type), moduleID: moduleId),
              LampSyncLocalDeletion.target(of: path).isAllowed else { return }
        do {
            let recorded = try await database.recordingBeforeSyncClaim { db in
                guard let source else { return }
                try database.recordModuleRemoval(type: type, moduleId: moduleId, source: source, in: db)
            }
            if !recorded { await recordClaimedRemoval(path) }
        } catch {
            libraryPassLogger.error("Could not record module removal: \(PhoneLibrary.errorCase(error), privacy: .public)")
        }
    }

    /// Has a recorded removal sent soon, where this device syncs.
    func scheduleRemoval(
        at storage: ModuleStorage?,
        inUse: @MainActor (any LibraryEndpoint) -> Bool = { LibrarySyncPass.isInUse(at: $0) },
        schedule: @MainActor (any LibraryEndpoint) -> Void = { LibrarySyncPass.schedule(on: $0) }
    ) async {
        if let endpoint = libraryEndpoint(for: storage), await inUse(endpoint) { await schedule(endpoint) }
    }

    @concurrent private func recordClaimedRemoval(_ path: String) async {
        do {
            #if DEBUG
            LibrarySyncPass.readingRecords?()
            #endif
            try LampSyncRemovedModules.update(inLibraryAt: database.phone.library.rootURL) {
                $0.record(path, at: ModuleDatabase.nowMilliseconds())
            }
        } catch {
            libraryPassLogger.error("Could not queue module removal: \(PhoneLibrary.errorCase(error), privacy: .public)")
            Notice.deletionNotRecorded()
        }
    }
}

// MARK: - A module imported here

extension ModuleSyncManager {
    /// A module file imported into the old store goes up while its bytes
    /// are in hand: that store keeps no file of its own, so this is
    /// the only time this device could send it. Importing is a choice to use
    /// this copy, so it replaces whatever the server has at the path, written
    /// under the revision there now. The upload is recorded for the manifest.
    @concurrent func publishImportedFile(
        type: ModuleType, moduleId: String, fileName: String,
        to storage: any LibraryEndpoint, contents: () throws -> Data
    ) async throws {
        // Claimed imports are files. Only the pass publishes their bytes
        // and records the revision, never the retired registry row.
        guard !database.isClaimed(type) else { return }
        let data = try contents()
        let path = "\(storage.directoryName(for: type))/\(fileName)"
        let source = storage.librarySource
        let current = try await storage.revision(path: path)
        let revision = try await LampSyncConditionalWrite.write(
            data, to: path, in: storage, condition: current.map { .ifRevision($0) } ?? .ifAbsent
        ).revision(at: path)
        if type == .translation {
            if var translation = try database.getTranslation(id: moduleId) {
                translation.fileHash = revision
                try database.saveTranslation(translation)
            }
        } else if var module = try database.registry.getModule(id: moduleId) {
            module.fileHash = revision
            try database.saveModule(module)
        }
        try database.recordSyncUpload(
            source: source, path: path, digest: LibrarySyncPass.digest(data),
            revision: revision, replacing: current
        )
    }
}


extension LampSyncConditionalWrite.Outcome {
    /// The revision a write produced. Refused, it is the refusal the plan
    /// expects; taken but not yet shown back, nothing is recorded and the
    /// module stays pending, so the next pass finds the file and settles it.
    func revision(at path: String) throws -> String {
        switch self {
        case .written(let revision): return revision
        case .writtenUnconfirmed: throw LampSyncConditionalWrite.Unconfirmed(path: path)
        case .refused: throw LampSyncConditionalWrite.WriteError.conflict
        }
    }
}

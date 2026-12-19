//
//  LibrarySyncPass.swift
//  Lamp Bible
//
//  Design B's pass. Each module is its own file on the server, and those files
//  are the truth. A small settings bundle beside them carries the settings,
//  the preference and deletion ledgers, and the manifest saying which files
//  belong to the library. What a pass does with each file is decided in core
//  (`LampSyncFilePlan`), so this side only gathers what it holds and carries
//  the decisions out.
//

import CryptoKit
import Foundation
import GRDB
import LampCore
import LampModuleKit
import os
import UIKit

private let libraryPassLogger = Logger(subsystem: "com.neus.Lamp-Bible", category: "LibrarySyncPass")

/// Part of the settings bundle that something on this device keeps.
///
/// `change` runs inside the bundle's read-merge-write, once per attempt and
/// each time against a newer bundle, so it only computes. `committed` runs
/// once, with what was written, and is where local state changes.
@MainActor
protocol SettingsBundleParticipant {
    func change(_ bundle: inout LampSyncSettingsBundle, now: Int64) throws
    func committed(_ written: LampSyncSettingsStore.Snapshot) throws
}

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
        // Until the Mac migrates the folder, core reads it as not migrated
        // and iCloud Drive syncs as before.
        return iCloud.libraryEndpoint()
    default:
        return nil
    }
}

/// A pass's work that did not all get done. The rest was, and is recorded;
/// the next pass picks up what is left.
enum LibrarySyncError: LocalizedError, Equatable {
    case incomplete([String])
    /// A deletion of a whole collection, which this device never carries out.
    case collectionKept(String)
    /// A picture that arrived with nowhere here core lets it be kept, such
    /// as through a link: never recorded as taken, so it is tried again.
    case mediaNotKept(String, here: String)
    /// A picture whose name differs only in case from one
    /// already kept here, which the phone's volume takes for the same file:
    /// taken, it would replace the other, and the next pass would take that
    /// one back over it. Neither is replaced; both stay on the server.
    case mediaNameTaken(String, by: String, here: String)
    /// A picture whose place here holds a folder, which the reader may have
    /// made in Files: never removed to make way, with whatever is in it.
    case mediaPlaceIsAFolder(String, here: String)
    /// Another module here is called `writing`, the writing collection's name
    /// on the server since bundle format 4: so the collection cannot take
    /// it, or what arrives as the collection would be taken into that module.
    case writingCollectionNotRenamed(here: String)

    var errorDescription: String? {
        switch self {
        case .incomplete(let failures):
            let first = failures.first ?? ""
            return failures.count > 1
                ? "Some of the library didn't sync: \(first), and \(failures.count - 1) more."
                : "Some of the library didn't sync: \(first)"
        case .collectionKept(let path):
            return "\(path) holds a whole collection, so it is kept here."
        case .mediaNotKept(let path, let here):
            return "\(path) has nowhere on \(here) it can be kept."
        case .mediaNameTaken(let path, let held, let here):
            return "\(path) differs only in case from \(held), already on \(here), so it isn't taken."
        case .mediaPlaceIsAFolder(let path, let here):
            return "\(path) isn't taken: a folder on \(here) is where it would go."
        case .writingCollectionNotRenamed(let here):
            return "Your writing couldn’t take its new name, “writing”, because another module on \(here) already has it. Remove the module called “writing”, then sync. Nothing was changed."
        }
    }
}

/// A Design B pass on this device. The pass itself is core's
/// (`LampSyncBundlePass`), the same one the Mac runs: it orders the work and
/// keeps the records. What is this device's own is around it: whether the
/// library has moved yet, the settings and deletion ledger that share its
/// bundle, the decks it mirrors, and `PhonePassLibrary`, which says what the
/// phone holds and takes in what arrives.
@MainActor
struct LibrarySyncPass {
    enum Outcome: Equatable {
        /// The server still holds the archive: the Mac has not migrated, so
        /// the archive pass runs instead. The phone never migrates.
        case notMigrated(archiveRevision: String?)
        /// Nothing migrated, and only this device ever kept the library: the
        /// person may move it, after updating their other devices. Nothing
        /// syncs until they do.
        case phoneLibrary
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

        init(_ outcome: LampSyncBundlePass.Outcome, blocked: Set<String> = [], preferred: Set<String>) {
            var missing = outcome.missing.mapValues(MissingModule.Cause.init)
            for path in blocked { missing[path] = .unrecordedTombstone }
            self.missing = missing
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

        var line: String {
            let parts = [
                ("deleted here", deletedHere), ("brought down", broughtDown), ("sent", sent),
                ("deletions sent", deletionsSent), ("changed during the pass", changedDuringPass),
                ("fetched again, though held here", fetchedAgain),
                ("deleted elsewhere, but kept here", deletionsNotCarriedOut),
                ("missing", missing.filter { $0.value != .unrecordedTombstone }.keys.sorted()),
                ("blocked by a deletion", missing.filter { $0.value == .unrecordedTombstone }.keys.sorted()),
            ].filter { !$0.1.isEmpty }.map { "\($0.0) \($0.1.count): \($0.1.joined(separator: ", "))" }
            return parts.isEmpty ? "nothing to do" : parts.joined(separator: "; ")
        }
    }

    typealias Store = any ModuleStorage & LampSyncRemoteStore

    let storage: Store
    /// The endpoint, as the settings sync names it. Revisions and records
    /// mean nothing at any other.
    let source: String
    /// Settings and preferences, which live in the same bundle. Made against
    /// the bundle as read, with any versions iCloud kept beside it, and made
    /// again if either moves before the write.
    var makeParticipants: (
        LampSyncSettingsBundle?, [LampSyncSettingsStore.Version]
    ) throws -> [any SettingsBundleParticipant] = { _, _ in [] }
    /// How long a write the server took may take to show back. A Synology
    /// sends no ETag with a PUT and can answer a read with the body from
    /// before for a while after.
    var patience: LampSyncConditionalWrite.Patience = .standard

    var logUnobservedArchive: (String) -> Void = { message in
        libraryPassLogger.warning("Library sync deferred a deletion: \(message, privacy: .private)")
    }

    /// A participant prepared against one bundle met a newer one at the
    /// write: prepare again against what is there now.
    struct BundleMoved: Error {}

    private let database: ModuleDatabase
    let defaults: UserDefaults
    var noticeManager: ModuleSyncManager?
    var highlightManager: HighlightManager?
    private var onSettled: ((LampSyncLibraryManifest) -> Void)?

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

    private func run(knownArchiveRevision: String?, claims: Set<ModuleType>) async throws -> Outcome {
        // A rescue can commit before a later transfer fails. Include early
        // exits too, so a previously unreadable notice gets another chance.
        guard !claims.isDisjoint(with: [.notes, .devotional]),
              let manager = noticeManager ?? (database.isAppDatabase ? .shared : nil) else {
            return try await performPass(knownArchiveRevision: knownArchiveRevision, claims: claims)
        }
        let result: Result<Outcome, Error>
        do {
            result = .success(try await performPass(knownArchiveRevision: knownArchiveRevision, claims: claims))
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

    private func performPass(knownArchiveRevision: String?, claims: Set<ModuleType>) async throws -> Outcome {
        // The server calls the writing collection `writing`. Until it has that
        // name here too, what arrives as `Writing/writing.lamp` would be taken
        // into whatever module is called `writing`, so nothing syncs.
        if !claims.contains(.devotional) {
            guard database.nameWritingCollectionIfItCan() else {
                throw LibrarySyncError.writingCollectionNotRenamed(here: Self.here)
            }
            DevotionalMediaStorage.moveFormatThreeWritingMedia(
                renamingTheCollectionsFolder: database.writingCollectionHasItsNewName(), documents: database.documentsURL
            )
        }
        // Whether the library has moved, asked first and cheaply: while the
        // archive is still there, at the revision this device imported, one
        // HEAD says so without the library being downloaded to learn it. A
        // truly empty library is claimed here before anything is written.
        let initial: LampSyncSettingsStore.Snapshot
        do {
            initial = try await LampSyncSettingsStore.readOrClaim(
                from: storage, knownArchiveRevision: knownArchiveRevision, patience: patience
            )
        } catch LampSyncSettingsStore.StoreError.notMigrated(let revision) {
            if try await Self.isThisDevicesOwnLibrary(in: storage, source: source, archiveRevision: revision) {
                return .phoneLibrary
            }
            return .notMigrated(archiveRevision: revision)
        }

        // The library is an actor of its own, so what it reads and writes
        // runs off the main thread.
        let library = PhonePassLibrary(
            storage: storage, source: source, deviceName: Self.deviceName,
            here: Self.here, database: database, claims: claims,
            onHighlightFolds: { folds in
                let manager = highlightManager ?? (database.isAppDatabase ? .shared : nil)
                await manager?.applyFolds(folds, defaults: defaults)
            }
        )
        let foldsBefore = claims.contains(.highlights) ? await database.phone.library.highlightSetFoldCount : nil
        let result: Result<Outcome, Error>
        do {
            result = .success(try await sync(library, initial: initial.bundle.manifest))
        } catch {
            result = .failure(error)
        }
        // Flush any installs left by a pass that threw before core finished
        // the batch, then notify open lists once, however the pass ended.
        await library.finishInstalling()
        // An operation can throw after committing a fold.
        await library.reportHighlightFolds()
        var changed = await library.takeChangedModuleTypes()
        // A throw between the commit and its report still requires a reload.
        if case .failure = result, let foldsBefore,
           await database.phone.library.highlightSetFoldCount != foldsBefore {
            changed.insert(.highlights)
        }
        if claims.contains(.notes) {
            do {
                if try await database.phone.refreshEditableNotes() { changed.insert(.notes) }
            } catch {
                libraryPassLogger.warning("Could not refresh editable notes after sync: \(PhoneLibrary.errorCase(error), privacy: .public)")
            }
        }
        if claims.contains(.devotional) {
            do {
                if try await database.phone.refreshEditableWriting() { changed.insert(.devotional) }
            } catch {
                libraryPassLogger.warning("Could not refresh writing after sync: \(PhoneLibrary.errorCase(error), privacy: .public)")
            }
        }
        if database.isAppDatabase, !changed.isEmpty {
            NotificationCenter.default.post(
                name: .libraryModulesDidChange, object: nil,
                userInfo: [LibraryModulesChange.typesKey: changed]
            )
        }
        await library.cleanUp()
        return try result.get()
    }

    /// The pass once the library has moved, with this pass's library.
    private func sync(
        _ library: PhonePassLibrary, initial: LampSyncLibraryManifest
    ) async throws -> Outcome {
        let claims = library.claims
        let stored = try await library.recordsForPass()
        let rejected = claims.contains(.highlights) ? rejectedHighlights : [:]
        var records = await library.seeded(stored, comparingWith: initial, rejected: rejected)
        var blocked = PhonePassLibrary.Blocked()
        // The records as the pass began, for the modules it leaves though
        // another device deleted them: core forgets a path it asked to have
        // deleted, and forgotten, an edit made here would read as nothing
        // this device held.
        let recordsAtStart = records
        // A folder listing has no revisions. Core takes a listed member's
        // revision from the bundle it opened. Neither alone confirms a seed.
        let listed = OSAllocatedUnfairLock(initialState: Set<LampExactID>())
        var engineStore: any LampSyncRemoteStore = storage
        if var cloud = storage as? ICloudLibraryStorage {
            let seeds = Set((recordsAtStart.sources[source]?.files ?? [:]).compactMap { path, record in
                record.uploadedDigest != nil && stored.record(path, in: source) == nil ? LampExactID(path) : nil
            })
            if !seeds.isEmpty {
                cloud.onListing = { items in
                    listed.withLock { paths in
                        for item in items where !item.isDirectory && seeds.contains(LampExactID(item.path)) {
                            paths.insert(LampExactID(item.path))
                        }
                    }
                }
                engineStore = cloud
            }
        }
        var openedManifest: LampSyncLibraryManifest?
        func discardUnconfirmedSeeds(failed: Bool) {
            guard storage is ICloudLibraryStorage else { return }
            for (path, seed) in recordsAtStart.sources[source]?.files ?? [:]
            where stored.record(path, in: source) == nil && records.record(path, in: source) == seed {
                let member = openedManifest?.entry(at: path)
                let confirmed = !failed && member?.isMember == true
                    && LampSyncConditionalWrite.namesSameRevision(member?.revision, seed.installedRevision)
                    && listed.withLock { $0.contains(LampExactID(path)) }
                if blocked.contains(path) || (seed.uploadedDigest != nil && !confirmed) {
                    records.forget(path, in: source)
                }
            }
        }
        // A document made again here under a name deleted here, before the
        // deletion went up, replaces the copy the deletion took: planned as
        // changed since that copy, whatever its bytes, so it goes up over it
        // rather than being taken for it or by an edit made elsewhere.
        let documents = Self.documentStore(in: database.documentsURL)
        let heldDocuments = try documents.held()
        for change in try database.pendingManifestChanges(source: source)
        where change.change == .delete && LampSyncFolderLayout.kind(of: change.path) == .writingDocument
            && heldDocuments[change.path] != nil {
            var record = records.record(change.path, in: source)
                ?? LampSyncFileRecords.Record(installedRevision: change.revision)
            record.uploadedDigest = nil
            records.sources[source, default: LampSyncFileRecords.Source()].files[change.path] = record
        }
        // Not the record of a copy deleted here before it was taken in: kept,
        // as a document deleted during the pass keeps its record, it would
        // date the deletion after an edit this device never saw.
        func settleDocumentRecords(_ deletedWhileTakenIn: Set<String>) {
            for path in deletedWhileTakenIn { records.sources[source]?.files[path] = nil }
        }
        // Edited here while the pass ran: as before it, so the next pass
        // sees the module still held and weighs its edit against the
        // deletion (`LampSyncFilePlan`, saved here after the deletion).
        func restoreKeptRecords(_ kept: Set<String>) {
            for path in kept {
                records.sources[source, default: LampSyncFileRecords.Source()].files[path] =
                    recordsAtStart.sources[source]?.files[path]
            }
        }
        let carried = try database.pendingManifestWrites(source: source)
        var ledger = LampSyncBundleLedgers.Contribution(personal: .init())
        var personalStamp: Int64?
        var participants: [any SettingsBundleParticipant] = []
        var prepared: Set<String> = []

        var installedWithoutAgreement = Set<LampExactID>()
        let engine = LampSyncBundlePass(store: engineStore, library: library, source: source)
        let outcome: LampSyncBundlePass.Outcome
        do {
            outcome = try await engine.run(
                gathering: {
                    var gathered = try await library.gather()
                    if !library.collectionClaims.isEmpty {
                        // A pick can restore a deleted item after receiving.
                        // Publish its presence with the module, and include
                        // item deletions made before a newly queued removal.
                        if await library.adoptedCollections || gathered.deletedLocally.keys.contains(where: {
                            library.claimedCollection(LampSyncFolderLayout.kind(of: $0)) != nil
                        }) {
                            ledger = try await library.contribution()
                        }
                        gathered.installedWithoutAgreement = { installedWithoutAgreement.insert(LampExactID($0)) }
                    }
                    blocked = await library.blocked
                    // A writing's documents change in place, and no folder
                    // listing reaches them: the manifest names each, and
                    // each is asked for in turn, as the Mac asks. Core asks
                    // after the rest (`LampSyncBundlePass.asksForRevision`),
                    // young deletions among them, so a removal that failed is
                    // tried again.
                    let manifest = await library.opened?.manifest
                    let asked = (manifest?.paths ?? []).filter { path in
                        guard let entry = manifest?.entry(at: path) else { return false }
                        return entry.kind == .writingDocument && entry.isMember && !blocked.contains(path)
                    }
                    for path in asked.sorted() {
                        if let revision = try await storage.revision(path: path) {
                            gathered.extraListing[path] = revision
                        }
                    }
                    return gathered
                },
                records: &records,
                mergingVersion: { bundle, version in
                    // Only versions the settings were prepared with: one that
                    // landed since would be resolved without this device
                    // having merged its settings.
                    guard prepared.contains(version.revision) else {
                        throw LampSyncBundlePass.PrepareAgain()
                    }
                    try bundle.merge(version: version.bundle)
                },
                plannedKinds: { Self.isPlanned($0) && !blocked.kinds.contains($0) },
                // Notes, writings, highlights and attachments are small, and
                // a write the server took must be seen back before it is
                // recorded; the Synology can answer with the body from before.
                confirmByReading: { Self.confirmsByReading($0) },
                patience: patience,
                receiving: { snapshot in
                    try await library.receive(snapshot.bundle)
                    // A bundle retry prepares a new contribution without
                    // gathering files again. Only the first stamp was sent.
                    if openedManifest == nil {
                        personalStamp = try await library.personalStamp()
                        openedManifest = snapshot.bundle.manifest
                    }
                    ledger = try await library.contribution()
                    await library.open(snapshot.bundle)
                    prepared = Set(snapshot.versions.map(\.revision))
                    participants = try makeParticipants(snapshot.bundle, snapshot.versions)
                },
                contributing: { bundle in
                    let now = ModuleDatabase.nowMilliseconds()
                    // The old store publishes hand imports immediately.
                    // The manifest learns of those writes now.
                    for write in carried where !blocked.contains(write.path) {
                        bundle.manifest = try bundle.manifest.recordingWrite(
                            write.path, revision: write.revision, replacing: write.replacing,
                            at: max(write.at, now)
                        )
                    }
                    do {
                        try ledger.apply(to: &bundle)
                        for participant in participants {
                            try participant.change(&bundle, now: now)
                        }
                    } catch is BundleMoved {
                        throw LampSyncBundlePass.PrepareAgain()
                    }
                }
            )
        } catch {
            // What was written before it stopped is real; keep its records.
            settleDocumentRecords(await library.deletedWhileTakenIn)
            restoreKeptRecords(await library.keptThoughDeletedElsewhere)
            discardUnconfirmedSeeds(failed: true)
            try? await saveRecords(records, library: library, beforeFailure: recordsAtStart,
                                   excluding: installedWithoutAgreement)
            throw error
        }
        for message in outcome.unobservedArchiveMessages {
            logUnobservedArchive(message)
        }
        settleDocumentRecords(await library.deletedWhileTakenIn)
        let kept = await library.keptThoughDeletedElsewhere
        restoreKeptRecords(kept)
        discardUnconfirmedSeeds(failed: !outcome.failures.isEmpty)
        try await saveRecords(records, library: library, settled: outcome.settled,
                              agreed: outcome.uploaded + outcome.installed + outcome.alreadyInStep,
                              excluding: installedWithoutAgreement)

        guard let written = outcome.written else { throw LampSyncSettingsStore.StoreError.tooManyAttempts }
        if LampSyncBundleLedgers.personalDeletions(in: written.bundle) != nil {
            try await library.receive(written.bundle)
        }
        for participant in participants { try participant.committed(written) }
        // Not a deletion the pass left out, its file asked about and no
        // answer had: it waits for the next.
        // A document's record, kept through its deletion to date it, goes
        // with the deletion once carried, unless the file is held again: a
        // reap that failed, or found nothing, would otherwise leave it naming
        // a file deleted here as one kept here against a deletion elsewhere.
        let deferred = Set(outcome.deferred)
        let cleared = await library.carriedDeletions.filter { !deferred.contains($0.path) && !blocked.contains($0.path) }
        let heldNow = try documents.held()
        let writes = carried.filter { !blocked.contains($0.path) }
        try database.clearPendingManifestChanges(writes + cleared, forgetting: cleared.filter {
            LampSyncFolderLayout.kind(of: $0.path) == .writingDocument && heldNow[$0.path] == nil
        })
        var report = Report(outcome, blocked: blocked.paths, preferred: await library.preferredPaths)
        let deferredMerges = await library.deferredMerges
        report.broughtDown.removeAll(where: deferredMerges.contains)
        report.changedDuringPass = Array(Set(report.changedDuringPass).union(deferredMerges)).sorted()
        if database.isAppDatabase {
            Self.markPassSettled()

            if await olderDeviceIsWriting() {
                SyncCoordinator.shared.olderDeviceSyncing = true
            }
            if let unsupplied = try? await library.unsuppliedAttachments(manifest: written.bundle.manifest) {
                SyncCoordinator.shared.unsuppliedAttachments = unsupplied
            }
            // By the module each path is held as here: a read-only module's file
            // name need not be its ID.
            let heldModules = await library.heldModules
            if let reason = blocked.listingFailure {
                SyncCoordinator.shared.libraryCheckFailed(source: source, reason: reason)
            } else {
                SyncCoordinator.shared.recordMissingModules(
                    report.missing, source: source,
                    moduleIDs: report.missing.keys.reduce(into: [:]) { ids, path in ids[path] = heldModules[path]?.id }
                )
            }
        }

        var failures = outcome.failures
        do {
            let manifest = written.bundle.manifest
            let decks = try await PresentationDeckSync.pull(
                from: storage,
                deletions: written.bundle.deckDeletions,
                libraryHas: { manifest.entry(at: $0)?.isMember == true },
                into: database.isAppDatabase ? .shared : PresentationDeckStorage(
                    documentsURL: database.documentsURL, defaults: defaults
                ),
                isAppDatabase: database.isAppDatabase
            )
            // Files a deck wanted that couldn't be fetched don't fail the
            // pass, which would leave its revision unremembered and the poll
            // running it again every 30 seconds: they're retried on their own.
            if database.isAppDatabase { PresentationDeckSync.recordUnfetched(decks.unfetched) }
            if !decks.unfetched.isEmpty {
                print("[LibrarySync] decks: \(decks.unfetched.count) file(s) not fetched, tried again later: \(decks.unfetched.sorted().joined(separator: ", "))")
            }
        } catch {
            failures.append("mirroring decks: \(error.localizedDescription)")
        }
        // Core counts as deleted what it asked to have deleted; one kept for
        // an edit made while the pass ran is said as such.
        let keptHere = report.deletedHere.filter(kept.contains)
        if !keptHere.isEmpty {
            report.deletedHere.removeAll(where: kept.contains)
            report.changedDuringPass = Array(Set(report.changedDuringPass).union(keptHere)).sorted()
        }
        print("[LibrarySync] \(report.line)")
        for failure in failures { print("[LibrarySync] \(failure)") }
        // A module marked for publishing is settled once what it exports is
        // what the records say was sent. One edited while the pass ran stays
        // marked, so the pass its edit asks for still has it to send.
        for type in [ModuleType.notes, .devotional, .highlights] where !claims.contains(type) {
            for id in try database.pendingModulePublications(type: type) {
                guard let module = try database.registry.oldModule(id: id, excluding: claims) else {
                    try database.clearPendingModulePublication(moduleId: id)
                    continue
                }
                let path = "\(storage.directoryName(for: type))/\(id).lamp"
                // The library exports off the main thread: an edit made while
                // it does has its own mark, which is kept by the count moving.
                let changes = try? database.devotionalCollectionChanges(moduleID: id)
                if let sent = records.record(path, in: source)?.uploadedDigest,
                   sent == (try? await library.exportDigest(module)),
                   changes == (try? database.devotionalCollectionChanges(moduleID: id)) {
                    try database.clearPendingModulePublication(moduleId: id)
                }
            }
        }
        // Refusals are reported, but polling again cannot resolve them.
        if let personalStamp, await !library.personalWorkFailed {
            var stamps = defaults.dictionary(forKey: Self.personalStampsKey) ?? [:]
            stamps[source] = personalStamp
            defaults.set(stamps, forKey: Self.personalStampsKey)
        }
        guard failures.isEmpty else { throw LibrarySyncError.incomplete(failures) }
        onSettled?(written.bundle.manifest)
        return .synced(bundleRevision: written.revision, report: report)
    }

    nonisolated static let rejectedHighlightsKey = "LibrarySync.rejectedHighlights.v1"

    private var rejectedHighlights: [LampExactID: String] {
        let stored = defaults.dictionary(forKey: Self.rejectedHighlightsKey)?[source] as? [String: String] ?? [:]
        return Dictionary(uniqueKeysWithValues: stored.map { (LampExactID($0.key), $0.value) })
    }

    private func saveRecords(
        _ records: LampSyncFileRecords, library: PhonePassLibrary, settled: [String] = [],
        agreed: [String] = [], beforeFailure: LampSyncFileRecords? = nil, excluding: Set<LampExactID>
    ) async throws {
        let saved = try await library.saveRecords(records, settled: settled)
        if !library.collectionClaims.isEmpty {
            await library.saveModuleAgreements(records, agreed: agreed, beforeFailure: beforeFailure,
                                             excluding: excluding)
        }
        if library.claims.contains(.highlights) { saveRejectedHighlights(saved) }
        // A failed pass also saves partial progress. A failed save must
        // leave the erasure queued for the next pass.
        if let pending = await library.pendingErasure {
            try await database.phone.library.clearPendingErasure(pending)
        }
    }

    private func saveRejectedHighlights(_ saved: [LampExactID: String]) {
        var all = defaults.dictionary(forKey: Self.rejectedHighlightsKey) ?? [:]
        guard !saved.isEmpty || all[source] != nil else { return }
        if saved.isEmpty {
            all[source] = nil
        } else {
            all[source] = Dictionary(saved.map { ($0.key.string, $0.value) }, uniquingKeysWith: { _, last in last })
        }
        defaults.set(all, forKey: Self.rejectedHighlightsKey)
    }

    private static let settingsFileRevisionsKey = "LibrarySync.settingsFileRevisions.v1"

    /// A Lamp Bible before 1.2.0 on iCloud Drive never reads the bundle: it
    /// goes on writing the settings file the new sync left behind, and what
    /// it does there is not seen. That file moving since the last pass means
    /// such a device is still syncing here. Its first sighting only sets the
    /// baseline.
    private func olderDeviceIsWriting() async -> Bool {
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

    /// What this device plans: modules and their media, each writing's
    /// review marks (what the writing assistant changed and the writer
    /// hasn't cleared), and each writing's own documents, its outline and
    /// notes. Decks are the Mac's to publish and mirrored here as before;
    /// the rest of a Mac workspace stays on the Mac. Pruning still sees every
    /// listed file, which core keeps to.
    static func isPlanned(_ kind: LampSyncFileKind?) -> Bool {
        switch kind {
        // Gather withholds pictures of absent commentaries and dictionaries by path.
        case .module, .devotionalMedia, .noteMedia, .bookMedia, .commentaryMedia, .dictionaryMedia,
             .writingReview, .writingDocument: true
        case .deck, .deckAsset, .workspaceFile, nil: false
        }
    }

    /// Where the phone keeps its writings' documents, a folder for each
    /// writing as core names it. Every change goes through the store, which
    /// locks each file, so a save in the editor and a pass taking a download
    /// in never write over each other.
    nonisolated static var documentStore: LampWritingDocumentStore {
        documentStore(in: FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0])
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
        documents: LampWritingDocumentStore = documentStore, reviews: LampWritingReviewStore = reviewStore,
        database: ModuleDatabase = .shared
    ) throws -> String? {
        let path = try LampWritingWorkspaceLayout.documentPath(writingID: writingID, name: name)
        // One at a time with a pass taking a download in, so a download
        // can't land between this deletion and its record.
        documentChanges.lock()
        defer { documentChanges.unlock() }
        let kept = try documents.remove(
            path: path, agreedDigest: LampSyncContentRevision.digest(for: seen), localDevice: device,
            source: .localRemoval
        )
        for endpoint in Set(try database.syncSources(recording: path)).union(source.map { [$0] } ?? []) {
            try database.recordSyncLocalDeletion(source: endpoint, path: path)
        }
        // Its marks go with it, or with the copy sync brought in since,
        // whose body they were made of.
        try documentMarks(
            writingID: writingID, document: name, keptAs: kept, source: source,
            reviews: reviews, database: database
        )
        return kept
    }

    /// Where the phone keeps its writings' review marks: in its documents,
    /// laid out as the server lays them out, one file per writing. Every
    /// change goes through the store, which locks each file, so a clear in
    /// the editor and a pass taking a download in never write over each
    /// other.
    nonisolated static var reviewStore: LampWritingReviewStore {
        LampWritingReviewStore(rootURL: FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0])
    }

    /// The record held here at a review path, read as it stands.
    nonisolated static func heldReview(at path: String, in reviews: LampWritingReviewStore) -> LampWritingReview? {
        let url = reviews.rootURL.appendingPathComponent(path)
        return (try? Data(contentsOf: url)).flatMap { try? LampWritingReview.decoded(from: $0) }
    }

    /// A document's marks once its body moved or went (`LampWritingDocumentReview`):
    /// moved to the copy its body was kept as (`keptAs`), or gone with it.
    /// Either way the record left behind is deleted on the server this
    /// device syncs with (`source`) and every other the path was sent to or
    /// taken from; a pass deletes those of a document deleted here that never
    /// reached this device. Nothing where it has no marks here.
    nonisolated static func documentMarks(
        writingID: String, document: String, keptAs copy: String?, source: String?,
        reviews: LampWritingReviewStore = reviewStore, database: ModuleDatabase = .shared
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
        for (path, at) in deletions {
            let time = Date(timeIntervalSince1970: Double(at) / 1_000)
            for endpoint in Set(try database.syncSources(recording: path)).union(source.map { [$0] } ?? []) {
                try database.recordSyncLocalDeletion(source: endpoint, path: path, at: time)
            }
        }
    }

    /// The writing a workspace folder is named for, among those with marks
    /// kept here (`LampWritingWorkspaceLayout.writingID(ofFolder:among:)`).
    nonisolated static func markedWriting(ofFolder folder: String, in reviews: LampWritingReviewStore) -> String? {
        LampWritingWorkspaceLayout.writingID(ofFolder: folder, among: (try? reviews.writingIDs()) ?? [])
    }

    static func confirmsByReading(_ kind: LampSyncFileKind) -> Bool {
        switch kind {
        case .module(let content): [.notes, .devotionals, .highlights].contains(content)
        case .devotionalMedia, .noteMedia, .bookMedia, .commentaryMedia, .dictionaryMedia,
             .writingReview, .writingDocument: true
        case .deck, .deckAsset, .workspaceFile: false
        }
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
            guard let relative = LampPath.relativePath(of: url, under: root) else { continue }
            let path = "\(directory)/\(relative)"
            if let prefix, LampPath.removingPrefix(prefix, from: path) == nil { continue }
            media[path] = url
        }
        return media
    }

    /// The module a media file belongs to, as a path in the library.
    nonisolated static func modulePath(forMedia path: String) -> String? {
        guard let id = LampSyncFolderLayout.remoteModuleID(of: path) else { return nil }
        switch LampSyncFolderLayout.kind(of: path) {
        case .devotionalMedia: return "\(LampSyncContentKind.devotionals.folder)/\(id).lamp"
        case .noteMedia: return "\(LampSyncContentKind.notes.folder)/\(id).lamp"
        case .bookMedia: return "\(LampSyncContentKind.books.folder)/\(id).lamp"
        case .commentaryMedia: return "\(LampSyncContentKind.commentaries.folder)/\(id).lamp"
        case .dictionaryMedia: return "\(LampSyncContentKind.dictionaries.folder)/\(id).lamp"
        default: return nil
        }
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

    nonisolated static func digest(_ data: Data) -> String {
        SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    }
}

// MARK: - What the phone holds

/// The phone's library as core's pass sees it: what it holds, as files with
/// digests, and how a file from the server becomes part of it. Editable
/// collections live in the database, so each pass exports them to files of
/// its own. A rejected highlight set has only a record of the revision seen.
actor PhonePassLibrary: LampSyncPassLibrary {
    let storage: LibrarySyncPass.Store
    let source: String
    /// What a kept copy of this device's edits is named after
    /// (`LibrarySyncPass.deviceName`), read on the main thread when the
    /// pass began.
    let deviceName: String
    private let deviceWord: String?
    private var here: String {
        get async {
            if let deviceWord { return deviceWord }
            return await LibrarySyncPass.here
        }
    }
    /// The bundle as the pass read it, which says what the library holds.
    private(set) var opened: LampSyncSettingsBundle?
    /// Deletions made here that this pass carries to the manifest.
    private(set) var carriedDeletions: [SyncPendingManifestChange] = []
    /// Documents downloaded but not taken in, deleted here meanwhile: the
    /// pass's record of them names a copy this device never saw.
    private(set) var deletedWhileTakenIn: Set<String> = []
    /// What each module path held here is, as the database knows it: a
    /// module's file may be named other than by its ID.
    private(set) var heldModules: [String: (type: ModuleType, id: String)] = [:]
    /// The IDs held here as modules other than books, gathered with them: a
    /// book's pictures under one of these IDs would share its folder in the
    /// cache, so they're neither sent nor taken in.
    private var otherModuleIDs: Set<String> = []
    /// Keep each kind's installed and remote spellings separate.
    private var manifestPaths: [String] = []
    private var commentaryIDs = LampBookMediaFiles.CommentaryIDs(commentaries: [], remotePaths: [String]())
    private var dictionaryIDs = LampBookMediaFiles.DictionaryIDs(dictionaries: [], remotePaths: [String]())
    /// What each editable module exported as when the pass gathered it,
    /// against which an install finds an edit made while the pass ran.
    private var gatheredDigests: [String: String] = [:]
    /// Each editable module's change count (`devotionalCollectionChanges`),
    /// read when the pass gathered it, before its export: a deletion from
    /// elsewhere removes it only while the count is still this.
    private(set) var gatheredChanges: [String: Int64] = [:]
    /// The paths gathered as editable modules, counted or not; a read-only
    /// module of the same kind is deleted as any other.
    private var gatheredEditable: Set<String> = []
    /// Editable modules another device deleted that this pass left here,
    /// edited since it gathered them, or never counted. Their records are
    /// put back, so the next pass weighs the edit against the deletion.
    private(set) var keptThoughDeletedElsewhere: Set<String> = []
    /// Paths with a record before this pass: a first install is the only one
    /// that may be answered from the archive the device already installed.
    private var recordedPaths: Set<LampExactID> = []

    /// A tombstone without a previous agreement needs a person's choice.
    /// Stop the whole kind, including its pictures and pending changes,
    /// while the rest of the library continues to sync.
    struct Blocked {
        var paths: Set<String> = []
        var kinds: Set<LampSyncFileKind> = []
        var unnamedPaths: Set<String> = []
        var listingFailure: String?
        var installedListingFailed = false

        mutating func block(_ type: ModuleType, at path: String? = nil) {
            if let path { paths.insert(path) }
            kinds.insert(.module(.init(type)))
            switch type {
            case .notes: kinds.insert(.noteMedia)
            case .devotional: kinds.insert(.devotionalMedia)
            case .book: kinds.insert(.bookMedia)
            case .commentary: kinds.insert(.commentaryMedia)
            case .dictionary: kinds.insert(.dictionaryMedia)
            default: break
            }
        }

        func contains(_ path: String) -> Bool {
            (!unnamedPaths.isEmpty && unnamedPaths.contains(LampBookMediaFiles.fileSystemKey(path)))
                || (LampSyncFolderLayout.kind(of: path).map(kinds.contains) ?? false)
        }
    }
    private(set) var blocked = Blocked()
    /// The records as the pass began, which say what was last sent of each
    /// path (`savedAt`).
    private var seededRecords = LampSyncFileRecords()
    private let scratch: URL

    private let database: ModuleDatabase
    nonisolated let claims: Set<ModuleType>
    private let useArchive: Bool
    private let onHighlightFolds: @MainActor @Sendable ([LampLibrary.HighlightSetFold]) async -> Void
    private let logHighlightWarning: @Sendable (LibraryConversionPreflight.LogLine) -> Void
    private let archiveDigests: @Sendable () -> [String: String]
    private var needsRefresh = false
    private var installedTranslations: Set<LampExactID> = []
    private var batchInstalls: [LampExactID: ModuleType] = [:]
    private var preferredCopies: [String: URL] = [:]
    private var preferredArchiveCopies: [LampExactID: URL] = [:]
    private lazy var modules = ModuleSyncManager.forPass(in: database)
    private let moduleMedia: ModuleMediaStorage
    private let documentStore: LampWritingDocumentStore
    private let reviewStore: LampWritingReviewStore

    init(storage: LibrarySyncPass.Store, source: String, deviceName: String, here: String? = nil,
         database: ModuleDatabase,
         claims: Set<ModuleType>? = nil, isAppDatabase: Bool? = nil,
         onHighlightFolds: @escaping @MainActor @Sendable ([LampLibrary.HighlightSetFold]) async -> Void = { _ in },
         logHighlightWarning: @escaping @Sendable (LibraryConversionPreflight.LogLine) -> Void = { $0.write(level: .error) },
         archivedDigests: @escaping @Sendable () -> [String: String] = { PhonePassLibrary.archivedDigests() }) {
        self.storage = storage
        self.source = source
        self.deviceName = deviceName
        self.deviceWord = here
        self.database = database
        self.claims = claims ?? database.claimedKinds
        useArchive = isAppDatabase ?? database.isAppDatabase
        self.onHighlightFolds = onHighlightFolds
        self.logHighlightWarning = logHighlightWarning
        archiveDigests = archivedDigests
        moduleMedia = ModuleMediaStorage(documentsURL: database.documentsURL)
        documentStore = LibrarySyncPass.documentStore(in: database.documentsURL)
        reviewStore = LampWritingReviewStore(rootURL: database.documentsURL)
        scratch = FileManager.default.temporaryDirectory
            .appendingPathComponent("lamp-\(UUID().uuidString)", isDirectory: true)
    }

    /// The bundle the pass read, once it has.
    func open(_ bundle: LampSyncSettingsBundle) {
        opened = bundle
    }

    func cleanUp() {
        for item in learned.skippedItems {
            libraryPassLogger.warning("Library sync skipped a \(item.kind.rawValue, privacy: .public): \(item.title, privacy: .private) in \(item.path, privacy: .private)")
        }
        try? FileManager.default.removeItem(at: scratch)
    }

    /// The kinds of module this pass took in or removed.
    private var changedModuleTypes: Set<ModuleType> = []

    /// The kinds of the modules whose entries another device's deletions
    /// removed here, looked up now, while each is still here.
    nonisolated static func moduleTypes(of ids: [String], in database: ModuleDatabase, claims: Set<ModuleType>) -> Set<ModuleType> {
        var types: Set<ModuleType> = []
        for id in ids {
            if let type = try? database.registry.oldModule(id: id, excluding: claims)?.type { types.insert(type) }
        }
        return types
    }

    /// What the pass took in or removed so far, for the pass to tell open
    /// lists of once; handed over once.
    func takeChangedModuleTypes() -> Set<ModuleType> {
        defer { changedModuleTypes = [] }
        return changedModuleTypes
    }

    var preferredPaths: Set<String> {
        Set(preferredCopies.keys).union(preferredArchiveCopies.keys.map(\.string))
    }

    private func claimedFiles(checking manifest: LampSyncLibraryManifest? = nil, here: String) -> (
        described: LampSyncLocalFiles.Described, personal: [LampSyncLocalFiles.Candidate]
    ) {
        let files: [LampInstalledModuleFile]
        do {
            files = try database.claimedModules(in: claims.subtracting([.highlights]))
        } catch {
            // A seed is optional. At gather, refuse the entire inventory we
            // couldn't check, including its pictures and queued deletions.
            if manifest != nil {
                blocked.installedListingFailed = true
                blocked.listingFailure = "Could not list installed modules (\(PhoneLibrary.errorCase(error)))."
                for type in claims where type != .highlights { blocked.block(type) }
            }
            return (LampSyncLocalFiles.describe([]), [])
        }
        let installed = LampSyncLocalFiles.installedModules(files, here: here)
        // At gather the personal side must first decide which personal archives
        // still own their paths. A seed only compares bytes.
        var personal: [LampSyncLocalFiles.Candidate] = []
        let candidates: [LampSyncLocalFiles.Candidate]
        if let manifest {
            var others = installed.candidates
            personal = others.filter { claimedCollection($0.kind) != nil }
            others.removeAll { claimedCollection($0.kind) != nil }
            checkInstalled(others, against: manifest)
            candidates = others.filter { !blocked.contains($0.path) }
        } else {
            candidates = installed.candidates.filter { !recordedPaths.contains(LampExactID($0.path)) }
        }
        var described = LampSyncLocalFiles.describe(
            candidates, digests: Self.digestCache(forLibraryAt: database.documentsURL)
        ) { file, identity in
            if manifest != nil, case .module = file.kind {
                _ = personalSide?.noteInstalledArchive(
                    file, identity: identity, records: collectionSnapshot.records, source: source,
                    removedHere: collectionSnapshot.removedHere[LampExactID(file.path)] != nil
                )
            }
        }
        described.unreadable += installed.unplaceable
        return (described, personal)
    }

    // Check before digesting. An unreadable archive still owns its path
    // and can block the kind.
    private func checkInstalled(_ files: [LampSyncLocalFiles.Candidate], against manifest: LampSyncLibraryManifest) {
        for file in files {
            guard let info = Self.moduleFileInfo(for: file.path) else { continue }
            heldModules[file.path] = (info.type, info.id)
            guard !recordedPaths.contains(LampExactID(file.path)),
                  let entry = manifest.entry(at: file.path), !entry.isMember,
                  let deleted = entry.deletedAt else { continue }
            let saved = LampFileModification.date(of: file.url).map(LampSyncSavedAt.milliseconds)
            if (saved ?? .min) <= deleted { blocked.block(info.type, at: file.path) }
        }
    }

    private(set) var pendingErasure: LampLibrary.PendingErasure?

    private let learned = LampSyncLibrarySide.Learned()
    var deferredMerges: Set<String> { learned.deferredMerges }
    private var reportedFolds = 0

    // A fold retires the old write target immediately. Don't wait for the
    // remaining network transfers to redirect the reader and its menus.
    func reportHighlightFolds() async {
        let folds = learned.foldedHighlightSets
        guard folds.count > reportedFolds else { return }
        let pending = Array(folds.dropFirst(reportedFolds))
        reportedFolds = folds.count
        changedModuleTypes.insert(.highlights)
        await onHighlightFolds(pending)
    }

    private var personalSide: LampSyncLibrarySide?

    private func requirePersonalSide() throws {
        guard personalClaims.isEmpty || personalSide != nil else {
            throw LibrarySyncError.incomplete(["Missing personal records for this pass"])
        }
    }

    // The first receive, retries, gather and committed bundle all use the
    // erase snapshot taken with the pass records.
    func recordsForPass() async throws -> LampSyncFileRecords {
        if !personalClaims.isEmpty, personalSide == nil {
            let library = database.phone.library
            let here = await here
            let snapshot = try await library.pendingErasure()
            if personalSide == nil {
                pendingErasure = snapshot
                personalSide = LampSyncLibrarySide(
                    library: library, workspace: scratch.appendingPathComponent("Personal"),
                    learned: learned, pendingErasure: pendingErasure,
                    deviceName: deviceName, here: here,
                    readRemote: { [storage] path in try await storage.readFile(path: path) }
                )
            }
        }
        if let pendingErasure {
            try database.forgetErasedRecords(pendingErasure.paths, claims: claims)
        }
        guard !collectionClaims.isEmpty else { return try database.libraryRecords(source: source) }
        do {
            let snapshot = try await database.notesSnapshot(passSource: source, kinds: collectionClaims)
            collectionSnapshot = snapshot.notes
            return snapshot.pass
        } catch {
            try refuseCollectionPreparation(error)
            return try database.libraryRecords(source: source)
        }
    }

    // The rest of the pass still needs its records. Never let a missing
    // snapshot look like a complete map with no agreements.
    private var collectionPreparationFailure: String?

    private func refuseCollectionPreparation(_ error: Error) throws {
        try Task.checkCancellation()
        if error is CancellationError || error as? PhoneLibrary.ReadError == .mainThread { throw error }
        personalWorkFailed = true
        libraryPassLogger.warning("Could not prepare personal modules: \(PhoneLibrary.errorCase(error), privacy: .public)")
        collectionPreparationFailure = "Could not prepare personal modules for sync."
    }

    private var collectionSnapshot = NotesSyncSnapshot()
    private var removalSeeds = Set<LampExactID>()
    private(set) var adoptedCollections = false

    /// On iCloud Drive a file's revision is the digest of its bytes, which is
    /// what the earlier iCloud sync recorded for each module. Taken as the
    /// revision of a module with no record yet, the first pass compares most
    /// files without reading them.
    func seeded(
        _ records: LampSyncFileRecords, comparingWith manifest: LampSyncLibraryManifest,
        rejected: [LampExactID: String] = [:]
    ) async -> LampSyncFileRecords {
        let here = await here
        var records = records
        defer { seededRecords = records }
        recordedPaths = Set(records.sources[source]?.files.keys.map(LampExactID.init) ?? [])
        for (path, revision) in rejected where recordedPaths.contains(path) {
            if LampSyncConditionalWrite.namesSameRevision(records.record(path.string, in: source)?.effectiveRevision, revision) {
                rejectedHighlights[path] = revision
            }
        }
        // Let core date an absent module's deletion past a later manifest
        // write of that same revision. This is no agreement on its bytes.
        removalSeeds.removeAll()
        for change in collectionSnapshot.removals where LampExactID.same(change.source, source) {
            let key = NotesSyncSnapshot.currentPath(change.path)
            guard let revision = change.revision, collectionSnapshot.removedHere[key] == nil,
                  !collectionSnapshot.restored.contains(key), records.record(key.string, in: source) == nil else { continue }
            records.recordInstall(key.string, in: source, revision: revision, digest: nil)
            removalSeeds.insert(key)
        }
        guard storage is ICloudLibraryStorage else { return records }
        let folderRevision: (String?) -> String? = { hash in
            guard let hash, hash.count == 64, hash.allSatisfy(\.isHexDigit) else { return nil }
            return LampSyncDirectoryStore.revision(forDigest: hash.lowercased())
        }
        var seeds: [(String, String)] = []
        for module in (try? database.registry.oldModules(excluding: claims, editableOnly: true)) ?? [] where module.type != .book {
            if let revision = folderRevision(module.fileHash) {
                seeds.append((remotePath(type: module.type, fileName: "\(module.id).lamp"), revision))
            }
        }
        for (type, _, fileName, fileHash) in (try? Self.installedReadOnlyModules(in: database, claims: claims)) ?? [] {
            if let revision = folderRevision(fileHash) {
                seeds.append((remotePath(type: type, fileName: fileName), revision))
            }
        }
        for file in claimedFiles(here: here).described.files where records.record(file.path, in: source) == nil {
            let revision = LampSyncDirectoryStore.revision(forDigest: file.digest)
            // A seed says "unchanged". Where it cannot match the member
            // already read, let core compare both copies instead. A later
            // hand import must reach reconcile, not a blind download.
            guard let entry = manifest.entry(at: file.path), entry.isMember,
                  LampSyncConditionalWrite.namesSameRevision(entry.revision, revision) else { continue }
            records.recordInstall(file.path, in: source, revision: revision, digest: file.digest)
        }
        for (path, revision) in seeds where records.record(path, in: source) == nil {
            records.recordInstall(path, in: source, revision: revision, digest: nil)
        }
        return records
    }

    private var highlightDigests: [LampExactID: (set: LampHighlightSet, digest: String)] = [:]
    private var skippedHighlightSets = Set<LampExactID>()
    private var rejectedHighlights: [LampExactID: String] = [:]
    private var rejectedThisPass = Set<LampExactID>()

    // A queued deletion can suppress an install record at save time. Only
    // remember the revision that actually reached this source's records.
    func saveRecords(_ records: LampSyncFileRecords, settled: [String]) throws -> [LampExactID: String] {
        // These revisions date a deletion only. If it was cancelled or
        // deferred, persist only an actual replacement from the engine.
        var records = records
        if !removalSeeds.isEmpty, let files = records.sources[source]?.files {
            for key in removalSeeds {
                guard let index = files.index(forKey: key.string),
                      LampExactID(files[index].key) == key,
                      files[index].value == seededRecords.record(key.string, in: source) else { continue }
                records.forget(key.string, in: source)
            }
        }
        guard claims.contains(.highlights) else {
            try database.saveLibraryRecords(records, source: source)
            return [:]
        }
        let paths = rejectedThisPass.union(rejectedHighlights.keys)
        let settledHere = paths.intersection(settled.map(LampExactID.init))
        // A later upload may have just settled our own queued deletion.
        // Let its install be recorded before the queue is cleared.
        let superseded = carriedDeletions.filter { settledHere.contains(LampExactID($0.path)) }
        try database.saveLibraryRecords(records, source: source, settledRejections: superseded)
        guard !paths.isEmpty else { return [:] }
        return try database.read { db in
            var saved = [LampExactID: String]()
            for path in paths {
                guard let record = try SyncFileRecord.fetchOne(db, key: ["source": source, "path": path.string]),
                      let revision = record.pendingRevision ?? record.lastRevision,
                      LampSyncConditionalWrite.namesSameRevision(records.record(path.string, in: source)?.effectiveRevision, revision),
                      rejectedThisPass.contains(path)
                        || LampSyncConditionalWrite.namesSameRevision(rejectedHighlights[path], revision)
                else { continue }
                saved[path] = revision
            }
            return saved
        }
    }

    // A queued local deletion can suppress a record inside the save.
    // Check the exact row that survived, never a fresh export of live edits.
    func saveModuleAgreements(
        _ records: LampSyncFileRecords, agreed: [String], beforeFailure: LampSyncFileRecords?,
        excluding: Set<LampExactID>
    ) async {
        guard let personalSide else { return }
        let paths: [String]
        if let beforeFailure {
            paths = records.sources[source]?.files.compactMap { path, record in
                beforeFailure.record(path, in: source) == record ? nil : path
            } ?? []
        } else {
            paths = agreed
        }
        for path in paths where !excluding.contains(LampExactID(path)) {
            guard claimedCollection(LampSyncFolderLayout.kind(of: path)) != nil,
                  case .module = LampSyncLocalDeletion.target(of: path),
                  let digest = records.record(path, in: source)?.uploadedDigest else { continue }
            do {
                guard try database.syncFileRecord(source: source, path: path)?.uploadedDigest == digest else { continue }
            } catch {
                libraryPassLogger.warning("Could not check the saved module record: \(PhoneLibrary.errorCase(error), privacy: .public)")
                continue
            }
            if (try? await personalSide.noteAgreed(path: path, digest: digest)) == nil {
                libraryPassLogger.warning("Could not record the module agreement for \(path, privacy: .private)")
            }
        }
    }

    private func documentDigest(_ set: LampHighlightSet, moduleID: String) async throws -> String {
        let document = try await database.phone.library.personalHighlightsDocument(
            translationID: set.translationID, moduleID: moduleID, name: set.name, setID: set.id
        )
        return LibrarySyncPass.digest(document.jsonData)
    }

    private struct HighlightNames {
        let sets: [LampHighlightSet]
        var stored = [LampExactID: String]()
        var unique = [LampExactID: String]()
        var unresolved = [LampHighlightSet]()

        init(_ sets: [LampHighlightSet]) throws {
            guard Set(sets.map { LampExactID($0.id) }).count == sets.count else {
                throw LibrarySyncError.incomplete(["Ambiguous highlight set IDs"])
            }
            self.sets = sets
            let counts = Dictionary(grouping: sets.compactMap(\.moduleID), by: LampBookMediaFiles.fileSystemKey)
            for set in sets {
                let key = LampExactID(set.id)
                stored[key] = set.moduleID
                if let id = set.moduleID, counts[LampBookMediaFiles.fileSystemKey(id)]?.count == 1 {
                    unique[key] = id
                } else {
                    unresolved.append(set)
                }
            }
        }
    }

    private func highlightNames(
        _ side: LampSyncLibrarySide, manifest: LampSyncLibraryManifest, into gathered: inout LampSyncBundlePass.Gathered
    ) async throws -> HighlightNames {
        let library = database.phone.library
        var names = try await HighlightNames(library.highlightSets())
        // The two defaults can already have distinct, unambiguous paths.
        _ = try await side.foldHighlightSets(names.stored, onServer: nil)
        #if DEBUG
        // Simulate a later operation failing inside core before we can report.
        if Self.cancelAfterGatherFold, learned.foldedHighlightSets.count > reportedFolds {
            withUnsafeCurrentTask { $0?.cancel() }
            try Task.checkCancellation()
        }
        #endif
        await reportHighlightFolds()
        names = try await HighlightNames(library.highlightSets())
        guard !names.unresolved.isEmpty else { return names }

        let skipped = names.unresolved.map { $0.name.isEmpty ? $0.id : $0.name }.sorted().joined(separator: ", ")
        let reason = "Could not identify every highlights file. Skipped sets: \(skipped)."
        let found: [LampExactID: String]
        let listed: [LampSyncRemoteEntry]
        do {
            found = try await LampSyncHighlightModules.discover(in: storage)
            // Discovery silently skips files it couldn't read. Check the
            // listing before recording even a name it did find.
            listed = try await storage.list(directory: LampSyncContentKind.highlights.rawValue) ?? []
            try Task.checkCancellation()
        } catch {
            gathered.refused[ModuleType.highlights.libraryFolder] = reason
            throw error
        }
        let paths = listed.filter { !$0.isDirectory && $0.name.lowercased().hasSuffix(".lamp") }.map(\.path)
        let identified = Set(found.values.map(LampExactID.init))
        let unread = paths.filter { path in
            guard let id = LampSyncFolderLayout.remoteModuleID(of: path) else { return true }
            return !identified.contains(LampExactID(id))
        }
        if !unread.isEmpty {
            skippedHighlightSets = Set(names.unresolved.map { LampExactID($0.id) })
            blocked.listingFailure = reason
            gathered.refused[ModuleType.highlights.libraryFolder] = reason
            for path in unread { gathered.refused[path] = "Could not read its highlight set." }
            // Installing a discovered file would also assign its name.
            // Leave those paths and any shared local names out of the plan.
            var refused = Set(unread)
            for set in names.unresolved {
                for id in [set.moduleID, found[LampExactID(set.id)]].compactMap({ $0 }) {
                    refused.insert(try LampSyncFolderLayout.modulePath(kind: .highlights, moduleID: id))
                }
            }
            blocked.unnamedPaths = Set(refused.map(LampBookMediaFiles.fileSystemKey))
            gathered.withheld.formUnion(refused)
            return names
        }
        _ = try await side.foldHighlightSets(names.stored, onServer: found)
        await reportHighlightFolds()
        names = try await HighlightNames(library.highlightSets())
        let live = names.stored.values
        // Filesystem equivalents need separate paths too, but only an exact
        // duplicate left after folding means two sets still share a name.
        if Set(live.map(LampExactID.init)).count != live.count {
            logHighlightWarning(.init(publicText: "Library sync highlights: two sets with one module ID after folding"))
        }
        var taken = Set(live).union(found.values)
        taken.formUnion(manifest.paths.compactMap { LampSyncFolderLayout.remoteModuleID(of: $0) })
        for set in names.unresolved {
            let id = found[LampExactID(set.id)] ?? LampSyncHighlightModules.mintedModuleID(forSet: set.id, avoiding: taken)
            names.unique[LampExactID(set.id)] = id
            taken.insert(id)
        }
        guard names.unique.count == names.sets.count,
              Set(names.unique.values.map(LampBookMediaFiles.fileSystemKey)).count == names.sets.count
        else { throw LibrarySyncError.incomplete(["Ambiguous highlights paths"]) }
        for set in names.unresolved {
            guard let id = names.unique[LampExactID(set.id)] else { throw LibrarySyncError.incomplete(["Missing highlight ID"]) }
            try await database.phone.library.recordHighlightSetModuleID(id, forSet: set.id)
        }
        return names
    }

    private func gatherHighlights(
        _ manifest: LampSyncLibraryManifest, into gathered: inout LampSyncBundlePass.Gathered
    ) async throws {
        guard let side = personalSide else { throw LibrarySyncError.incomplete(["Highlights"]) }
        // A failed retry must not authorize deletions with an earlier gather.
        highlightDigests.removeAll()
        var digests: [LampExactID: (set: LampHighlightSet, digest: String)] = [:]
        skippedHighlightSets = []
        let library = database.phone.library
        let resolved = try await highlightNames(side, manifest: manifest, into: &gathered)
        let names = resolved.unique
        let ledger = try await library.personalDeletionLedger()
        // Read before export. An edit between the two then protects the set from deletion.
        for set in resolved.sets {
            guard let id = names[LampExactID(set.id)] else { continue }
            let path = try LampSyncFolderLayout.modulePath(kind: .highlights, moduleID: id)
            rejectedHighlights[LampExactID(path)] = nil
            digests[LampExactID(path)] = (set, try await documentDigest(set, moduleID: id))
            // Core takes String keys. Pass one set at a time so canonical
            // equivalents never share a lookup.
            gathered.savedAt[path] = LampSyncSavedAt.paths(
                notesLastSaved: nil, writingsLastSaved: nil,
                highlightSets: [(set.id, set.lastModified)], highlightModuleIDs: [set.id: id],
                highlightSetsPresentSince: { ledger.entry(.highlightSet, $0)?.presentSince }, decks: []
            )[path]
        }
        // Core inverts a String-keyed map. Detect collisions among the IDs
        // it actually reads, including a set created since discovery. Both
        // exports are valid, but neither can safely authorize a deletion.
        var spellings = [LampExactID: Int]()
        let collections = try await side.editableCollections(
            kinds: [.highlights], installed: [], manifest: manifest
        ) { id in
            spellings[LampExactID(id.precomposedStringWithCanonicalMapping), default: 0] += 1
            return names[LampExactID(id)]
        }
        highlightDigests = digests.filter {
            spellings[LampExactID($0.value.set.id.precomposedStringWithCanonicalMapping)] == 1
        }
        gathered.savedAt.merge(collections.savedAt) { _, saved in saved }
        gathered.refused.merge(collections.refused) { _, reason in reason }
        if !collections.skipped.isEmpty, gathered.refused[ModuleType.highlights.libraryFolder] == nil {
            let skipped = collections.skipped.sorted().joined(separator: ", ")
            let reason = "Could not identify every highlights file. Skipped sets: \(skipped)."
            blocked.listingFailure = reason
            gathered.refused[ModuleType.highlights.libraryFolder] = reason
        }
        // A missing export alone cannot stand for a held set on the phone.
        // A folded phone file stays held at its agreed revision, just like
        // a rejection matching this source's record. Changes still come down.
        gathered.heldWithoutAFile.formUnion(collections.heldWithoutAFile.filter {
            collections.foldedAwayPaths.contains($0) || rejectedHighlights[LampExactID($0)] != nil
        })
        // The incoming ledger can already have swept a set. Let the engine
        // settle its recorded revision under an explicit tombstone. Never
        // claim a different revision: a restored file must still come down.
        if skippedHighlightSets.isEmpty, collections.skipped.isEmpty {
            let live = Set(names.values.map(LampBookMediaFiles.fileSystemKey))
            for entry in manifest.tombstones where entry.kind == .module(.highlights) {
                guard recordedPaths.contains(LampExactID(entry.path)),
                      let module = LampSyncFolderLayout.remoteModuleID(of: entry.path),
                      !live.contains(LampBookMediaFiles.fileSystemKey(module)),
                      let revision = seededRecords.record(entry.path, in: source)?.effectiveRevision,
                      LampSyncConditionalWrite.namesSameRevision(revision, entry.deletedRevision)
                        || LampSyncConditionalWrite.namesSameRevision(revision, entry.revision) else { continue }
                gathered.heldWithoutAFile.insert(entry.path)
            }
        }
        let described = LampSyncLocalFiles.describe(collections.keptInstalled + collections.candidates)
        for refusal in described.unreadable { gathered.refused[refusal.path] = refusal.reason }
        for file in described.files {
            guard let id = LampSyncFolderLayout.remoteModuleID(of: file.path) else {
                throw LibrarySyncError.incomplete([file.path])
            }
            heldModules[file.path] = (.highlights, id)
        }
        gathered.local += described.files
    }

    private var attachmentGaps: [String] = []

    /// Attachments the writings and notes name that neither this device nor
    /// the server holds, by library path. Core can refuse a writing export
    /// until a missing picture returns. One
    /// missing here but a member of the library is on the server, and leaves
    /// nothing to fix. The Mac reports by the same rule, from the same
    /// manifest.
    func unsuppliedAttachments(manifest: LampSyncLibraryManifest) throws -> [String] {
        var excluded: Set<ModuleType> = [.dictionary, .book, .commentary]
        excluded.formUnion(collectionClaims)
        let old = try database.registry.oldModules(excluding: excluded)
            .filter { [.devotional, .notes].contains($0.type) && $0.isEditable }
            .flatMap {
                try $0.type == .notes
                    ? modules.noteMediaItems(moduleId: $0.id)
                    : modules.devotionalMediaItems(moduleId: $0.id, forExport: true)
            }
            .filter {
                !FileManager.default.fileExists(atPath: $0.localURL.path)
                    && manifest.entry(at: $0.remotePath)?.isMember != true
            }
            .map(\.remotePath)
        return (old + attachmentGaps.filter { manifest.entry(at: $0)?.isMember != true }).sorted()
    }

    #if DEBUG
    @TaskLocal static var cancelAfterGatherFold = false
    @TaskLocal static var changeDuringNotesGather = false
    @TaskLocal static var skipNoteArchiveObservation = false
    @TaskLocal static var beforeWritingSweep: (@Sendable () throws -> Void)?
    #endif

    private var editableCollectionPaths = Set<LampExactID>()

    private func gatherCollection(
        _ type: ModuleType, _ manifest: LampSyncLibraryManifest, installed: [LampSyncLocalFiles.Candidate],
        into gathered: inout LampSyncBundlePass.Gathered
    ) async throws {
        guard let side = personalSide else { throw LibrarySyncError.incomplete([type.libraryFolder]) }
        let library = database.phone.library
        #if DEBUG
        if type == .notes && Self.changeDuringNotesGather { throw LampSyncBundlePass.ChangedDuringPass() }
        #endif
        let writing = type == .devotional
        let id = writing ? LampSyncLocalDeletion.writingCollectionID : LampSyncLocalDeletion.notesCollectionID
        let path = try LampSyncFolderLayout.modulePath(kind: .init(type), moduleID: id)
        let collections = try await side.editableCollections(
            kinds: [writing ? .writing : .notes], installed: installed, manifest: manifest
        ) { _ in nil }
        checkInstalled(collections.keptInstalled, against: manifest)
        guard !blocked.kinds.contains(.module(.init(type))) else { return }

        let archives = LampSyncLocalFiles.describe(
            collections.keptInstalled, digests: Self.digestCache(forLibraryAt: database.documentsURL)
        ) { file, identity in
            #if DEBUG
            if Self.skipNoteArchiveObservation { return }
            #endif
            let key = LampExactID(file.path)
            guard let choice = side.noteInstalledArchive(
                file, identity: identity, records: collectionSnapshot.records, source: source,
                removedHere: collectionSnapshot.removedHere[key] != nil
            ) else { return }
            gathered.savedAt[file.path] = choice
            if let entry = manifest.entry(at: file.path), entry.isMember,
               let written = entry.presentSince, choice > written {
                preferredArchiveCopies[key] = file.url
            }
        }
        let saved = try await LampSyncSavedAt.lastSaved(writing ? .devotional : .note, in: library.personalDeletionLedger())
        let members = sidePaths(Set(manifest.members.map(\.path)))
        var pictures: (candidates: [LampSyncLocalFiles.Candidate], missing: [LampSyncLocalFiles.Unreadable])
        if writing {
            pictures = try await LampSyncLocalFiles.devotionalMedia(
                for: library.personalDevotionals(), remoteModuleID: id,
                inLibraryAt: library.rootURL, members: members
            )
            pictures.candidates += try await installedWritingPictures(members)
        } else {
            pictures = try await LampSyncLocalFiles.noteMedia(
                for: library.personalNotesWithMedia(), remoteModuleID: id,
                inLibraryAt: library.rootURL, members: members
            )
            if !collections.keptInstalled.isEmpty {
                let held = Set(collections.keptInstalled.compactMap {
                    LampSyncFolderLayout.remoteModuleID(of: $0.path).map(LampExactID.init)
                })
                let media = try await LampSyncLocalFiles.noteModuleMedia(
                    for: library.noteModuleMediaFilenames().filter { held.contains(LampExactID($0.moduleID)) },
                    inLibraryAt: library.rootURL
                )
                pictures.candidates += media.candidates
                pictures.missing += media.missing
            }
        }
        var refused = collections.refused
        // A failed export still owns its pictures. A refused archive whose
        // folded ID belongs to a different module does not.
        var editablePaths = collections.candidates.map(\.path)
        for modulePath in collections.refused.keys {
            if case .module(let id) = LampSyncLocalDeletion.target(of: modulePath),
               try await library.editableModule(id: id)?.kind == type {
                editablePaths.append(modulePath)
            }
        }
        editableCollectionPaths.formUnion(editablePaths.map(LampExactID.init))
        for modulePath in editablePaths {
            guard case .module(let moduleID) = LampSyncLocalDeletion.target(of: modulePath) else { continue }
            try Task.checkCancellation()
            heldModules[modulePath] = (type, moduleID)
            do {
                let media = try await library.editableModuleMedia(id: moduleID, members: members)
                pictures.candidates += media.candidates
                pictures.missing += media.missing
            } catch {
                try Task.checkCancellation()
                refused[modulePath] = error.localizedDescription
            }
        }
        let withheld = try await side.withheldPictures(
            memberPaths: members, queuedRemovals: gathered.deletedLocally.filter {
                claimedCollection(LampSyncFolderLayout.kind(of: $0.key)) == type
            }
        )
        let described = LampSyncLocalFiles.describe(collections.candidates)
        let media = LampSyncLocalFiles.describe(
            pictures.candidates, digests: Self.digestCache(forLibraryAt: database.documentsURL)
        )
        attachmentGaps += LampSyncLocalFiles.unresolved(
            pictures.missing, candidates: pictures.candidates, manifest: manifest
        ).map(\.path)
        gathered.savedAt[path] = saved
        gathered.savedAt.merge(collections.savedAt) { _, saved in saved }
        gathered.refused.merge(refused) { _, reason in reason }
        gathered.heldWithoutAFile.formUnion(collections.heldWithoutAFile)
        gathered.withheld.formUnion(withheld.filter { LampSyncFolderLayout.kind(of: $0) == (writing ? .devotionalMedia : .noteMedia) })
        for refusal in archives.unreadable + described.unreadable + media.unreadable {
            gathered.refused[refusal.path] = refusal.reason
        }
        heldModules[path] = (type, id)
        gathered.local += archives.files + described.files + media.files
    }

    // W7: mirror LampSyncLibraryPass until core exposes this on the side.
    // Installed modules share the editable folders. Only answer for existing
    // server members, and never for an ID shadowed by an editable module.
    private func installedWritingPictures(_ members: Set<String>) async throws -> [LampSyncLocalFiles.Candidate] {
        let library = database.phone.library
        let installed = Set(try await library.installedModules().filter { $0.kind == .devotional }.map { LampExactID($0.id) })
        guard !installed.isEmpty else { return [] }
        let editable = Set(try await library.editableModules().map { LampBookMediaFiles.fileSystemKey($0.id) })
        let owners = Set(members.compactMap { path -> LampExactID? in
            guard LampSyncFolderLayout.kind(of: path) == .devotionalMedia,
                  let id = LampSyncFolderLayout.remoteModuleID(of: path),
                  !LampExactID.same(id, LampSyncLocalDeletion.writingCollectionID),
                  installed.contains(LampExactID(id)), !editable.contains(LampBookMediaFiles.fileSystemKey(id))
            else { return nil }
            return LampExactID(id)
        })
        return try owners.sorted().flatMap { owner -> [LampSyncLocalFiles.Candidate] in
            try Task.checkCancellation()
            return LampSyncDevotionalMedia.filesOnDisk(
                scope: .devotional, moduleID: owner.string, satisfying: members, in: library.rootURL
            ).map { .init(path: $0.remotePath, kind: .devotionalMedia, url: $0.localURL) }
        }
    }

    private(set) var personalWorkFailed = false

    // Core reports a thrown install as a failed path and leaves it unrecorded.
    // Distinguish a deliberate refusal from an operation worth retrying.
    private struct HighlightRefusal: Error {
        let reason: String
    }

    private func claimedWork<T>(_ work: () async throws -> T) async throws -> T {
        do { return try await work() }
        catch let change as LampSyncBundlePass.ChangedDuringPass {
            throw change
        } catch let refusal as HighlightRefusal {
            throw LibrarySyncError.incomplete([refusal.reason])
        } catch {
            personalWorkFailed = true
            throw error
        }
    }

    // A file can appear or change between discovery and the engine's
    // listing. Importing it would name a set we decided to skip.
    private func checkHighlightArrival(_ path: String, from url: URL) throws {
        guard !skippedHighlightSets.isEmpty else { return }
        guard let set = try LampWebDAVPersonalArchiveAdapter.highlightSetID(in: Data(contentsOf: url, options: .mappedIfSafe)),
              !skippedHighlightSets.contains(LampExactID(set)) else {
            throw HighlightRefusal(reason: path)
        }
    }

    nonisolated var collectionClaims: Set<ModuleType> { claims.intersection([.notes, .devotional]) }

    nonisolated func claimedCollection(_ kind: LampSyncFileKind?) -> ModuleType? {
        switch kind {
        case .module(.notes), .noteMedia: claims.contains(.notes) ? .notes : nil
        case .module(.devotionals), .devotionalMedia: claims.contains(.devotional) ? .devotional : nil
        default: nil
        }
    }

    private nonisolated func sidePaths(_ paths: Set<String>) -> Set<String> {
        paths.filter {
            let kind = LampSyncFolderLayout.kind(of: $0)
            return kind != .writingReview && kind != .writingDocument
        }
    }

    func heldBack(from publishing: Set<String>) async throws -> Set<String> {
        try await personalSide?.heldBack(from: sidePaths(publishing)) ?? []
    }

    func keptOverInstall(_ path: String) async throws -> LampSyncKeptExport? {
        let kind = LampSyncFolderLayout.kind(of: path)
        guard claimedCollection(kind) != nil || (claims.contains(.highlights) && kind == .module(.highlights)),
              let personalSide else { return nil }
        return try await claimedWork { try await personalSide.keptOverInstall(path) }
    }

    private func installHighlights(_ path: String, from url: URL) async throws -> String? {
        guard let personalSide, let id = LampSyncFolderLayout.remoteModuleID(of: path) else {
            throw LibrarySyncError.incomplete([path])
        }
        try checkHighlightArrival(path, from: url)
        let digest = try await personalSide.install(path, from: url)
        await reportHighlightFolds()
        let library = database.phone.library
        rejectedHighlights[LampExactID(path)] = nil
        let sets = try await library.highlightSets()
        if sets.contains(where: { $0.moduleID.map { LampExactID.same($0, id) } == true }) {
            return digest
        }
        let set = try LampWebDAVPersonalArchiveAdapter.highlightSetID(in: Data(contentsOf: url, options: .mappedIfSafe))
        if let set, let other = sets.first(where: { LampExactID.same($0.id, set) })?.moduleID {
            throw HighlightRefusal(reason: "\(path) belongs to a highlight set already published as \(other).")
        }
        guard let set, let entry = try await library.personalDeletionLedger().entry(.highlightSet, set),
              entry.isDeleted(itemModified: nil), let deleted = entry.deletedAt else {
            throw LibrarySyncError.incomplete(["No live or deleted highlight set for \(path)"])
        }
        if let written = opened?.manifest.entry(at: path)?.presentSince, written > deleted {
            // The file wins by upload time, but its set lost by edit time.
            // Replaying the older deletion would fetch it on every pass.
            rejectedThisPass.insert(LampExactID(path))
            print("[LibrarySync] \(path) left on the server: its set was deleted elsewhere.")
        } else {
            try database.recordSyncLocalDeletion(source: source, path: path, milliseconds: deleted)
        }
        return digest
    }

    /// Everything this device holds, read after the other devices'
    /// deletions were applied.
    func gather() async throws -> LampSyncBundlePass.Gathered {
        try requirePersonalSide()
        #if DEBUG
        // The whole point of the actor: gathering reads and digests every
        // file and exports every collection, and on main it stutters
        // scrolling anywhere in the app.
        dispatchPrecondition(condition: .notOnQueue(.main))
        #endif
        var gathered = LampSyncBundlePass.Gathered()
        if !collectionClaims.isEmpty, collectionPreparationFailure == nil {
            do {
                adoptedCollections = try await claimedWork {
                    try await database.adoptInstalledModules(collectionSnapshot, kinds: collectionClaims, source: source)
                }
                gathered.moduleDigestsByPath = collectionSnapshot.digests
            } catch {
                try refuseCollectionPreparation(error)
            }
        }
        try FileManager.default.createDirectory(at: scratch, withIntermediateDirectories: true)
        let manifest = opened?.manifest ?? LampSyncLibraryManifest()
        heldModules = [:]
        gatheredChanges = [:]
        gatheredEditable = []

        for module in try database.registry.oldModules(excluding: claims, editableOnly: true)
            where [.notes, .devotional, .highlights].contains(module.type) {
            // A highlights module whose set has gone has nothing to send.
            if module.type == .highlights, try database.getHighlightSets(forModule: module.id).isEmpty {
                continue
            }
            let path = remotePath(type: module.type, fileName: "\(module.id).lamp")
            guard case .module(let kind)? = LampSyncFolderLayout.kind(of: path) else { continue }
            // Read before the export, so an edit landing while it runs moves
            // the count past this and the module is kept, not deleted.
            gatheredEditable.insert(path)
            if let changes = try? database.devotionalCollectionChanges(moduleID: module.id) {
                gatheredChanges[path] = changes
            }
            // A conflict the person has not settled yet: held as it was last
            // agreed, so the other device's changes still arrive but neither
            // side's version goes up until they choose.
            if try database.hasPendingModuleConflicts(moduleId: module.id) {
                gathered.heldWithoutAFile.insert(path)
                heldModules[path] = (module.type, module.id)
                // Still saved here when it was: an edit after another
                // device's deletion survives it, held or not.
                if let saved = try savedAt(module, changedSinceSent: false) { gathered.savedAt[path] = saved }
                continue
            }
            let data: Data
            do {
                data = try exportedBytes(module)
            } catch where module.type == .highlights
                && ((try? database.getHighlightSets(forModule: module.id).isEmpty) ?? false) {
                // Deleted while the pass gathered, which it does off the main
                // thread: gone, as the check above would have found it.
                continue
            }
            let url = scratch.appendingPathComponent("\(UUID().uuidString).lamp")
            try data.write(to: url)
            let digest = LibrarySyncPass.digest(data)
            gatheredDigests[path] = digest
            gathered.local.append(LampSyncLocalFile(
                path: path, kind: .module(kind), url: url, digest: digest
            ))
            // Known changed only against a digest sent: a record without one,
            // as the first pass over iCloud seeds, says nothing either way.
            let changed = seededRecords.record(path, in: source)?.uploadedDigest.map { $0 != digest } ?? false
            if let saved = try savedAt(module, changedSinceSent: changed) { gathered.savedAt[path] = saved }
            heldModules[path] = (module.type, module.id)
        }

        for (type, id, fileName, _) in try Self.installedReadOnlyModules(in: database, claims: claims) {
            let path = remotePath(type: type, fileName: fileName)
            guard heldModules[path] == nil else { continue }
            gathered.heldWithoutAFile.insert(path)
            heldModules[path] = (type, id)
        }

        blocked = Blocked()
        let (claimed, installedCollections) = claimedFiles(checking: manifest, here: await here)
        if let failure = blocked.listingFailure {
            for type in claims where type != .highlights { gathered.refused[type.libraryFolder] = failure }
        }
        if let reason = collectionPreparationFailure {
            blocked.listingFailure = reason
            for type in collectionClaims {
                blocked.block(type)
                gathered.refused[type.libraryFolder] = reason
            }
        }
        if claims.contains(.highlights) {
            do {
                try await claimedWork { try await gatherHighlights(manifest, into: &gathered) }
            } catch {
                try Task.checkCancellation()
                let reason = gathered.refused[ModuleType.highlights.libraryFolder]
                    ?? "Could not gather highlights (\(PhoneLibrary.errorCase(error)))."
                blocked.block(.highlights)
                blocked.listingFailure = reason
                gathered.refused[ModuleType.highlights.libraryFolder] = reason
            }
        }
        carriedDeletions = try database.pendingManifestChanges(source: source).filter { $0.change == .delete }
        gathered.deletedLocally = Dictionary(
            carriedDeletions.map { ($0.path, $0.at) }, uniquingKeysWith: { max($0, $1) }
        )

        preferredArchiveCopies = [:]
        attachmentGaps = []
        editableCollectionPaths = []
        for type in [ModuleType.notes, .devotional]
        where collectionClaims.contains(type) && !blocked.kinds.contains(.module(.init(type))) {
            do {
                let installed = installedCollections.filter { $0.kind == .module(.init(type)) }
                try await claimedWork {
                    try await gatherCollection(type, manifest, installed: installed, into: &gathered)
                }
            } catch {
                try Task.checkCancellation()
                personalWorkFailed = true
                let reason = "Could not gather \(type.libraryFolder.lowercased()) (\(PhoneLibrary.errorCase(error)))."
                blocked.block(type)
                blocked.listingFailure = reason
                gathered.refused[type.libraryFolder] = reason
            }
        }
        preferredCopies = [:]
        for file in claimed.files {
            // A download can date an agreed copy after its removal elsewhere.
            // Even picking those same bytes again is indistinguishable from
            // a touch. Only a new path or a change of bytes dates a choice.
            if recordedPaths.contains(LampExactID(file.path)) {
                guard let agreed = seededRecords.record(file.path, in: source)?.uploadedDigest,
                      agreed != file.digest else { continue }
            }
            guard let date = LampFileModification.date(of: file.url) else { continue }
            let saved = LampSyncSavedAt.milliseconds(date)
            gathered.savedAt[file.path] = saved
            // Last uploaded or chosen wins. The manifest dates the upload,
            // so a local pick between another device's earlier pick and
            // its delayed upload loses to that upload.
            if let entry = manifest.entry(at: file.path), entry.isMember,
               let written = entry.presentSince, saved > written {
                preferredCopies[file.path] = file.url
            }
        }
        for refusal in claimed.unreadable { gathered.refused[refusal.path] = refusal.reason }
        gathered.local += claimed.files

        // Media only for modules in the library.
        let libraryModules = Set(heldModules.keys).union(manifest.members.map(\.path))
        let mediaDigests = PhonePassLibrary.digestCache(forLibraryAt: database.documentsURL)
        for (path, url) in localMedia() {
            guard manifest.entry(at: path) != nil
                    || LibrarySyncPass.modulePath(forMedia: path).map(libraryModules.contains) == true,
                  let kind = LampSyncFolderLayout.kind(of: path)
            else { continue }
            // A file that is here and cannot be read is said so, rather than
            // left out: a path missing from the locals reads as one this
            // device does not hold, so the plan would fetch the server's copy
            // and install it over the file
            // (`lamp-bible-core/Documentation/decisions/0013`).
            guard let digest = PhonePassLibrary.digest(forFileAt: url, kind: kind, cache: mediaDigests)
            else {
                gathered.refused[path] = "its file could not be read"
                continue
            }
            gathered.local.append(LampSyncLocalFile(path: path, kind: kind, url: url, digest: digest))
        }

        // A book's pictures, by core's rules, for the books in the library
        // and any the manifest already names. The cache they're kept in also
        // holds commentaries', dictionaries' and notes' pictures, and those
        // of the books that came with the app: none goes up as a book's, and
        // a book whose ID is another module's here has no folder of its own
        // (`bookOnly`) to send from.
        let held = heldModules.values
        otherModuleIDs = Set(held.filter { $0.type != .book }.map(\.id))
        // One the library holds for a book whose ID is another module's here
        // is kept off this device, as taken when it was last fetched: held,
        // so later passes neither fetch it again nor count it as missing.
        // Not one under a tombstone: no library carries out a deletion of a
        // book's picture, so held there it would be planned to go back up.
        for member in manifest.members where keptOffForAnotherModule(member.path) || keptOffForItsID(member.path) {
            if claims.contains(.highlights), member.kind == .module(.highlights) { continue }
            gathered.heldWithoutAFile.insert(member.path)
        }
        let pictures = LampBookMediaFiles.outgoing(
            books: Set(held.filter { $0.type == .book }.map(\.id)),
            otherModules: otherModuleIDs,
            remotePaths: manifest.members.map(\.path),
            folders: moduleMedia.bookFolders(for:)
        )
        for file in pictures.files {
            guard let digest = PhonePassLibrary.digest(
                forFileAt: file.url, kind: .bookMedia, cache: mediaDigests
            ) else {
                gathered.refused[file.remotePath] = "its file could not be read"
                continue
            }
            gathered.local.append(LampSyncLocalFile(
                path: file.remotePath, kind: .bookMedia, url: file.url, digest: digest
            ))
        }
        for kept in pictures.unplaceable {
            print("[LibrarySync] book picture \(kept.path) kept here: \(kept.reason)")
        }

        manifestPaths = manifest.paths.sorted()
        let commentaries = held.filter { $0.type == .commentary }.map(\.id)
        let dictionaries = held.filter { $0.type == .dictionary }.map(\.id)
        commentaryIDs = .init(commentaries: commentaries, remotePaths: manifestPaths)
        dictionaryIDs = .init(dictionaries: dictionaries, remotePaths: manifestPaths)

        func gatherPictures(
            _ kind: LampSyncFileKind, held: [String], ids: LampBookMediaFiles.PlainIDs,
            folders: LampBookMediaFiles.PlainFolders
        ) throws {
            let pictures = LampBookMediaFiles.outgoing(ids: ids, folders: folders)
            // Withhold both the library's paths and leftovers of a removed module.
            let heldHere = Set(held.map(LampExactID.init))
            for path in manifestPaths + pictures.files.map(\.remotePath)
            where LampSyncFolderLayout.kind(of: path) == kind {
                try Task.checkCancellation()
                guard let id = LampSyncFolderLayout.remoteModuleID(of: path) else { continue }
                if !heldHere.contains(LampExactID(id)) {
                    gathered.withheld.insert(path)
                } else if manifest.entry(at: path)?.isMember == true, folders(id, ids.ids).read.isEmpty {
                    // A colliding folder cannot take the file. Don't fetch it repeatedly.
                    gathered.heldWithoutAFile.insert(path)
                }
            }
            for file in pictures.files where !gathered.withheld.contains(file.remotePath) {
                try Task.checkCancellation()
                guard let digest = PhonePassLibrary.digest(forFileAt: file.url, kind: kind, cache: mediaDigests) else {
                    gathered.refused[file.remotePath] = "its file could not be read"
                    continue
                }
                gathered.local.append(LampSyncLocalFile(
                    path: file.remotePath, kind: kind, url: file.url, digest: digest
                ))
            }
            for kept in pictures.unplaceable {
                print("[LibrarySync] picture \(kept.path) kept here: \(kept.reason)")
            }
        }
        try gatherPictures(
            .commentaryMedia, held: commentaries, ids: commentaryIDs,
            folders: moduleMedia.commentaryFolders(for:among:)
        )
        try gatherPictures(
            .dictionaryMedia, held: dictionaries, ids: dictionaryIDs,
            folders: moduleMedia.dictionaryFolders(for:among:)
        )

        // Each writing's review marks. A deleted writing's go with it
        // everywhere, swept first, so a file removed here isn't also offered
        // for upload.
        let reviews = reviewStore
        let deleted: Set<String>
        let heldWritings: Set<String>
        if claims.contains(.devotional) {
            do {
                let library = database.phone.library
                deleted = try await LampWritingReviewStore.deletedWritings(in: library.personalDeletionLedger())
                #if DEBUG
                try Self.beforeWritingSweep?()
                #endif
                heldWritings = try await Set(library.heldWritingIDs())
            } catch {
                try Task.checkCancellation()
                if error is CancellationError { throw error }
                let reason = "Could not check writings before syncing reviews and documents (\(PhoneLibrary.errorCase(error)))."
                blocked.kinds.formUnion([.writingReview, .writingDocument])
                blocked.listingFailure = reason
                gathered.refused["Writing reviews"] = reason
                gathered.refused["Writing documents"] = reason
                gathered.deletedLocally = gathered.deletedLocally.filter { !blocked.contains($0.key) }
                personalWorkFailed = true
                return gathered
            }
        } else {
            deleted = try LampWritingReviewStore.deletedWritings(in: database.personalDeletionLedger())
            heldWritings = try database.getAllWritingIDs()
        }
        let reviewDeletions = try reviews.deletions(
            // Only deletions that still stand: a writing saved again under its
            // id after one keeps it beside the newer save.
            deleted: deleted, held: heldWritings,
            members: Dictionary(manifest.members.map { ($0.path, $0.presentSince ?? 0) }, uniquingKeysWith: max),
            now: Int64(Date().timeIntervalSince1970 * 1_000)
        )
        gathered.deletedLocally.merge(reviewDeletions) { max($0, $1) }
        // A document's marks share its fate (`LampWritingDocumentReview.fate`),
        // judged here for each record of one by the document's own path,
        // though the marks never reached this device. A deletion going up is
        // dated after the write the manifest holds for the marks, so a clock
        // running behind can't let that write bring them back. A deleted
        // writing's are core's sweep's, above.
        let written = Dictionary(manifest.members.map { ($0.path, $0.presentSince ?? 0) }, uniquingKeysWith: max)
        let documentsHeld = try documentStore.held()
        // The write a deletion here deleted is the one it names, or, deleted
        // while its own upload ran, the one that upload made, which this
        // device's records keep and no deletion named yet.
        let fileRecords = try database.libraryRecords(source: source)
        let deletedHere = Dictionary(
            carriedDeletions.filter { LampSyncFolderLayout.kind(of: $0.path) == .writingDocument }.map { ($0.path, $0) },
            uniquingKeysWith: { first, _ in first }
        )
        // A name too long to keep is a digest in the record's path, and its
        // record may be gone here already: found among the documents deleted
        // here or held here instead.
        let documentsKnown = Set(deletedHere.keys).union(documentsHeld.keys)
            .compactMap { LampWritingWorkspaceLayout.document(ofPath: $0) }
        for path in Set(written.keys).union(gathered.deletedLocally.keys) where reviewDeletions[path] == nil {
            guard let target = LampSyncFolderLayout.reviewTarget(ofPath: path), let key = target.documentKey else { continue }
            let named = LampWritingDocumentReview.place(of: path, record: LibrarySyncPass.heldReview(at: path, in: reviewStore))?.document
                ?? documentsKnown.first {
                    LampWritingWorkspaceLayout.directoryName(for: target.writingID) == $0.folder
                        && LampSyncFolderLayout.reviewDocumentKey(writingID: target.writingID, document: $0.name) == key
                }?.name
            guard let name = named,
                  let documentPath = try? LampWritingWorkspaceLayout.documentPath(writingID: target.writingID, name: name)
            else {
                // A digest whose name is gone with its record: a deletion of
                // it already asked for still goes up, dated past the write.
                if let at = gathered.deletedLocally[path] {
                    gathered.deletedLocally[path] = written[path].map { max(at, $0 + 1) } ?? at
                }
                continue
            }
            let document = manifest.entry(at: documentPath)
            let change = deletedHere[documentPath]
            // The revision the deletion here deleted, as core compares it:
            // the one it names, or, deleted while its own upload ran, the one
            // that upload made, which this device's records keep.
            let deletedRevision: String? = change.flatMap { change in
                guard let write = document?.revision else { return change.revision }
                let named = [change.revision, fileRecords.record(documentPath, in: source)?.effectiveRevision]
                    .contains { $0.map { LampSyncConditionalWrite.namesSameRevision($0, write) } ?? false }
                return named ? write : change.revision
            }
            let fate = LampWritingDocumentReview.fate(
                held: documentsHeld[documentPath] != nil,
                deletedHere: change.map { (at: $0.at, revision: deletedRevision) },
                document: document.map { (revision: $0.revision, isMember: $0.isMember) },
                documentWritten: written[documentPath],
                asked: gathered.deletedLocally[path],
                now: Int64(Date().timeIntervalSince1970 * 1_000)
            )
            switch fate {
            case .none:
                continue
            case .cancelled:
                gathered.deletedLocally[path] = nil
            case .deleted(let at):
                try reviews.remove(writingID: target.writingID, document: name)
                gathered.deletedLocally[path] = written[path].map { max(at, $0 + 1) } ?? at
            }
        }
        // The writing's own and each document's beside it, a file each.
        for path in try reviews.paths() {
            guard let place = LampWritingDocumentReview.place(of: path, record: LibrarySyncPass.heldReview(at: path, in: reviewStore))
            else { continue }
            // Sent from a copy, read under the file's lock: a clear landing
            // while the pass runs can't leave the bytes sent unlike the
            // digest taken of them.
            let review = try reviews.review(writingID: place.writingID, document: place.document)
            let copy = scratch.appendingPathComponent("review-\(UUID().uuidString).json")
            try review.encoded().write(to: copy, options: .atomic)
            guard let digest = try? LampSyncContentRevision.digest(forFileAt: copy) else { continue }
            gathered.local.append(LampSyncLocalFile(path: path, kind: .writingReview, url: copy, digest: digest))
        }

        // Each writing's documents. A deleted writing's go with it, as its
        // marks do; one the writer deleted here is dated never before the
        // write the manifest holds for it, so a clock running behind can't
        // let that write bring it back.
        let documents = documentStore
        let members = Dictionary(manifest.members.map { ($0.path, $0.presentSince ?? 0) }, uniquingKeysWith: max)
        let documentDeletions = try documents.deletions(
            deleted: deleted, held: heldWritings,
            members: members,
            now: Int64(Date().timeIntervalSince1970 * 1_000)
        )
        gathered.deletedLocally.merge(documentDeletions) { max($0, $1) }
        for change in carriedDeletions where LampSyncFolderLayout.kind(of: change.path) == .writingDocument {
            // Only over the write it deleted: one another device made since
            // is newer than the deletion, and outlives it.
            guard let deleted = change.revision, let written = manifest.entry(at: change.path)?.revision,
                  LampSyncConditionalWrite.namesSameRevision(deleted, written),
                  let at = gathered.deletedLocally[change.path] else { continue }
            gathered.deletedLocally[change.path] = LampWritingDocumentStore.deletionTime(
                of: change.path, members: members, now: at
            )
        }
        let agreed = try database.libraryRecords(source: source)
        let heldDocuments = try documents.held()
        // One made again here under a name deleted here, before the deletion
        // went up: the deletion took the file, so one held now was written
        // since, and is the writer's new file, not the deletion's to take.
        // It's dated when written whatever its bytes, so it outlives a
        // deletion made elsewhere before it, as a new file does. The
        // deletion is still cleared once the bundle is written.
        var madeAgain: Set<String> = []
        for (path, _) in heldDocuments where documentDeletions[path] == nil
            && carriedDeletions.contains(where: { $0.path == path }) {
            gathered.deletedLocally[path] = nil
            madeAgain.insert(path)
        }
        for (path, url) in heldDocuments where gathered.deletedLocally[path] == nil {
            // Sent from a copy, as the marks are: a save landing while the
            // pass runs can't leave the bytes sent unlike their digest.
            guard let data = try? Data(contentsOf: url) else { continue }
            let copy = scratch.appendingPathComponent("document-\(UUID().uuidString)")
            try data.write(to: copy, options: .atomic)
            gathered.local.append(LampSyncLocalFile(
                path: path, kind: .writingDocument, url: copy, digest: LampSyncContentRevision.digest(for: data)
            ))
            // When it was last written here, so one written after another
            // device deleted it, a file made again under the same name,
            // survives the deletion rather than being taken by it. Only one
            // unlike what this device last agreed with the server on: a copy
            // as taken in is dated when it arrived, which is no edit.
            let digest = LampSyncContentRevision.digest(for: data)
            if madeAgain.contains(path) || agreed.record(path, in: source)?.uploadedDigest != digest,
               let modified = (try? FileManager.default.attributesOfItem(atPath: url.path))?[.modificationDate] as? Date {
                gathered.savedAt[path] = Int64(modified.timeIntervalSince1970 * 1_000)
            }
        }
        // A document's marks dated as the document is, so one saved here
        // after another device deleted it comes back with its marks, not
        // without them.
        // Marks changed here and not yet sent, for a document held here, are
        // dated when they were written, so a document that outlived a
        // deletion keeps them though their own upload failed.
        for path in (try? reviews.paths()) ?? [] {
            guard let place = LampWritingDocumentReview.place(of: path, record: LibrarySyncPass.heldReview(at: path, in: reviewStore)),
                  let name = place.document,
                  let documentPath = try? LampWritingWorkspaceLayout.documentPath(writingID: place.writingID, name: name),
                  heldDocuments[documentPath] != nil else { continue }
            var saved = gathered.savedAt[documentPath]
            let url = reviews.rootURL.appendingPathComponent(path)
            if let digest = try? LampSyncContentRevision.digest(forFileAt: url),
               agreed.record(path, in: source)?.uploadedDigest != digest,
               let modified = (try? FileManager.default.attributesOfItem(atPath: url.path))?[.modificationDate] as? Date {
                saved = max(saved ?? 0, Int64(modified.timeIntervalSince1970 * 1_000))
            }
            guard let saved else { continue }
            gathered.savedAt[path] = max(gathered.savedAt[path] ?? 0, saved)
        }
        return gathered
    }

    // MARK: LampSyncPassLibrary

    private func notifyApp(_ name: Notification.Name) async {
        guard database.isAppDatabase else { return }
        await MainActor.run { NotificationCenter.default.post(name: name, object: nil) }
    }

    /// A writing's document is taken in by core's rule, against what this
    /// device last agreed with the server on: edited here since, it's kept
    /// beside the server's copy rather than replaced.
    func install(_ path: String, from url: URL, agreedDigest: String?) async throws -> String? {
        guard LampSyncFolderLayout.kind(of: path) == .writingDocument else {
            return try await install(path, from: url)
        }
        if try takeInDocument(path, from: url, agreedDigest: agreedDigest) {
            await notifyApp(.writingDocumentsDidChange)
        }
        return nil
    }

    /// A writing's document deleted elsewhere is removed, unless it was
    /// edited here since this device last agreed with the server: then it's
    /// kept under a copy's name, and goes up as a document of its own.
    func deleteLocally(_ path: String, agreedDigest: String?) async throws {
        try await deleteLocally(path, agreedDigest: agreedDigest, moduleExportAgreed: false)
    }

    func deleteLocally(_ path: String, agreedDigest: String?, moduleExportAgreed: Bool) async throws {
        let kind = LampSyncFolderLayout.kind(of: path)
        if let type = claimedCollection(kind), case .module = kind {
            guard case .module = LampSyncLocalDeletion.target(of: path) else {
                throw LibrarySyncError.collectionKept(path)
            }
            return try await claimedWork {
                guard let personalSide else { throw LibrarySyncError.incomplete([path]) }
                needsRefresh = true
                try await personalSide.deleteLocally(path, agreedDigest: agreedDigest,
                                                     moduleExportAgreed: moduleExportAgreed)
                collectionSnapshot.forget(path)
                try database.forgetPersonalModuleRecords(path)
                changedModuleTypes.insert(type)
            }
        }
        guard kind == .writingDocument else { return try await deleteOtherLocalFile(path) }
        // Removed, and its marks moved or swept, as one under the lock a
        // save from the Files sheet writes and carries under.
        try LibrarySyncPass.documentChanges.withLock {
            let kept = try documentStore.remove(
                path: path, agreedDigest: agreedDigest, localDevice: deviceName
            )
            if let document = LampWritingWorkspaceLayout.document(ofPath: path),
               let writingID = LibrarySyncPass.markedWriting(ofFolder: document.folder, in: reviewStore) {
                try LibrarySyncPass.documentMarks(
                    writingID: writingID, document: document.name, keptAs: kept, source: source,
                    reviews: reviewStore, database: database
                )
            }
        }
        await notifyApp(.writingDocumentsDidChange)
    }

    /// Whether it took the file in; the caller tells open views on the main
    /// thread when it did.
    private func takeInDocument(_ path: String, from url: URL, agreedDigest: String?) throws -> Bool {
        // Deleted here since the pass gathered it: a download finishing
        // after the writer deleted the file doesn't bring it back. Not one
        // deleted before, which the plan weighed, or which a file made again
        // since undid: a write made elsewhere since outlives it, and is
        // taken. Told apart by when it was made, so a deletion made again
        // since, which replaces the one carried, isn't taken for it. Checked
        // and taken in under the lock a deletion holds.
        LibrarySyncPass.documentChanges.lock()
        defer { LibrarySyncPass.documentChanges.unlock() }
        let pending = try database.pendingManifestDeletions(source: source)[path]
        let deletedSince = pending.map { at in !carriedDeletions.contains { $0.path == path && $0.at == at } } ?? false
        guard !deletedSince else {
            deletedWhileTakenIn.insert(path)
            return false
        }
        let decision = try documentStore.takeIn(
            downloaded: try Data(contentsOf: url), path: path,
            agreedDigest: agreedDigest, localDevice: deviceName
        )
        // This device's body kept under a copy's name: its marks stay with
        // the document's own name, not moved with it. The pass took the
        // server's marks in before this, and the record now holds those of
        // the body that arrived as well; moved whole, they'd go onto the
        // copy and their deletion with them, and the assistant's latest
        // change would go unmarked everywhere. Marks of the kept body, which
        // the arrived one doesn't hold, are found in neither and drawn on
        // neither.
        _ = decision
        return true
    }

    // The personal side installs archives directly in core, bypassing
    // PhoneLibrary. Neither a collection merge nor a picture changes its list.
    // Mark the list before the call since it can throw after changing the file.
    private func prepareArchiveRefresh(_ path: String) {
        if claimedCollection(LampSyncFolderLayout.kind(of: path)) != nil,
           case .module = LampSyncLocalDeletion.target(of: path),
           !editableCollectionPaths.contains(LampExactID(path)) {
            needsRefresh = true
        }
    }

    func install(_ path: String, from url: URL) async throws -> String? {
        let kind = LampSyncFolderLayout.kind(of: path)
        if let type = claimedCollection(kind) {
            changedModuleTypes.insert(type)
            return try await claimedWork {
                guard let personalSide else { throw LibrarySyncError.incomplete([path]) }
                prepareArchiveRefresh(path)
                return try await personalSide.install(path, from: url)
            }
        }
        switch kind {
        case .devotionalMedia, .noteMedia, .bookMedia, .commentaryMedia, .dictionaryMedia:
            switch kind {
            case .noteMedia: changedModuleTypes.insert(.notes)
            case .devotionalMedia: changedModuleTypes.insert(.devotional)
            case .commentaryMedia: changedModuleTypes.insert(.commentary)
            case .dictionaryMedia: changedModuleTypes.insert(.dictionary)
            default: changedModuleTypes.insert(.book)
            }
            guard let local = localURL(forMedia: path) else {
                // Another module's folder, not this book's: taken as here,
                // with nothing written, so it isn't fetched on every pass.
                if keptOffForAnotherModule(path) {
                    print("[LibrarySync] \(path) kept off this device: its book's ID is another module's here")
                    return nil
                }
                if hasNoMediaFolder(path) {
                    print("[LibrarySync] \(path) kept off this device: its module has no folder of its own here")
                    return nil
                }
                throw LibrarySyncError.mediaNotKept(path, here: await here)
            }
            if kind == .commentaryMedia || kind == .dictionaryMedia,
               let held = Self.otherSpelling(of: local) {
                throw LibrarySyncError.mediaNameTaken(path, by: held, here: await here)
            }
            // A folder where the picture goes is the reader's, made in
            // Files, not an older copy: removed to make way, it went with
            // everything in it (found by Codex).
            var isFolder: ObjCBool = false
            if FileManager.default.fileExists(atPath: local.path, isDirectory: &isFolder), isFolder.boolValue {
                throw LibrarySyncError.mediaPlaceIsAFolder(path, here: await here)
            }
            try FileManager.default.createDirectory(
                at: local.deletingLastPathComponent(), withIntermediateDirectories: true
            )
            try? FileManager.default.removeItem(at: local)
            try FileManager.default.copyItem(at: url, to: local)
            return nil
        case .module:
            if let type = LibrarySyncPass.moduleType(of: path) { changedModuleTypes.insert(type) }
            if claims.contains(.highlights), kind == .module(.highlights) {
                return try await claimedWork { try await installHighlights(path, from: url) }
            }
            return try await installModule(path, from: url, merging: false)
        case .writingReview:
            // Merged into the copy here, never put over it: this device may
            // hold clears the server's copy hasn't seen. What differs from the
            // download goes back up, by the plan on the next pass, or by
            // `reconcile` when both sides changed.
            let arrived = try Data(contentsOf: url)
            guard let place = LampWritingDocumentReview.place(of: path, record: try? LampWritingReview.decoded(from: arrived))
            else { return nil }
            try reviewStore.takeIn(downloaded: arrived, writingID: place.writingID, document: place.document)
            await notifyApp(.writingReviewsDidChange)
            return nil
        default:
            return nil
        }
    }

    // Include each committed install in the next ID and folder checks,
    // even if fetching its pictures fails before the batch refresh.
    func didInstall(_ type: ModuleType, id: String) {
        if claims.contains(type) {
            needsRefresh = true
            if type == .translation { installedTranslations.insert(LampExactID(id)) }
        }
        batchInstalls[LampExactID(id)] = type
        if type != .book { otherModuleIDs.insert(id) }
        if type == .commentary, !commentaryIDs.ids.contains(where: { LampExactID.same($0, id) }) {
            commentaryIDs = .init(commentaries: commentaryIDs.ids + [id], remotePaths: manifestPaths)
        }
        if type == .dictionary, !dictionaryIDs.ids.contains(where: { LampExactID.same($0, id) }) {
            dictionaryIDs = .init(dictionaries: dictionaryIDs.ids + [id], remotePaths: manifestPaths)
        }
    }

    func finishInstalling() async {
        guard needsRefresh else { return }
        needsRefresh = false
        let changed = installedTranslations
        installedTranslations.removeAll()
        await database.phone.refreshAfterChange()
        // Readers must see the refreshed summaries when they rebuild, even
        // for a replacement whose ID didn't change the catalog's keys.
        for id in changed {
            database.phone.planMetadata.invalidate(translationID: id.string)
        }
    }

    // Keep a failed My Notes merge from blocking highlights and writings.
    // Core also rechecks live archives before replacing them.
    nonisolated func reconcilesIndependently(_ path: String) -> Bool {
        if claimedCollection(LampSyncFolderLayout.kind(of: path)) != nil { return true }
        guard let type = LibrarySyncPass.moduleType(of: path) else { return false }
        return type != .highlights && claims.contains(type)
    }

    /// Both sides changed: each is merged by value into the library, and
    /// what the merge leaves goes back up, as the Mac sends back its own.
    func reconcile(_ downloaded: [String: URL]) async throws -> [String: URL] {
        var republish: [String: URL] = [:]
        for (path, url) in downloaded.sorted(by: { $0.key < $1.key }) {
            if LampSyncFolderLayout.kind(of: path) == .writingDocument {
                // Both changed: the server's copy keeps the name, and this
                // device's edits, where they differ, are kept beside it and
                // go up on the next pass. Nothing goes back up at the path.
                if try takeInDocument(path, from: url, agreedDigest: nil) {
                    await notifyApp(.writingDocumentsDidChange)
                }
                continue
            }
            if LampSyncFolderLayout.kind(of: path) == .writingReview {
                // Merged by `takeIn`; what goes back up is the merge, and only
                // when this device had marks or clears the download lacked.
                let reviews = reviewStore
                let arrived = try Data(contentsOf: url)
                guard let place = LampWritingDocumentReview.place(of: path, record: try? LampWritingReview.decoded(from: arrived))
                else { continue }
                let differs = try reviews.takeIn(downloaded: arrived, writingID: place.writingID, document: place.document)
                await notifyApp(.writingReviewsDidChange)
                guard differs else { continue }
                // From a copy in this pass's scratch, never the file itself.
                let copy = scratch.appendingPathComponent("review-\(UUID().uuidString).json")
                try FileManager.default.createDirectory(at: scratch, withIntermediateDirectories: true)
                try reviews.review(writingID: place.writingID, document: place.document)
                    .encoded().write(to: copy, options: .atomic)
                republish[path] = copy
                continue
            }
            // Core rechecked the live file after fetching. Return the
            // chosen copy for a write conditional on the remote revision.
            if let local = preferredArchiveCopies[LampExactID(path)] ?? preferredCopies[path] {
                republish[path] = local
                continue
            }
            if let type = LibrarySyncPass.moduleType(of: path) { changedModuleTypes.insert(type) }
            let kind = LampSyncFolderLayout.kind(of: path)
            if claimedCollection(kind) != nil || (claims.contains(.highlights) && kind == .module(.highlights)) {
                republish[path] = try await claimedWork {
                    guard let personalSide else { throw LibrarySyncError.incomplete([path]) }
                    if kind == .module(.highlights) { try checkHighlightArrival(path, from: url) }
                    if let type = claimedCollection(kind) {
                        changedModuleTypes.insert(type)
                        prepareArchiveRefresh(path)
                    }
                    let result = try await personalSide.reconcile([path: url])[path]
                    await reportHighlightFolds()
                    return result
                }
                continue
            }
            _ = try await installModule(path, from: url, merging: true)
            // A claimed module that took the server copy has no
            // collection to re-export, even if its registry row remains.
            if reconcilesIndependently(path) { continue }
            guard let id = heldModules[path]?.id ?? LampSyncFolderLayout.remoteModuleID(of: path),
                  let module = try database.registry.oldModule(id: id, excluding: claims) else { continue }
            let merged = scratch.appendingPathComponent("\(UUID().uuidString).lamp")
            try FileManager.default.createDirectory(at: scratch, withIntermediateDirectories: true)
            try exportedBytes(module).write(to: merged)
            republish[path] = merged
        }
        return republish
    }

    /// Deleted on another device after this copy was saved.
    func deleteLocally(_ path: String) async throws {
        if let kind = LampSyncFolderLayout.kind(of: path), case .module = kind, claimedCollection(kind) != nil {
            return try await deleteLocally(path, agreedDigest: nil, moduleExportAgreed: false)
        }
        try await deleteOtherLocalFile(path)
    }

    private func deleteOtherLocalFile(_ path: String) async throws {
        switch LampSyncFolderLayout.kind(of: path) {
        case .devotionalMedia, .noteMedia, .bookMedia:
            if let url = localURL(forMedia: path) { try? FileManager.default.removeItem(at: url) }
        case .commentaryMedia, .dictionaryMedia:
            // Pictures stay here even when removed elsewhere.
            return
        case .module:
            // Core's plan never asks for a collection; refused here as well.
            guard LampSyncLocalDeletion.target(of: path) != .collection else {
                throw LibrarySyncError.collectionKept(path)
            }
            guard let held = heldModules[path] else { return }
            if held.type == .highlights, claims.contains(.highlights) {
                try await claimedWork {
                    let owners = try await database.phone.library.highlightSets().filter {
                        LampExactID.same($0.moduleID, held.id)
                    }
                    // Swept after gathering: nothing remains to delete.
                    guard !owners.isEmpty else { return }
                    guard let personalSide, let gathered = highlightDigests[LampExactID(path)],
                          owners.count == 1, let current = owners.first, LampExactID.same(current.id, gathered.set.id),
                          try await documentDigest(current, moduleID: held.id) == gathered.digest else {
                        keptThoughDeletedElsewhere.insert(path)
                        return
                    }
                    try await personalSide.deleteLocally(path)
                    changedModuleTypes.insert(.highlights)
                }
                return
            }
            if claims.contains(held.type) {
                // Core's plan deselection stays in its own database. The
                // phone reads progress and selection from UserDatabase.
                try await database.phone.remove(moduleID: held.id, kind: held.type)
                changedModuleTypes.insert(held.type)
                return
            }
            if gatheredEditable.contains(path) {
                // Gathered, then edited here while the pass ran, which the
                // plan couldn't see: kept, and its record put back, so the
                // next pass weighs the edit's time against the deletion's.
                guard let changes = gatheredChanges[path],
                      try database.deleteEditableModule(id: held.id, ifUnchangedSince: changes)
                else {
                    keptThoughDeletedElsewhere.insert(path)
                    return
                }
                changedModuleTypes.insert(held.type)
                return
            }
            changedModuleTypes.insert(held.type)
            if held.type == .translation {
                try database.deleteTranslation(id: held.id)
            } else if held.type == .plan {
                // Its days go with it. Whether it is still followed, and its
                // ticks, arrive in the plan ledger from the device that
                // deleted it.
                try database.deletePlan(id: held.id)
            } else {
                try database.deleteAllEntriesForModule(moduleId: held.id)
                try database.deleteModule(id: held.id)
            }
        case .writingReview:
            // The file at that path only: a document's record gone elsewhere
            // isn't the writing's own.
            guard let place = LampWritingDocumentReview.place(of: path, record: LibrarySyncPass.heldReview(at: path, in: reviewStore))
            else { return }
            try reviewStore.remove(writingID: place.writingID, document: place.document)
            await notifyApp(.writingReviewsDidChange)
        default:
            return
        }
    }

    // MARK: Taking a module in

    static func moduleFileInfo(for path: String) -> ModuleFileInfo? {
        guard let type = LibrarySyncPass.moduleType(of: path),
              let id = LampSyncFolderLayout.remoteModuleID(of: path),
              let fileName = LampPath.removingPrefix(type.libraryFolder + "/", from: path) else { return nil }
        return ModuleFileInfo(id: id, type: type, filePath: fileName, fileHash: nil, modificationDate: nil)
    }

    /// Returns what this device holds at the path afterwards, as it would
    /// publish it, for an editable collection taken in whole; nil when that
    /// is the bytes that arrived. `merging` when both sides changed it;
    /// otherwise the copy here is as last agreed, and is simply replaced,
    /// unless it was edited while the pass ran.
    private func installModule(_ path: String, from url: URL, merging: Bool) async throws -> String? {
        guard let fileInfo = Self.moduleFileInfo(for: path) else { return nil }
        if keptOffForItsID(path) {
            print("[LibrarySync] \(path) kept off this device: its ID is a collection's or another module's here")
            return nil
        }
        let type = fileInfo.type
        let id = fileInfo.id
        let data = try Data(contentsOf: url, options: .alwaysMapped)
        let editable = [ModuleType.notes, .devotional, .highlights].contains(type)
        // The first pass after the switch has no records, so every installed
        // module arrives once. Most are the very bytes the archive already
        // installed; reinstalling would rewrite every verse and its search
        // index for nothing.
        if useArchive, !claims.contains(type), !editable,
           !recordedPaths.contains(LampExactID(path)), heldModules[path] != nil,
           let installed = archiveDigests()[id], installed == LibrarySyncPass.digest(data) {
            return nil
        }
        // Edited here since the pass gathered it, which core can't see in
        // the snapshot it planned from: both sides have changed it, so it is
        // taken as a merge is, and recorded as the bytes that arrived, so
        // the edit goes up next pass rather than counting as sent.
        var editedDuringPass = false
        // The count the set was found at as agreed, read before its export:
        // it is replaced only while still at it, since an edit made here
        // after the export read it would be erased.
        var agreedAt: Int64?
        if !merging, editable, let gathered = gatheredDigests[path], let module = try database.registry.oldModule(id: id, excluding: claims) {
            agreedAt = try? database.devotionalCollectionChanges(moduleID: id)
            editedDuringPass = try exportDigest(module) != gathered
        } else if !merging, type == .highlights, gatheredDigests[path] == nil {
            // Not here when the pass gathered. A set made here since under
            // the same name (`esv-highlights`), as a new device highlights
            // before its first pass ends, is merged rather than replaced;
            // one made from now on is caught by the count in the
            // replacement's transaction.
            agreedAt = try? database.devotionalCollectionChanges(moduleID: id)
            editedDuringPass = !(try database.getHighlightSets(forModule: id).isEmpty)
        }
        if try await modules.importRemoteModuleSnapshot(
            fileInfo: fileInfo, type: type,
            snapshot: LampSyncRemoteFile(data: data, revision: nil), storage: storage,
            mergingHighlights: merging || editedDuringPass,
            replacingUnchangedSince: editedDuringPass ? nil : agreedAt,
            libraryPaths: manifestPaths, pass: self
        ) {
            editedDuringPass = true
        }
        guard !claims.contains(type), editable, !editedDuringPass else { return nil }
        // The collection's change count around the export: an edit made
        // meanwhile, here off the main thread or there, would be recorded
        // as sent. Read before the publication check, so an edit whose rows
        // landed before its mark is caught by the count either way.
        let changesBefore = try? database.devotionalCollectionChanges(moduleID: id)
        guard let module = try database.registry.oldModule(id: id, excluding: claims),
              !(try database.pendingModulePublications(type: type).contains(id)) else { return nil }
        // This device spells the same content its own way; recording the
        // other device's bytes as what it holds would have it send its own
        // spelling back, and the other device answer with its own, for ever.
        let bytes: Data
        do {
            bytes = try exportedBytes(module)
        } catch where type == .highlights
            && ((try? database.getHighlightSets(forModule: id).isEmpty) ?? false) {
            // Deleted here since it was taken in: nothing to record.
            return nil
        }
        guard changesBefore == (try? database.devotionalCollectionChanges(moduleID: id)) else { return nil }
        return LibrarySyncPass.digest(bytes)
    }

    /// What the archive import installed, by module: the digest of each
    /// module's bytes as they were in the archive.
    static func archivedDigests() -> [String: String] {
        guard let data = UserDefaults.standard.data(forKey: ModuleSyncManager.portableArchiveImportStateKey),
              let state = try? JSONDecoder().decode(
                ModuleSyncManager.PortableArchiveImportState.self, from: data
              ) else { return [:] }
        return Dictionary(state.modules.map { ($0.id, $0.digest) }, uniquingKeysWith: { first, _ in first })
    }

    // MARK: The library

    /// This device's own export of an editable module, as a pass would send it.
    func exportDigest(_ module: Module) throws -> String {
        LibrarySyncPass.digest(try exportedBytes(module))
    }

    private func remotePath(type: ModuleType, fileName: String) -> String {
        "\(storage.directoryName(for: type))/\(fileName)"
    }

    /// A collection compiled for publishing, built once per change to it
    /// rather than once per pass.
    ///
    /// Compiling means a database built row by row, `ANALYZE`, `VACUUM` and
    /// zlib. A pass runs whenever anything changed, and an edit to one
    /// collection had all three recompiled — on the phone, where that is
    /// battery. The Mac's side of this is
    /// `lamp-bible-core/Documentation/decisions/0002`.
    ///
    /// Keyed on the count the database keeps of changes to that collection
    /// (`devotionalCollectionChanges`, triggers since v44 for writings and
    /// v45 for notes and highlights), read **before** the rows: a change made
    /// while this compiles counts as after it, so the next pass compiles
    /// again rather than publishing bytes that miss it.
    private func exportedBytes(_ module: Module) throws -> Data {
        let changes = try? database.devotionalCollectionChanges(moduleID: module.id)
        let generation = database.generation
        if let changes {
            Self.collectionExports.lock()
            let kept = Self.collectionExportsByID[module.id]
            Self.collectionExports.unlock()
            if let kept, kept.changes == changes, kept.generation == generation {
                return kept.bytes
            }
        }
        // The module's own row read **after** the count, not before: the row
        // carries the name, description, author and version that go into the
        // file, and a local import can change those between the two reads —
        // which would cache this collection's entries with the metadata they
        // had beforehand, under the new count, and keep it. Found by a Codex
        // review. The caller's copy was fetched earlier still.
        let current = (try? database.registry.oldModule(id: module.id, excluding: claims)) ?? module
        let bytes: Data = switch current.type {
        case .notes: try modules.exportNoteModuleToSQLite(current)
        case .devotional: try modules.exportDevotionalModuleToSQLite(current)
        case .highlights: try modules.exportHighlightModuleToSQLite(current)
        default: throw ModuleSyncError.moduleNotEditable(current.id)
        }
        if let changes {
            Self.collectionExports.lock()
            Self.collectionExportsByID[module.id] = (generation, changes, bytes)
            Self.collectionExports.unlock()
        }
        return bytes
    }

    /// Each collection's compiled bytes, with the change count they were
    /// built at and which database that count came from.
    ///
    /// The generation matters because the counters start again from zero with
    /// a new database file — a reset from Settings, a recovery — and the same
    /// few writes reproduce the same count, so a count alone would let this
    /// hand back a collection from before the reset.
    nonisolated private static let collectionExports = NSLock()
    nonisolated(unsafe) private static var collectionExportsByID:
        [String: (generation: UUID, changes: Int64, bytes: Data)] = [:]

    /// Digests of the files whose bytes do not change at a path — media and
    /// book pictures — kept for as long as the app runs, and only where the
    /// filesystem maintains an identity worth trusting
    /// (`lamp-bible-core/Documentation/decisions/0007`). The phone's library
    /// is on its own APFS volume, so this is the trusted case; a library
    /// somewhere else reads every file every pass, as it always did.
    nonisolated private static let digestCacheLock = NSLock()
    nonisolated(unsafe) private static var heldDigestCache: (root: String, cache: LampSyncDigestCache?)?

    nonisolated static func digestCache(forLibraryAt root: URL) -> LampSyncDigestCache? {
        let path = root.standardizedFileURL.path
        digestCacheLock.lock()
        defer { digestCacheLock.unlock() }
        if let held = heldDigestCache, held.root == path { return held.cache }
        let trusted = LampSyncIdentityTrust.trustsIdentity(ofVolumeAt: root)
        let cache = trusted ? LampSyncDigestCache() : nil
        heldDigestCache = (path, cache)
        return cache
    }

    /// A file's digest, from the cache where its kind and the filesystem
    /// allow it, and from its bytes otherwise.
    nonisolated private static func digest(
        forFileAt url: URL, kind: LampSyncFileKind, cache: LampSyncDigestCache?
    ) -> String? {
        guard let cache, kind.keepsDigestAgainstIdentity,
              let identity = try? LampFileIdentity(url: url) else {
            return try? LampSyncContentRevision.digest(forFileAt: url)
        }
        if let held = cache.digest(at: url, identity: identity) { return held }
        guard let read = try? LampSyncContentRevision.digest(forFileAt: url) else { return nil }
        cache.remember(read, at: url, identity: identity)
        return read
    }

    nonisolated static func installedReadOnlyModules(
        in database: ModuleDatabase, claims snapshot: Set<ModuleType>? = nil
    ) throws -> [(ModuleType, String, String, String?)] {
        let claims = snapshot ?? database.claimedKinds
        typealias Installed = (ModuleType, String, String, String?)
        let translations: [Installed] = claims.contains(.translation) ? [] : try database
            .getAllTranslations(bundledOnly: false).compactMap { translation -> Installed? in
                guard let filePath = translation.filePath, !filePath.isEmpty else { return nil }
                return (.translation, translation.id, filePath, translation.fileHash)
            }
        // Unclaimed, a plan was downloaded again on every pass, and a
        // deletion elsewhere never reached it.
        let plans: [Installed] = claims.contains(.plan) ? [] : try database.plans.installedPlanFiles(claims: claims).map {
            (ModuleType.plan, $0.id, $0.filePath, $0.fileHash)
        }
        // Quizzes neither, and they keep no file of their own: each is held
        // at the path its id spells, as the compiler names the file. Core
        // honours that only where an install was recorded there.
        // Inventory needs only IDs. Decoding QuizModule here would fail
        // before preflight could report a legacy NULL age_groups_json.
        let quizzes: [Installed] = claims.contains(.quiz) ? [] : try database.read { db in
            try String.fetchAll(db, sql: "SELECT id FROM quiz_modules ORDER BY name")
        }.map { (ModuleType.quiz, $0, "\($0).lamp", String?.none) }
        // The phone has no book editor or exporter. Even a book flagged
        // editable is held by revision, including its pictures. Otherwise
        // neither loop gathers it and every pass installs it again.
        // Inventory needs no display metadata. A weak legacy column
        // (e.g. a NULL dictionary name) belongs to the preflight report.
        let others = try database.read { db in
            try Row.fetchAll(db, sql: """
                SELECT id, type, file_path, file_hash FROM modules
                WHERE (is_editable = 0 OR type = 'book') AND file_path != '' AND type != 'translation'
                """).compactMap { row -> Installed? in
                    guard let type = ModuleType(rawValue: row["type"]), !claims.contains(type) else { return nil }
                    return (type, row["id"], row["file_path"], row["file_hash"])
                }
        }
        return translations + plans + quizzes + others
    }

    /// Writings' and notes' media present on this device, by server path.
    /// A book's pictures are gathered by core's rules instead.
    private func localMedia() -> [String: URL] {
        let documents = database.documentsURL
        var media: [String: URL] = [:]
        if !claims.contains(.devotional) {
            media = LibrarySyncPass.mediaFiles(in: documents, directory: LampSyncFolderLayout.devotionalMediaDirectory)
        }
        if !claims.contains(.notes) {
            media.merge(LibrarySyncPass.mediaFiles(in: documents, directory: LampSyncFolderLayout.noteMediaDirectory)) { kept, _ in kept }
        }
        return media
    }

    private func localURL(forMedia path: String) -> URL? {
        let documents = database.documentsURL
        switch LampSyncFolderLayout.kind(of: path) {
        case .devotionalMedia, .noteMedia:
            return documents.appendingPathComponent(path)
        case .bookMedia:
            return LampBookMediaFiles.installURL(
                forRemotePath: path, folders: moduleMedia.bookFolders(for:),
                otherModules: otherModuleIDs
            )
        case .commentaryMedia:
            return LampBookMediaFiles.installURL(
                forCommentaryRemotePath: path, ids: commentaryIDs,
                folders: moduleMedia.commentaryFolders(for:among:)
            )
        case .dictionaryMedia:
            return LampBookMediaFiles.installURL(
                forDictionaryRemotePath: path, ids: dictionaryIDs,
                folders: moduleMedia.dictionaryFolders(for:among:)
            )
        default:
            return nil
        }
    }

    /// A module this device will not take in. It keeps one module per ID,
    /// whatever its kind, so one named for a collection anywhere but that
    /// collection's path, a book called `writing` say, or one whose ID
    /// another kind already holds here, would be taken into that module and
    /// its rows replaced. Kept off instead, and held without a file, so it is
    /// neither fetched on every pass nor deleted here when deleted elsewhere,
    /// since it was never this device's to delete.
    private func keptOffForItsID(_ path: String) -> Bool {
        guard let type = LibrarySyncPass.moduleType(of: path),
              let id = LampSyncFolderLayout.remoteModuleID(of: path) else { return false }
        let collectionIDs = [LampSyncLocalDeletion.notesCollectionID, LampSyncLocalDeletion.writingCollectionID]
        if collectionIDs.contains(id), LampSyncLocalDeletion.target(of: path) != .collection { return true }
        if let installed = batchInstalls[LampExactID(id)], installed != type { return true }
        // A failed listing is not evidence of an ID collision. Treating
        // it as one would acknowledge a download without taking it in.
        // The importer can still merge personal rows in the old store.
        if blocked.installedListingFailed {
            return database.oldStoreHoldsAnotherKind(id: id, than: type, claims: claims)
        }
        return database.holdsAnotherKindOfModule(id: id, than: type, claims: claims)
    }

    /// A book's picture that core keeps out of the cache only because its
    /// book's ID, as the volume compares names, is another module's here.
    private func keptOffForAnotherModule(_ path: String) -> Bool {
        let folders = moduleMedia.bookFolders(for:)
        return LampSyncFolderLayout.kind(of: path) == .bookMedia
            && LampBookMediaFiles.installURL(forRemotePath: path, folders: folders, otherModules: otherModuleIDs) == nil
            && LampBookMediaFiles.installURL(forRemotePath: path, folders: folders) != nil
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

    /// Check the same inventory for carried pictures, fetches by name
    /// and standalone media, including installs since the last listing.
    func hasMediaFolder(for type: ModuleType, id: String) -> Bool {
        switch type {
        case .book:
            let key = LampBookMediaFiles.fileSystemKey(id)
            return !otherModuleIDs.contains { LampBookMediaFiles.fileSystemKey($0) == key }
        case .commentary:
            return !moduleMedia.commentaryFolders(for: id, among: commentaryIDs.ids).read.isEmpty
        case .dictionary:
            return !moduleMedia.dictionaryFolders(for: id, among: dictionaryIDs.ids).read.isEmpty
        default: return true
        }
    }

    private func hasNoMediaFolder(_ path: String) -> Bool {
        guard let id = LampSyncFolderLayout.remoteModuleID(of: path) else { return false }
        switch LampSyncFolderLayout.kind(of: path) {
        case .commentaryMedia: return !hasMediaFolder(for: .commentary, id: id)
        case .dictionaryMedia: return !hasMediaFolder(for: .dictionary, id: id)
        default: return false
        }
    }

    private func savedAt(_ module: Module, changedSinceSent: Bool) throws -> Int64? {
        let seconds: Int? = try database.read { db in
            switch module.type {
            case .notes:
                return try Int.fetchOne(db, sql: "SELECT max(last_modified) FROM note_entries WHERE module_id = ?", arguments: [module.id])
            case .devotional:
                return try Int.fetchOne(db, sql: "SELECT max(last_modified) FROM devotional_entries WHERE module_id = ?", arguments: [module.id])
            case .highlights:
                return try Int.fetchOne(db, sql: "SELECT max(last_modified) FROM highlight_sets WHERE module_id = ?", arguments: [module.id])
            default:
                return nil
            }
        }
        // Kept in whole seconds here, and weighed against a deletion's
        // milliseconds. A copy changed since it was last sent is taken as
        // saved at the end of its second, so an edit made in the same second
        // as a deletion elsewhere, after it, survives rather than going with
        // it: within one second the order can't be told, and keeping the
        // edit loses nothing. A copy as last sent is what the deletion
        // deleted, so it is taken at the start, and goes.
        return seconds.map { Int64($0) * 1_000 + (changedSinceSent ? 999 : 0) }
    }
}

// MARK: - Personal ledgers

extension PhonePassLibrary {
    private var personalClaims: Set<ModuleType> { claims.intersection(PersonalConversionPreflight.kinds) }

    func personalStamp() async throws -> Int64? {
        guard !personalClaims.isEmpty else { return nil }
        return try await database.phone.library.personalChangeStamp()
    }

    private func part(_ ledger: LampPersonalDeletionLedger, claimed: Bool) -> LampPersonalDeletionLedger {
        var result = LampPersonalDeletionLedger()
        for (item, entries) in ledger.entries where claims.contains(ModuleDatabase.owner(of: item)) == claimed {
            for (key, entry) in entries { result.set(entry, kind: item, key: key) }
        }
        return result
    }

    func contribution() async throws -> LampSyncBundleLedgers.Contribution {
        var ledger = try part(database.personalDeletionLedger(), claimed: false)
        if !personalClaims.isEmpty {
            ledger.merge(part(try await database.phone.library.personalDeletionLedger(), claimed: true))
        }
        return .init(personal: ledger)
    }

    // Both the bundle opened before gather and the one actually committed
    // can carry deletions. A concurrent writer can add them between the two.
    func receive(_ bundle: LampSyncSettingsBundle) async throws {
        try requirePersonalSide()
        if let ledger = LampSyncBundleLedgers.personalDeletions(in: bundle) {
            try database.mergePersonalDeletionLedger(part(ledger, claimed: false))
            let removed = try database.applyPersonalDeletionLedger()
            changedModuleTypes.formUnion(Self.moduleTypes(of: removed, in: database, claims: claims))
            if let side = personalSide {
                let library = database.phone.library
                let before = try await library.personalDeletionLedger()
                // Core clears a deleted note's conflict rows in the same write.
                try await side.applyPersonalDeletionLedger(part(ledger, claimed: true))
                let after = try await library.personalDeletionLedger()
                for item in LampPersonalItemKind.allCases where before.entries(of: item) != after.entries(of: item) {
                    changedModuleTypes.insert(ModuleDatabase.owner(of: item))
                }
            }
        }
        if !claims.contains(.highlights) {
            try LibrarySyncPass.settleEmptiedHighlightModules(source: source, database: database)
        }
    }
}

// MARK: - Running it

extension LibrarySyncPass {
    private static let revisionsKey = "LibrarySync.bundleRevisions.v1"
    private static var scheduled: Task<Void, Never>?
    /// A pass was asked for while one ran, which may have read before the
    /// change it's for: another follows it, however either was started.
    private static var passAgain = false

    #if DEBUG
    static func resetPassAgainForTesting() { passAgain = false }
    #endif

    /// Passes ended since launch, however they ended, and whether the one
    /// running has saved its records and cleared the changes it carried:
    /// what a wait on it watches. The records say what's unsent from there,
    /// before the pass's slower work after them; and a follow-up can start
    /// the moment one ends, `isSyncing` never seen false between them.
    private(set) static var passesEnded = 0
    private(set) static var runningPassSettled = false

    static func markPassSettled() { runningPassSettled = true }

    static func takeGate(_ modules: ModuleSyncManager) {
        modules.isSyncing = true
        runningPassSettled = false
    }

    /// Another pass once the one running ends.
    static func passAgainAfterThisOne() {
        passAgain = true
    }

    // A refresh that found the gate occupied waits for two completions,
    // including the launch conversion if that was holding it.
    static func releaseGate(_ modules: ModuleSyncManager, schedule: () -> Void) {
        modules.isSyncing = false
        let waiting = gateWaiters.removeValue(forKey: ObjectIdentifier(modules)) ?? []
        for waiter in waiting { waiter.resume() }
        passesEnded += 1
        guard passAgain else { return }
        passAgain = false
        schedule()
    }

    /// The bundle revision this device last read or wrote at an endpoint, or
    /// nil while the endpoint still holds the archive.
    static func bundleRevision(for source: String, defaults: UserDefaults = .standard) -> String? {
        (defaults.dictionary(forKey: revisionsKey) as? [String: String])?[source]
    }

    private static func remember(_ revision: String?, for source: String, defaults: UserDefaults = .standard) {
        var revisions = (defaults.dictionary(forKey: revisionsKey) as? [String: String]) ?? [:]
        revisions[source] = revision
        defaults.set(revisions, forKey: revisionsKey)
    }

    @concurrent nonisolated static func activeSource(for storage: ModuleStorage?) async -> String? {
        guard let endpoint = libraryEndpoint(for: storage), await isInUse(at: endpoint) else { return nil }
        return endpoint.librarySource
    }

    static func isInUse(at storage: any LibraryEndpoint) -> Bool {
        bundleRevision(for: storage.librarySource) != nil
    }

    /// The revision of the archive this device last imported, so that until
    /// the Mac migrates, finding out costs one HEAD rather than the library.
    private static func knownArchiveRevision() -> String? {
        guard let data = UserDefaults.standard.data(forKey: ModuleSyncManager.portableArchiveImportStateKey),
              let state = try? JSONDecoder().decode(
                ModuleSyncManager.PortableArchiveImportState.self, from: data
              ) else { return nil }
        return state.revision
    }

    /// The whole pass, once the server holds the settings bundle. While it
    /// still holds the archive this answers `.notMigrated`, touching nothing,
    /// and the archive pass runs as before.
    @discardableResult
    static func runIfMigrated(storage: any LibraryEndpoint) async throws -> Outcome {
        // A one-time search index rebuild may be running on its own
        // connection, and this pass writes the content it indexes.
        await SearchIndexMaintenance.waitUntilFinished()
        return try await withPassGate(ModuleSyncManager.shared, schedule: { schedule(on: storage, after: 0) }) {
            var pass = LibrarySyncPass(storage: storage, source: storage.librarySource)
            pass.makeParticipants = { bundle, versions in
                try UserSettingsSyncManager.shared.bundleParticipants(
                    for: bundle, versions: versions.map(\.bundle), storage: storage
                )
            }
            // Only WebDAV ever held the archive; a folder library has none.
            let archiveRevision = storage is WebDAVModuleStorage && !isInUse(at: storage)
                ? knownArchiveRevision() : nil
            // Every pass, scheduled and polled ones too, says whether it got as
            // far as checking the library's files, for the missing-module marks.
            SyncCoordinator.shared.libraryCheckStarted(source: pass.source)
            return try await pass.runIfMigrated(conversion: .live, knownArchiveRevision: archiveRevision)
        }
    }

    // A provider wipe waits for the pass and its conversion. Ordinary
    // refreshes still coalesce into a single scheduled follow-up.
    private static var gateWaiters: [ObjectIdentifier: [CheckedContinuation<Void, Never>]] = [:]

    static func withPassGate<Result>(
        _ modules: ModuleSyncManager, waiting: Bool = false, schedule: () -> Void, run: () async throws -> Result
    ) async throws -> Result {
        while waiting && modules.isSyncing {
            await withCheckedContinuation { gateWaiters[ObjectIdentifier(modules), default: []].append($0) }
            try Task.checkCancellation()
        }
        guard !modules.isSyncing else {
            passAgain = true
            throw SyncError.alreadyRunning
        }
        takeGate(modules)
        defer { releaseGate(modules, schedule: schedule) }
        return try await run()
    }

    // Keep the same pass and conversion wiring for a fixture with its own
    // database, defaults, library and enabled kinds.
    func runIfMigrated(conversion: LibraryConversion, knownArchiveRevision: String? = nil) async throws -> Outcome {
        precondition(conversion.database === database)
        var pass = self
        var settledManifest: LampSyncLibraryManifest?
        let outcome: Outcome
        do {
            let canConvert = try await conversion.recoverPersonalClaims(source: source)
            let claims = database.claimedKinds
            if canConvert, !Set(conversion.kinds).isSubset(of: claims) {
                pass.onSettled = { settledManifest = $0 }
            }
            outcome = try await pass.run(knownArchiveRevision: knownArchiveRevision, claims: claims)
        } catch {
            if database.isAppDatabase {
                SyncCoordinator.shared.libraryCheckFailed(source: source, reason: error.localizedDescription)
            }
            throw error
        }
        // What it installed or changed is in the indexes, not yet their lists.
        if database.isAppDatabase { SearchIndexMaintenance.refreshWordLists() }
        switch outcome {
        case .synced(let revision, _):
            Self.remember(revision, for: source, defaults: defaults)
            if let manifest = settledManifest {
                await conversion.synced(source: source, storage: storage, manifest: manifest)
            }
        case .notMigrated, .phoneLibrary: Self.remember(nil, for: source, defaults: defaults)
        }
        print("[LibrarySync] \(outcome)")
        return outcome
    }

    /// A highlight set deleted on another device goes from here through the
    /// ledger, which leaves its module behind with nothing in it. The module
    /// goes too, and its file is tombstoned if this device synced it, so the
    /// library agrees the set has gone rather than offering it back.
    nonisolated static func settleEmptiedHighlightModules(source: String, database: ModuleDatabase) throws {
        for id in try database.removeHighlightModulesWithoutSets() {
            let path = "\(LampSyncContentKind.highlights.folder)/\(id).lamp"
            if try database.syncFileRecord(source: source, path: path) != nil {
                try database.recordSyncLocalDeletion(source: source, path: path)
            }
        }
    }

    private static let archiveJudgementsKey = "LibrarySync.archiveJudgements.v1"

    /// Whether a library not moved yet was kept only by this device, which
    /// may then offer to move it. A folder is judged by its files. An archive
    /// is judged by what is in it, by core, once for each revision: it only
    /// changes when the device keeping it syncs, and a Mac's archive is told
    /// apart from its first entries.
    static func isThisDevicesOwnLibrary(
        in storage: Store, source: String, archiveRevision: String?
    ) async throws -> Bool {
        guard let archiveRevision else {
            return try await LampSyncSettingsStore.earlierLibrary(in: storage) == .phone
        }
        let token = LampSyncConditionalWrite.token(for: archiveRevision)
        let defaults = UserDefaults.standard
        var all = (defaults.dictionary(forKey: archiveJudgementsKey) as? [String: [String: String]]) ?? [:]
        if let judged = all[source]?[token] { return judged == "phone" }
        let phone = try await LampSyncSettingsStore.earlierLibrary(in: storage) == .phone
        all[source] = [token: phone ? "phone" : "mac"]
        defaults.set(all, forKey: archiveJudgementsKey)
        return phone
    }

    /// Moves a library only this device kept onto the settings bundle, once
    /// the person has agreed: claims it, then runs the pass, which adopts
    /// every file and compares it by value. Core refuses a library the Mac
    /// kept, writing nothing. A pass that fails after the claim throws
    /// `MovedButNotSynced`: the library has moved, and moving it again is
    /// not what to try. So does a claim the server took but couldn't confirm.
    @discardableResult
    static func movePhoneLibrary(
        storage: any LibraryEndpoint,
        claim: (any LibraryEndpoint) async throws -> Void = { _ = try await LampSyncSettingsStore.migratePhoneLibrary(in: $0) },
        sync: (any LibraryEndpoint) async throws -> Outcome = { try await LibrarySyncPass.runIfMigrated(storage: $0) }
    ) async throws -> Outcome {
        do {
            try await claim(storage)
        } catch let unconfirmed as LampSyncConditionalWrite.Unconfirmed {
            throw MovedButNotSynced(underlying: unconfirmed)
        }
        do {
            return try await sync(storage)
        } catch {
            throw MovedButNotSynced(underlying: error)
        }
    }

    /// A move whose bundle was written but whose first sync didn't finish.
    struct MovedButNotSynced: LocalizedError {
        let underlying: any Error

        var errorDescription: String? {
            "The library has moved to the new sync, but its first sync didn't finish: \(underlying.localizedDescription) Tap Sync Now in Settings to try again."
        }
    }

    /// Whether this device holds anything the server has not seen: settings,
    /// a module waiting to go up, or a membership change.
    ///
    /// The database and every writing's documents and review marks are read
    /// off the main thread: digesting them took about 20 ms on an iPhone 16
    /// with a small library, which the poll every 30 seconds would take out
    /// of scrolling anywhere in the app. The settings are asked here, where
    /// they're cached, since a read elsewhere can fill that cache with a
    /// copy older than an edit saved meanwhile.
    static func hasLocalWork(at storage: any LibraryEndpoint) async -> Bool {
        if UserDatabase.shared.hasUnsyncedChanges { return true }
        if SharedPreferenceArchiveSync.hasLocalChanges(
            source: UserSettingsSyncManager.shared.bundleSource(for: storage)
        ) { return true }
        let librarySource = storage.librarySource
        return await LibrarySyncPass(storage: storage, source: librarySource).hasLocalWork()
    }

    func hasLocalWork() async -> Bool {
        if await hasPersonalWork() { return true }
        let librarySource = source
        let database = database
        return await Task.detached(priority: .utility) {
            Self.hasStoredWork(librarySource: librarySource, database: database)
        }.value
    }

    private static let personalStampsKey = "LibrarySync.personalStamps.v1"

    func hasPersonalWork() async -> Bool {
        guard !database.claimedKinds.isDisjoint(with: PersonalConversionPreflight.kinds) else { return false }
        guard let stamp = try? await database.phone.library.personalChangeStamp() else { return true }
        return (defaults.dictionary(forKey: Self.personalStampsKey)?[source] as? NSNumber)?.int64Value != stamp
    }

    /// A module waiting to go up, a membership change, or a writing's
    /// document or marks unlike what was last sent.
    nonisolated static func hasStoredWork(
        librarySource: String, database: ModuleDatabase = .shared, records: LampSyncFileRecords? = nil
    ) -> Bool {
        if ModuleType.allCases.contains(where: {
            !((try? database.pendingModulePublications(type: $0).isEmpty) ?? true)
        }) { return true }
        if !((try? database.pendingManifestChanges(source: librarySource).isEmpty) ?? true) { return true }
        // Preflight already has the records. Keep the pass's lookup lazy.
        lazy var files = records ?? (try? database.libraryRecords(source: librarySource))
        return hasUnsentReviews(source: librarySource, database: database, records: files)
            || hasUnsentDocuments(source: librarySource, database: database, records: files)
    }

    /// A writing's document unlike what this device last sent or took in for
    /// it, written here or kept as a copy beside a download, or sent but not
    /// yet in a bundle the other devices read.
    nonisolated static func hasUnsentDocuments(source: String, database: ModuleDatabase = .shared) -> Bool {
        hasUnsentDocuments(source: source, database: database, records: try? database.libraryRecords(source: source))
    }

    nonisolated static func hasUnsentDocuments(
        source: String, database: ModuleDatabase, records: @autoclosure () -> LampSyncFileRecords?
    ) -> Bool {
        let documents = documentStore(in: database.fileURL.deletingLastPathComponent())
        guard let held = try? documents.held(), !held.isEmpty, let records = records() else { return false }
        return held.contains { path, url in
            guard let digest = try? LampSyncContentRevision.digest(forFileAt: url) else { return false }
            let record = records.record(path, in: source)
            return record?.uploadedDigest != digest || record?.pendingRevision != nil
        }
    }

    /// A writing's review marks unlike what this device last sent or took in
    /// for them: a clear or a mark made here, or a merge of a download with
    /// marks the server lacked, which goes back up.
    nonisolated static func hasUnsentReviews(source: String, database: ModuleDatabase = .shared) -> Bool {
        hasUnsentReviews(source: source, database: database, records: try? database.libraryRecords(source: source))
    }

    nonisolated static func hasUnsentReviews(
        source: String, database: ModuleDatabase, records: @autoclosure () -> LampSyncFileRecords?
    ) -> Bool {
        let reviews = LampWritingReviewStore(rootURL: database.fileURL.deletingLastPathComponent())
        guard let paths = try? reviews.paths(), !paths.isEmpty, let records = records() else { return false }
        return paths.contains { path in
            guard let digest = try? LampSyncContentRevision.digest(forFileAt: reviews.rootURL.appendingPathComponent(path))
            else { return false }
            return records.record(path, in: source)?.uploadedDigest != digest
        }
    }

    /// Whether a writing isn't at the endpoint `source` names as this device
    /// holds it: its collection, or a file kept with it, differs from what
    /// the records say was sent there or taken from there, or was sent but
    /// isn't yet in a bundle the other devices read. Judged at that endpoint,
    /// so a collection sent only to an earlier server, or a picture whose
    /// upload failed in a pass that sent the rest, still is.
    @concurrent nonisolated static func hasUnsentWriting(
        _ writingID: String, inModule moduleID: String, source: String,
        database: ModuleDatabase = .shared
    ) async -> Bool {
        let claimed = database.isClaimed(.devotional)
        if !claimed, (try? database.registry.getModule(id: moduleID)) == nil {
            return false
        }
        guard let records = try? database.libraryRecords(source: source),
              let queued = try? database.pendingManifestChanges(source: source)
        else { return true }
        let unlisted = Set(queued.map(\.path))
        func unsent(_ path: String, digest: String) -> Bool {
            records.changedSinceUpload(path, in: source, digest: digest)
                || records.record(path, in: source)?.pendingRevision != nil
                || unlisted.contains(path)
        }
        // An installed writing has no editable export but can have local documents.
        func unsentDocuments() -> Bool {
            let folder = LampWritingWorkspaceLayout.directoryName(for: writingID)
            guard let held = try? documentStore(in: database.documentsURL).documents(writingID: writingID) else { return true }
            for document in held {
                guard let path = try? LampWritingWorkspaceLayout.documentPath(folder: folder, name: document.name)
                else { continue }
                if unsent(path, digest: LampSyncContentRevision.digest(for: document.data)) { return true }
            }
            return unlisted.contains { LampWritingWorkspaceLayout.document(ofPath: $0)?.folder == folder }
        }
        let collection = "\(ModuleType.devotional.libraryFolder)/\(moduleID).lamp"
        if claimed {
            // The stamp covers other kinds too, and can advance even on
            // a failed upload. Check the actual cached export against this
            // source, and use the stamp to catch an edit during that read.
            let library = database.phone.library
            do {
                let before = try await library.personalChangeStamp()
                let data: Data
                if LampExactID.same(moduleID, WritingCollection.id) {
                    data = try await library.personalArchive(.writing, moduleID: moduleID)
                } else if try await library.editableModule(id: moduleID)?.kind == .devotional {
                    data = try await library.editableModuleArchive(id: moduleID)
                } else {
                    guard try await library.installedModules().contains(where: {
                        $0.kind == .devotional && LampExactID.same($0.id, moduleID)
                    }) else { return false }
                    return unsentDocuments()
                }
                guard try await library.personalChangeStamp() == before,
                      !unsent(collection, digest: LampSyncContentRevision.digest(for: data)) else { return true }
            } catch { return true }
        } else {
            guard let exported = exportDigest(ofCollection: moduleID), !unsent(collection, digest: exported)
            else { return true }
        }
        if unsentDocuments() { return true }
        let directory = LampSyncFolderLayout.devotionalMediaDirectory
        let own = "\(directory)/\(moduleID)/\(writingID)/"
        if claimed {
            // Match gather. A picture removed before its first sync can
            // remain on disk, but no writing or endpoint names it.
            let library = database.phone.library
            do {
                guard let writing = try await library.heldWriting(id: writingID) else { return false }
                let known = records.sources[source]?.files.keys.filter { $0.utf8.starts(with: own.utf8) } ?? []
                let media = LampSyncLocalFiles.devotionalMedia(
                    for: [writing], remoteModuleID: moduleID, inLibraryAt: library.rootURL, members: Set(known)
                )
                if !media.missing.isEmpty { return true }
                for file in media.candidates {
                    if unsent(file.path, digest: try LampSyncContentRevision.digest(forFileAt: file.url)) { return true }
                }
                return false
            } catch { return true }
        }
        let documents = database.documentsURL
        return mediaFiles(in: documents, directory: directory, under: own).contains { path, url in
            guard let digest = try? LampSyncContentRevision.digest(forFileAt: url) else { return true }
            return unsent(path, digest: digest)
        }
    }

    /// Each collection's export digest, with the change count it was taken
    /// at and which database that count came from, as `collectionExports`
    /// keeps them: asked again with nothing changed, the collection isn't
    /// exported.
    nonisolated private static let collectionDigests = NSLock()
    nonisolated(unsafe) private static var collectionDigestsByID:
        [String: (generation: UUID, changes: Int64, digest: String)] = [:]

    /// A collection's export digest, as a pass would send it. The count is
    /// read before the collection, so a change made while it's exported
    /// counts as after it.
    nonisolated private static func exportDigest(ofCollection moduleID: String) -> String? {
        let database = ModuleDatabase.shared
        guard let changes = try? database.devotionalCollectionChanges(moduleID: moduleID) else { return nil }
        let generation = database.generation
        collectionDigests.lock()
        let kept = collectionDigestsByID[moduleID]
        collectionDigests.unlock()
        if let kept, kept.changes == changes, kept.generation == generation { return kept.digest }
        guard let module = try? database.registry.getModule(id: moduleID),
              let exported = try? ModuleSyncManager.shared.exportDevotionalModuleToSQLite(module)
        else { return nil }
        let taken = digest(exported)
        collectionDigests.lock()
        collectionDigestsByID[moduleID] = (generation, changes, taken)
        collectionDigests.unlock()
        return taken
    }

    /// A pass a few seconds from now, after a burst of edits settles.
    static func schedule(on storage: any LibraryEndpoint, after delay: TimeInterval = 3) {
        scheduled?.cancel()
        scheduled = Task { @MainActor in
            try? await Task.sleep(nanoseconds: UInt64(delay * 1_000_000_000))
            guard !Task.isCancelled else { return }
            do {
                try await runIfMigrated(storage: storage)
            } catch {
                // The poll comes round again; a pass already running has
                // the edit in hand or the next one will.
                print("[LibrarySync] scheduled pass did not run: \(error)")
            }
        }
    }
}

// MARK: - Removing a module

extension ModuleSyncManager {
    /// A module the user removed here, already gone from the database.
    ///
    /// Each file this device synced for it is recorded as deleted, and the
    /// next pass tombstones it and reaps the copy. Deleting the files
    /// directly would leave no record of the deletion: absence never deletes
    /// anything, so another device would put its copy back. A library not
    /// moved yet is not this device's to change.
    func removeFromLibrary(
        type: ModuleType, moduleId: String, storage: ModuleStorage?, removalStamp: Int64? = nil,
        inUse: @MainActor (any LibraryEndpoint) -> Bool = { LibrarySyncPass.isInUse(at: $0) },
        schedule: @MainActor (any LibraryEndpoint) -> Void = { LibrarySyncPass.schedule(on: $0) }
    ) async {
        if [.notes, .devotional].contains(type), database.isClaimed(type) {
            let endpoint = libraryEndpoint(for: storage)
            var active: (any LibraryEndpoint)?
            if let endpoint, await inUse(endpoint) { active = endpoint }
            await recordPersonalRemoval(type: type, moduleId: moduleId, source: active?.librarySource, stamp: removalStamp)
            if let active { await schedule(active) }
            return
        }
        guard let storage else { return }
        if let endpoint = libraryEndpoint(for: storage), await LibrarySyncPass.isInUse(at: endpoint) {
            Self.recordModuleRemoval(type: type, moduleId: moduleId, source: endpoint.librarySource, database: .shared)
            await LibrarySyncPass.schedule(on: endpoint)
        }
    }

    @concurrent func recordNotesRemoval(moduleId: String, source: String?, stamp: Int64?) async {
        await recordPersonalRemoval(type: .notes, moduleId: moduleId, source: source, stamp: stamp)
    }

    @concurrent func recordPersonalRemoval(type: ModuleType, moduleId: String, source: String?, stamp: Int64?) async {
        guard let path = try? LampSyncFolderLayout.modulePath(kind: .init(type), moduleID: moduleId) else { return }
        do { try database.forgetPersonalModuleRecords(path, queuingAt: source, stamp: stamp) }
        catch {
            libraryPassLogger.error("Could not record module removal: \(PhoneLibrary.errorCase(error), privacy: .public)")
        }
    }

    /// Only what this device synced: a path it never had a record of
    /// is not its to tombstone.
    static func recordModuleRemoval(
        type: ModuleType, moduleId: String, source: String, database: ModuleDatabase
    ) {
        let records = (try? database.syncFileRecords(source: source, type: type, moduleID: moduleId)) ?? []
        for record in records where LampSyncLocalDeletion.target(of: record.path).isAllowed {
            try? database.recordSyncLocalDeletion(source: source, path: record.path)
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

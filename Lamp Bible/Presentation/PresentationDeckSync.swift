import Foundation
import os
import LampCore
import LampModuleKit

/// Brings Mac-authored presentation decks to this device, on either backend.
///
/// A deck sits at the same relative path — `Workspaces/Presentations` — whether
/// the Mac published a compressed sync archive or an expanded sync folder. That
/// is what makes parity cheap here: WebDAV reads decks out of the archive it
/// has already downloaded, and iCloud reads the same paths as loose files, and
/// both hand the result to the one merge decision in `LampCore`.
///
/// This pull never publishes. A deck deleted here is recorded beside the
/// mirror, the sync pass publishes that record, and the pull reads it too, so
/// the server's copy can't bring the deck back before it's published.
enum PresentationDeckSync {
    /// Pulls running, and whether a prune waits for them. A pull writes a
    /// deck's files before the deck, so a prune between the two would take
    /// files its deck is about to want.
    private struct Pulls { var running = 0; var pruneWaiting = false }
    private static let pulls = OSAllocatedUnfairLock(initialState: Pulls())

    /// Runs `change` to the stored decks with no pull writing decks, no prune
    /// and no other deletion beside it. It can't await anything: a pull takes
    /// this only to write, not while it fetches.
    static func withDecksToItself<Result: Sendable>(_ change: @Sendable () throws -> Result) rethrows -> Result {
        try pulls.withLock { _ in try change() }
    }

    /// Prunes the synced files after a change to what this device downloads,
    /// or, while a pull runs, once the last one ends, however it ends. Held
    /// for the prune, so no pull starts midway.
    static func pruneAfterDownloadChange(_ decks: PresentationDeckStorage = .shared) throws {
        try pulls.withLock { pulls in
            guard pulls.running == 0 else {
                pulls.pruneWaiting = true
                return
            }
            try decks.pruneSyncedAssets()
        }
    }

    /// Lets iCloud Drive evict its own copies of the videos and clips this
    /// device doesn't hold: reading one to mirror it downloaded it into the
    /// container too. The server keeps them.
    static func evictUnwantedICloudCopies(root: URL, decks: PresentationDeckStorage = .shared) {
        let stored = decks.revisions(in: decks.syncedStore).map(\.deck)
        let unwanted = LampPresentationLargeAssets.largeNames(in: stored)
            .subtracting(decks.wantedSyncedAssets(of: stored))
        evictICloudCopies(of: unwanted, root: root)
    }

    /// The same for the files `names`, wherever iCloud kept copies, whatever
    /// syncs now.
    static func evictICloudCopies(_ names: Set<String>) {
        guard let icloud = ICloudModuleStorage.shared.libraryEndpoint() else { return }
        evictICloudCopies(of: names, root: icloud.store.root)
    }

    private static func evictICloudCopies(of names: Set<String>, root: URL) {
        let folder = root.appendingPathComponent(LampPresentationDeckPortableLayout.assetsDirectoryPath)
        for name in names {
            try? FileManager.default.evictUbiquitousItem(at: folder.appendingPathComponent(name))
        }
    }

    private static func endPull(_ decks: PresentationDeckStorage) {
        let pruned = pulls.withLock { pulls in
            pulls.running -= 1
            guard pulls.running == 0, pulls.pruneWaiting else { return false }
            pulls.pruneWaiting = false
            try? decks.pruneSyncedAssets()
            return true
        }
        if pruned {
            Task { @MainActor in
                NotificationCenter.default.post(name: .presentationDecksDidChange, object: nil)
            }
        }
    }

    /// What a pull did, and what it couldn't fetch.
    struct Outcome {
        /// Decks or their files changed here.
        var changed = false
        /// Paths the library has that this device wanted and couldn't read:
        /// a deck, a picture or a video, or the asset folder itself. Not a
        /// failure of the pass: a slide without its file shows the picture's
        /// still, and these are tried again later (`Retry`).
        var unfetched: Set<String> = []
    }

    /// Decks are the Mac's to publish, as files in the library's deck folder
    /// on either provider; this device mirrors them. `libraryHas` says
    /// whether the library's manifest records a path, so a file it has that
    /// the folder doesn't list yet is waited for, and one no one ever had is
    /// not. `source` names the server as the pass does, for the deletions
    /// made on this device: they count here from the moment they're made.
    @discardableResult
    static func pull(
        from storage: ModuleStorage,
        source: String? = nil,
        deletions bundleDeletions: Data? = nil,
        libraryHas: (String) -> Bool = { _ in false },
        into decks: PresentationDeckStorage = .shared,
        isAppDatabase: Bool = true
    ) async throws -> Outcome {
        // A fixture has its own files. It must never finish a pending
        // prune for the app or tell the app's views to reload.
        if isAppDatabase { pulls.withLock { $0.running += 1 } }
        defer { if isAppDatabase { endPull(decks) } }
        var outcome = Outcome()
        // What can't be finished now is in the plan below too.
        if let source, (try? decks.finishDeletions(mirroring: source)) == true {
            outcome.changed = true
            // Told now, since a pull that can't reach the server stops here.
            if isAppDatabase { NotificationCenter.default.post(name: .presentationDecksDidChange, object: nil) }
        }
        let directory = LampPresentationDeckPortableLayout.directoryPath
        let listings = try await storage.listFiles(path: directory)

        var incoming: [LampPresentationDeckRevision] = []
        for listing in listings {
            let path = "\(directory)/\(listing.name)"
            guard LampPresentationDeckPortableLayout.isDeckPath(path) else { continue }
            // One unreadable deck must not stop the rest from arriving. One
            // that can't be read is tried again; one that reads but doesn't
            // decode would read the same next time.
            let file: DatedFile
            do {
                file = try await storage.readDatedFile(path: path, listed: listing.modificationDate)
            } catch {
                outcome.unfetched.insert(path)
                continue
            }
            guard let deck = try? LampPresentationDeckStore.decode(file.data) else { continue }
            incoming.append(LampPresentationDeckRevision(deck: deck, data: file.data, modifiedAt: file.modifiedAt))
        }

        // With the settings bundle in use, deck deletions travel in it.
        var deletions = LampPresentationDeckDeletionLedger()
        if let bundleDeletions {
            deletions = LampPresentationDeckDeletionLedger.decoded(from: bundleDeletions)
        } else if listings.contains(where: {
            $0.name == LampPresentationDeckPortableLayout.deletionsFilename
        }), let data = try? await storage.readFile(
            path: LampPresentationDeckPortableLayout.deletionsPath
        ) {
            deletions = LampPresentationDeckDeletionLedger.decoded(from: data)
        }

        // What the pull will leave stored, so the files those decks want can
        // be fetched before the decks are written.
        let local = decks.revisions(in: decks.syncedStore)
        let deletedHere = try deletionsMadeHere(for: source, in: decks)
        let plan = LampPresentationDeckPortablePull.plan(
            incoming: incoming,
            deletions: deletions.merging(deletedHere),
            local: local
        )
        var stored = Dictionary(local.map { ($0.id, $0.deck) }, uniquingKeysWith: { first, _ in first })
        for revision in plan.decksToSave { stored[revision.id] = revision.deck }
        for id in plan.deckIDsToDelete { stored[id] = nil }
        // Videos and clips come down only where this device asked for them;
        // a slide without its video shows the picture's still.
        let wanted = decks.wantedSyncedAssets(of: Array(stored.values))

        let assetsDirectory = LampPresentationDeckPortableLayout.assetsDirectoryPath
        var assetListings: [StoredFileListing] = []
        do {
            assetListings = try await storage.listFiles(path: assetsDirectory)
        } catch {
            // Not an empty folder: nothing listed can be told apart from
            // nothing there.
            outcome.unfetched.insert(assetsDirectory)
        }
        for listing in assetListings {
            let path = "\(assetsDirectory)/\(listing.name)"
            guard LampPresentationDeckPortableLayout.isAssetPath(path), wanted.contains(listing.name) else { continue }
            // Images are merged newest-wins, so one held here newer than the
            // listed copy, or as new and the same size, would be kept anyway:
            // don't fetch it again. One only as new but of another size is
            // fetched, for the merge's tie rule to decide as the Mac's does.
            let local = decks.syncedStore.assetsDirectoryURL.appendingPathComponent(listing.name)
            if let listed = listing.modificationDate,
               let values = try? local.resourceValues(forKeys: [.contentModificationDateKey, .fileSizeKey]),
               let held = values.contentModificationDate,
               held > listed || (held == listed && listing.size != nil && values.fileSize.map(Int64.init) == listing.size) {
                continue
            }
            // Written as each arrives: a video can be 100 MB, and holding
            // every changed one until the last is read could cost the app
            // its memory. One that can't be read, or written here, is tried
            // again later.
            do {
                let file = try await storage.readDatedFile(path: path, listed: listing.modificationDate)
                if try decks.mergeSyncedAsset(
                    LampPresentationAssetRevision(name: listing.name, data: file.data, modifiedAt: file.modifiedAt)
                ) {
                    outcome.changed = true
                }
            } catch {
                outcome.unfetched.insert(path)
            }
        }
        // A wanted file the library records but the folder doesn't list yet,
        // as iCloud can show a manifest before the file it names.
        let listedNames = Set(assetListings.map(\.name))
        for name in wanted where !listedNames.contains(name) {
            let path = "\(assetsDirectory)/\(name)"
            let held = FileManager.default.fileExists(
                atPath: decks.syncedStore.assetsDirectoryURL.appendingPathComponent(name).path
            )
            if !held, libraryHas(path) { outcome.unfetched.insert(path) }
        }

        // Decks after their images, so a deck isn't shown before what it
        // draws has arrived.
        let changedSoFar = outcome.changed
        let (changed, pruned) = try withDecksToItself { [incoming, deletions] () throws -> (Bool, Bool) in
            // A deck deleted here while this fetched isn't written back.
            let latest = try deletionsMadeHere(for: source, in: decks)
            let plan = latest == deletedHere ? plan : LampPresentationDeckPortablePull.plan(
                incoming: incoming,
                deletions: deletions.merging(latest),
                local: decks.revisions(in: decks.syncedStore)
            )
            if !plan.isEmpty { try decks.applySyncPlan(plan) }
            let changed = changedSoFar || !plan.isEmpty
            // Images are kept only for as long as a stored deck references
            // them. Pruned on every pull, so one left behind by a pull cut
            // short goes on the next; a deck that can't be read keeps them
            // all. Only a pull that changed something reports a failed prune.
            let heldBefore = decks.syncedAssetCount()
            if changed {
                try decks.pruneSyncedAssets()
            } else {
                try? decks.pruneSyncedAssets()
            }
            // A prune alone, of videos no longer asked for, changes what the
            // deck list says is here.
            return (changed, decks.syncedAssetCount() < heldBefore)
        }
        outcome.changed = changed
        if let icloud = storage as? ICloudLibraryStorage {
            evictUnwantedICloudCopies(root: icloud.store.root, decks: decks)
        }

        if isAppDatabase, outcome.changed || pruned {
            NotificationCenter.default.post(name: .presentationDecksDidChange, object: nil)
        }
        return outcome
    }

    private static func deletionsMadeHere(
        for source: String?, in decks: PresentationDeckStorage
    ) throws -> LampPresentationDeckDeletionLedger {
        guard let source else { return .init() }
        return try LampPresentationDeckSync.deletions(in: decks.syncedStore.rootURL, mirroring: source)
    }

    // MARK: - Retrying what a pull couldn't fetch

    /// When to try again for files a pull couldn't fetch: after a minute,
    /// five, then fifteen, and then not until something else runs a pass. In
    /// memory only, since every pull tries everything again from disk.
    struct Retry: Equatable {
        static let delays: [TimeInterval] = [60, 300, 900]

        private(set) var unfetched: Set<String> = []
        private(set) var attempts = 0
        private(set) var notBefore: Date?

        /// What a pull left unfetched. Nothing clears it; something new
        /// starts the delays again; the same again leaves them, so a retry
        /// that fetches nothing moves on to the next delay.
        mutating func record(_ paths: Set<String>, now: Date) {
            guard !paths.isEmpty else {
                self = Retry()
                return
            }
            guard paths != unfetched else { return }
            unfetched = paths
            attempts = 0
            notBefore = now.addingTimeInterval(Self.delays[0])
        }

        /// Whether a retry is due now, and if so takes it: the next delay
        /// starts when it's claimed, not when its pull ends, so a pass that
        /// fails before reaching the decks isn't claimed every poll.
        mutating func claim(now: Date) -> Bool {
            guard !unfetched.isEmpty, let notBefore, now >= notBefore else { return false }
            attempts += 1
            self.notBefore = attempts < Self.delays.count
                ? now.addingTimeInterval(Self.delays[attempts]) : nil
            return true
        }

        /// The delays from the start, as when a download is asked for again
        /// or the app comes forward; both run a pass of their own.
        mutating func reset(now: Date) {
            guard !unfetched.isEmpty else { return }
            attempts = 0
            notBefore = now.addingTimeInterval(Self.delays[0])
        }
    }

    private static let retry = OSAllocatedUnfairLock(initialState: Retry())

    /// Records what the pass's pull couldn't fetch.
    static func recordUnfetched(_ paths: Set<String>, now: Date = Date()) {
        retry.withLock { $0.record(paths, now: now) }
    }

    /// Whether the poll should run a pass to fetch them again.
    static func claimRetry(now: Date = Date()) -> Bool {
        retry.withLock { $0.claim(now: now) }
    }

    static func resetRetry(now: Date = Date()) {
        retry.withLock { $0.reset(now: now) }
    }
}

private extension LampPresentationDeckDeletionLedger {
    func merging(_ other: Self) -> Self {
        var merged = self
        merged.merge(other)
        return merged
    }
}

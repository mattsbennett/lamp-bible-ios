import Foundation
import LampCore
import LampModuleKit

/// Where a deck on this device came from.
///
/// Synced decks are a mirror of what a Mac published, and deleting one
/// deletes it on every device (`deleteSyncedDeck`). Imported decks were
/// opened on this device, and removing one touches nothing else.
enum PresentationDeckOrigin: String, Sendable {
    case synced
    case imported
}

struct PresentationDeckEntry: Identifiable, Sendable {
    let deck: LampPresentationDeck
    let origin: PresentationDeckOrigin
    let modifiedAt: Date?

    var id: String { deck.id }
    var title: String { deck.title }

    var visibleSlides: [LampPresentationSlide] {
        deck.slides.filter { !$0.isHidden }
    }

    /// The writing this deck was made from, if it was made from one, under
    /// either of the format's names for the link, as core reads it.
    var linkedWritingID: String? { deck.writingID }

    /// Writing IDs are UUIDs, which one platform may spell in capitals and
    /// another not.
    func isLinked(toWriting writingID: String) -> Bool {
        linkedWritingID?.caseInsensitiveCompare(writingID) == .orderedSame
    }

    /// A deck published from a Mac with nothing behind it: made from a writing
    /// that has gone, or a starter nobody wrote in. A Mac keeps both until
    /// someone deletes them. A deck kept on this device is the user's
    /// own, whatever it links to.
    func isLeftover(hasWriting: (String) -> Bool) -> Bool {
        guard origin == .synced else { return false }
        if let linkedWritingID {
            return !hasWriting(linkedWritingID)
        }
        return deck.isUnwrittenStarter
    }
}

private extension LampPresentationDeck {
    /// Still what a new deck starts as. Slide Studio saves a deck the moment
    /// it makes one, so this is published whether or not anyone wrote in it.
    var isUnwrittenStarter: Bool {
        func words(_ deck: LampPresentationDeck) -> [[String]] {
            deck.slides.map { [$0.speakerNotes] + $0.blocks.map(\.text) }
        }
        let starter = LampPresentationDeck.starter()
        return title == starter.title && words(self) == words(starter)
    }
}

/// The device's deck files, kept in two directories so sync and the user never
/// fight over the same copy.
///
/// iOS shows decks authored on a Mac and decks the user opened locally, and
/// publishes neither. All it sends is the record of a synced deck deleted
/// here, which core keeps beside the mirror, one for each server, and the
/// sync pass publishes.
struct PresentationDeckStorage: Sendable {
    static let shared = PresentationDeckStorage()

    /// `Documents/Presentations` — replaced by sync.
    let syncedStore: LampPresentationDeckStore
    /// `Documents/Imported/Presentations` — opened on this device.
    let importedStore: LampPresentationDeckStore
    /// Where the large-file settings are kept, which the Settings screen
    /// and the deck list write as app storage.
    nonisolated(unsafe) let defaults: UserDefaults

    init(documentsURL: URL? = nil, defaults: UserDefaults = .standard) {
        self.defaults = defaults
        let root = documentsURL
            ?? FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
        syncedStore = LampPresentationDeckStore(rootURL: root)
        importedStore = LampPresentationDeckStore(
            rootURL: root.appendingPathComponent("Imported", isDirectory: true)
        )
    }

    /// The store a deck's images resolve against. A deck imported on this
    /// device arrived as a single file with no images beside it, so its image
    /// blocks resolve in the imported directory and simply find nothing there.
    func store(for entry: PresentationDeckEntry) -> LampPresentationDeckStore {
        entry.origin == .synced ? syncedStore : importedStore
    }

    // MARK: - Reading

    /// Every deck this device can show, newest-looking name order, with a
    /// synced copy winning over an imported one of the same deck.
    /// Through `LampPresentationDeckStore.decks()`, which reads only the deck
    /// files that have changed since this process last read them
    /// (`lamp-bible-core/Documentation/decisions/0003`). This used to decode
    /// and validate every deck in both directories — and
    /// `linkedWritingIDs()` and `entries(forWriting:)` each ask again, so the
    /// writings list paid for it to answer whether one writing had a deck.
    ///
    /// `revisions(in:)` is still the way to the bytes, which a sync merge
    /// needs; a listing does not.
    func entries() -> [PresentationDeckEntry] {
        var byID: [String: PresentationDeckEntry] = [:]
        for (origin, store) in [
            (PresentationDeckOrigin.imported, importedStore),
            (PresentationDeckOrigin.synced, syncedStore),
        ] {
            for deck in (try? store.decks()) ?? [] {
                byID[deck.id] = PresentationDeckEntry(
                    deck: deck,
                    origin: origin,
                    modifiedAt: store.modificationDate(ofDeck: deck.id)
                )
            }
        }
        return byID.values.sorted {
            $0.deck.title.localizedStandardCompare($1.deck.title) == .orderedAscending
        }
    }

    /// The decks to list, given the writings held here, include
    /// all but the leftovers. Those stay stored: a writing missing here may
    /// only not have arrived yet, and deleting its deck would delete it on
    /// every device.
    func listedEntries(hasWriting: (String) -> Bool) -> [PresentationDeckEntry] {
        entries().filter { !$0.isLeftover(hasWriting: hasWriting) }
    }

    /// The decks made from one writing, so the writing can offer them.
    func entries(forWriting writingID: String) -> [PresentationDeckEntry] {
        entries().filter { $0.isLinked(toWriting: writingID) }
    }

    /// Every writing at least one deck was made from.
    func linkedWritingIDs() -> Set<String> {
        Set(entries().compactMap { $0.linkedWritingID?.uppercased() })
    }

    /// Stored copies with the bytes and dates a merge decision needs. A deck
    /// this build cannot validate is skipped rather than failing the listing.
    func revisions(in store: LampPresentationDeckStore) -> [LampPresentationDeckRevision] {
        let fileManager = FileManager.default
        let directory = store.decksDirectoryURL
        guard let contents = try? fileManager.contentsOfDirectory(
            at: directory,
            includingPropertiesForKeys: [.contentModificationDateKey, .isRegularFileKey],
            options: [.skipsHiddenFiles]
        ) else { return [] }

        return contents.compactMap { url in
            guard url.pathExtension.lowercased()
                    == LampPresentationDeckPortableLayout.deckExtension,
                  (try? url.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile) == true,
                  let data = try? Data(contentsOf: url),
                  let deck = try? LampPresentationDeckStore.decode(data)
            else { return nil }
            let modified = try? url
                .resourceValues(forKeys: [.contentModificationDateKey])
                .contentModificationDate
            return LampPresentationDeckRevision(
                deck: deck,
                data: data,
                modifiedAt: modified ?? .distantPast
            )
        }
    }

    // MARK: - Import

    /// Validates a `.lampdeck` document and keeps it on this device.
    ///
    /// The file may be outside the app's container — a Files pick, an AirDrop,
    /// a share sheet — so the read is security scoped.
    @discardableResult
    func importDeck(from url: URL) throws -> LampPresentationDeck {
        let scoped = url.startAccessingSecurityScopedResource()
        defer { if scoped { url.stopAccessingSecurityScopedResource() } }

        let data = try Data(contentsOf: url)
        let deck = try LampPresentationDeckStore.decode(data)
        try importedStore.save(deck)
        return deck
    }

    func removeImportedDeck(id: String) throws {
        try importedStore.delete(id: id)
    }

    // MARK: - Sync

    /// Writes what a pull decided, stamping each deck with the modification
    /// date it was published with so the next pull compares like with like.
    ///
    /// The published bytes are stored verbatim rather than re-encoded: when two
    /// copies share a modification time the merge decision falls back to
    /// comparing bytes, and re-encoding could make an identical deck look
    /// different.
    func applySyncPlan(_ plan: LampPresentationDeckPortablePull.Plan) throws {
        let fileManager = FileManager.default
        if !plan.decksToSave.isEmpty {
            try fileManager.createDirectory(
                at: syncedStore.decksDirectoryURL,
                withIntermediateDirectories: true
            )
        }
        for revision in plan.decksToSave {
            let url = syncedStore.deckFileURL(for: revision.id)
            try revision.data.write(to: url, options: [.atomic])
            // A deck kept without its date would lose to every later copy.
            try fileManager.setAttributes(
                [.modificationDate: revision.modifiedAt],
                ofItemAtPath: url.path
            )
        }
        for id in plan.deckIDsToDelete {
            // Several IDs can share a filename, so the file may hold another
            // deck, one just saved over it even.
            let url = syncedStore.deckFileURL(for: id)
            if let held = deckID(at: url), !LampExactID.same(held, id) { continue }
            try syncedStore.delete(id: id)
        }
    }

    // MARK: - Deleting a synced deck

    /// How a deletion that wasn't refused ended.
    enum SyncedDeletion: Equatable, Sendable {
        case done
        /// Recorded, so it's sent, but the deck's file couldn't be removed.
        /// `finishDeletions` removes it, and what goes with it, later.
        case removalPending
        /// The deck went, and a copy opened on this device couldn't be
        /// removed, for the reason given. Nothing tries that again.
        case openedCopyStays(String)
    }

    /// Deletes a synced deck, and any copy of it opened on this device.
    /// `source` names the server these decks mirror, as the sync pass does:
    /// the deletion is recorded for it, and the next pass there publishes it.
    /// Nil, for sync turned off, removes this device's copies and records
    /// nothing. The writing it was made from is never touched.
    ///
    /// Throws only where nothing of the deletion was done, the deck and all
    /// that goes with it still here: most often one of core's refusals, with
    /// a sentence for the person. An ID core can't delete from a mirror is
    /// refused with sync off too, since another deck's file can have the name
    /// its own would.
    ///
    /// Reads every deck and can wait on iCloud, so call it off the main actor.
    @discardableResult
    func deleteSyncedDeck(
        id: String, source: String?, at now: Date = Date(),
        evicting: (Set<String>) -> Void = PresentationDeckSync.evictICloudCopies
    ) throws -> SyncedDeletion {
        guard LampPresentationDeckSync.mirrorCanDelete(id) else {
            throw LampPresentationDeckSync.MirrorDeletionRefusal.unsupportedID
        }
        let (ended, videos) = try PresentationDeckSync.withDecksToItself { () throws -> (SyncedDeletion, Set<String>) in
            let before = revisions(in: syncedStore).map(\.deck)
            if let source {
                do {
                    // False says the deck had already gone, and what was kept
                    // for it goes all the same.
                    try LampPresentationDeckSync.deleteDeck(id, in: syncedStore.rootURL, mirroring: source, at: now)
                } catch where !(error is LampPresentationDeckSync.MirrorDeletionRefusal) && isRecorded(id, mirroring: source) {
                    return (.removalPending, [])
                }
            } else {
                try removeCopy(of: id, in: syncedStore)
            }
            let ended: SyncedDeletion
            do { try clearAfterDeleting(id); ended = .done } catch { ended = .openedCopyStays(error.localizedDescription) }
            let videos = LampPresentationLargeAssets.largeNames(in: before.filter { LampExactID.same($0.id, id) })
            guard !videos.isEmpty else { return (ended, []) }
            return (ended, videos.subtracting(wantedSyncedAssets(of: revisions(in: syncedStore).map(\.deck))))
        }
        guard ended != .removalPending else { return ended }
        if !videos.isEmpty { evicting(videos) }
        // Files a failed prune leaves are pruned by the next pull.
        try? PresentationDeckSync.pruneAfterDownloadChange(self)
        Task { @MainActor in
            NotificationCenter.default.post(name: .presentationDecksDidChange, object: nil)
        }
        return ended
    }

    /// Whether a deletion kept for `source` covers the copy stored here, so
    /// `finishDeletions` will remove it.
    private func isRecorded(_ id: String, mirroring source: String) -> Bool {
        guard let deletions = try? LampPresentationDeckSync.deletions(in: syncedStore.rootURL, mirroring: source),
              let saved = modificationDate(of: syncedStore.deckFileURL(for: id)) else { return false }
        return deletions.deletes(id, modifiedAt: saved)
    }

    /// Removes the decks whose deletion was recorded here for `source` and
    /// stopped before the deck went, as when the app was closed between the
    /// two or the file couldn't be removed. Whether any did.
    @discardableResult
    func finishDeletions(mirroring source: String) throws -> Bool {
        try PresentationDeckSync.withDecksToItself {
            let finished = try LampPresentationDeckSync.finishDeletions(in: syncedStore.rootURL, mirroring: source)
            guard !finished.isEmpty else { return false }
            let deletions = try LampPresentationDeckSync.deletions(in: syncedStore.rootURL, mirroring: source)
            // A copy opened here since is kept.
            for id in finished { try? clearAfterDeleting(id, at: deletions.deletedAt[id] ?? .distantPast) }
            return true
        }
    }

    /// What goes with a deleted deck: the choice to download its videos, and
    /// a copy opened here, which would otherwise take its place in the list.
    private func clearAfterDeleting(_ id: String, at deletedAt: Date = .distantFuture) throws {
        if decksDownloadingLarge.contains(id) { setDownloadsLargeFiles(false, forDeck: id) }
        try removeCopy(of: id, in: importedStore, savedBy: deletedAt)
    }

    /// Removes the file `store` keeps the deck `id` in, if it holds that deck
    /// and was saved by then.
    private func removeCopy(
        of id: String, in store: LampPresentationDeckStore, savedBy date: Date = .distantFuture
    ) throws {
        let url = store.deckFileURL(for: id)
        guard let saved = modificationDate(of: url), saved <= date, LampExactID.same(deckID(at: url), id) else { return }
        try FileManager.default.removeItem(at: url)
    }

    private func modificationDate(of url: URL) -> Date? {
        try? FileManager.default.attributesOfItem(atPath: url.path)[.modificationDate] as? Date
    }

    private func deckID(at url: URL) -> String? {
        (try? Data(contentsOf: url)).flatMap { try? LampPresentationDeckStore.decodeUnvalidated($0).id }
    }

    /// Mirrors an image or video published alongside the decks, written
    /// newest-wins like the decks themselves.
    /// Whether it replaced what was here.
    @discardableResult
    func mergeSyncedAsset(_ asset: LampPresentationAssetRevision) throws -> Bool {
        try LampPresentationAssetFiles.merge([asset], into: syncedStore.assetsDirectoryURL)
    }

    /// Removes the mirrored images and videos no synced deck wants here:
    /// those none references, and videos and clips this device wasn't asked
    /// to download. They carry no deletion ledger, so reachability is what
    /// keeps this directory from growing forever — and because decks and
    /// their images arrive in the same pull, an image is only unreferenced
    /// once no deck wants it.
    func pruneSyncedAssets() throws {
        let fileManager = FileManager.default
        // Nothing to prune, and no reason to read every deck to learn so.
        guard fileManager.fileExists(atPath: syncedStore.assetsDirectoryURL.path) else { return }
        // Every deck read before anything goes: a damaged deck is not
        // evidence that its files are unused, so a failed read keeps them.
        var decks: [LampPresentationDeck] = []
        if fileManager.fileExists(atPath: syncedStore.decksDirectoryURL.path) {
            let files = try fileManager.contentsOfDirectory(
                at: syncedStore.decksDirectoryURL,
                includingPropertiesForKeys: [.isRegularFileKey, .isSymbolicLinkKey],
                options: [.skipsHiddenFiles]
            ).filter { $0.pathExtension.lowercased() == LampPresentationDeckPortableLayout.deckExtension }
            for file in files {
                let values = try file.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey])
                guard values.isRegularFile == true, values.isSymbolicLink != true else { continue }
                decks.append(try LampPresentationDeckStore.decode(Data(contentsOf: file)))
            }
        }
        try LampPresentationAssetFiles.prune(
            in: syncedStore.assetsDirectoryURL, referencedNames: wantedSyncedAssets(of: decks)
        )
    }

    /// How many files the synced decks' asset folder holds.
    func syncedAssetCount() -> Int {
        (try? FileManager.default.contentsOfDirectory(atPath: syncedStore.assetsDirectoryURL.path).count) ?? 0
    }

    // MARK: - Large files

    /// Whether every synced deck's videos and clips come down to this device.
    /// Off by default: they can run to hundreds of megabytes, and a slide
    /// without its video shows the picture's still.
    static let downloadsLargeFilesKey = "presentations.downloadsLargeFiles"
    /// The decks whose videos and clips come down although the setting above
    /// is off.
    static let decksDownloadingLargeKey = "presentations.decksDownloadingLarge"

    var downloadsLargeFiles: Bool {
        defaults.bool(forKey: Self.downloadsLargeFilesKey)
    }

    var decksDownloadingLarge: Set<String> {
        Set(defaults.stringArray(forKey: Self.decksDownloadingLargeKey) ?? [])
    }

    /// Whether `deckID`'s videos and clips come down, by the setting or the deck.
    func downloadsLargeFiles(forDeck deckID: String) -> Bool {
        downloadsLargeFiles || decksDownloadingLarge.contains(deckID)
    }

    func setDownloadsLargeFiles(_ downloads: Bool, forDeck deckID: String) {
        var ids = decksDownloadingLarge
        if downloads { ids.insert(deckID) } else { ids.remove(deckID) }
        defaults.set(ids.sorted(), forKey: Self.decksDownloadingLargeKey)
    }

    /// The asset files this device holds for `decks`.
    func wantedSyncedAssets(of decks: [LampPresentationDeck]) -> Set<String> {
        LampPresentationLargeAssets.wanted(
            decks: decks,
            downloadsLarge: downloadsLargeFiles,
            decksDownloadingLarge: decksDownloadingLarge
        )
    }

    /// The videos and clips `deck` names that this device holds, with their
    /// sizes; a deck opened from a file keeps its own and lists none.
    func heldLargeFiles(of entry: PresentationDeckEntry) -> [(name: String, bytes: Int64)] {
        guard entry.origin == .synced else { return [] }
        return LampPresentationLargeAssets.held(by: entry.deck, in: syncedStore.assetsDirectoryURL)
    }

    /// Stops downloading `deckID`'s videos and clips and deletes this
    /// device's copies, short of those another deck still wants. Nothing
    /// synced is touched: the next device to want them still finds them.
    func removeDownloadedLargeFiles(forDeck deckID: String) throws {
        setDownloadsLargeFiles(false, forDeck: deckID)
        try PresentationDeckSync.pruneAfterDownloadChange(self)
        Task { @MainActor in
            NotificationCenter.default.post(name: .presentationDecksDidChange, object: nil)
        }
    }
}

extension Notification.Name {
    /// Posted after a sync pull or an import changes the deck library.
    static let presentationDecksDidChange = Notification.Name("presentationDecksDidChange")
    /// Posted after sync writes writings into the library, whatever ran it.
    static let writingsDidChange = Notification.Name("writingsDidChange")
    /// A save put back a writing deleted on another device while it was open
    /// here. `userInfo` holds its `id` and `title`.
    static let writingPutBack = Notification.Name("writingPutBack")
    /// Posted after sync changes a writing's review marks.
    static let writingReviewsDidChange = Notification.Name("writingReviewsDidChange")
    /// Posted after sync changes a writing's documents, its outline or notes.
    static let writingDocumentsDidChange = Notification.Name("writingDocumentsDidChange")
}

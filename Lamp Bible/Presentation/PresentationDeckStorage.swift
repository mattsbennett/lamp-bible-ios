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
            // Dated before it's read: a deck replaced in between then has an
            // older date here than its file, and `deleteSyncedDeck` refuses it.
            let dates = savedDates(in: store)
            for listed in (try? store.decks()) ?? [] {
                // A copy of the file made in Files holds the same ID, and
                // only the deck's own file is ever saved or deleted. So that
                // one is shown, with its date. Without it, there is no date.
                let own = (try? store.deck(id: listed.id)).flatMap { LampExactID.same($0.id, listed.id) ? $0 : nil }
                let deck = own ?? listed
                byID[deck.id] = PresentationDeckEntry(
                    deck: deck,
                    origin: origin,
                    modifiedAt: own.flatMap { dates[store.deckFileURL(for: $0.id).lastPathComponent] }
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
        files(in: store).map(\.revision)
    }

    /// The synced decks a pull weighs what arrives against: only those in
    /// their own file, the one a pull writes or removes. A copy made in Files
    /// with a later date would hold off a newer deck from the server, and a
    /// file renamed there the one that belongs in its place.
    func pulledRevisions() -> [LampPresentationDeckRevision] {
        files(in: syncedStore).filter {
            LampExactID.same($0.name, syncedStore.deckFileURL(for: $0.revision.id).lastPathComponent)
        }.map(\.revision)
    }

    private func files(
        in store: LampPresentationDeckStore
    ) -> [(name: String, revision: LampPresentationDeckRevision)] {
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
            return (url.lastPathComponent, LampPresentationDeckRevision(
                deck: deck,
                data: data,
                modifiedAt: modified ?? .distantPast
            ))
        }
    }

    // MARK: - Import

    /// Validates a `.lampdeck` document and keeps it on this device.
    ///
    /// The file may be outside the app's container — a Files pick, an AirDrop,
    /// a share sheet — so the read is security scoped. It waits for a pull or
    /// a deletion to finish with the decks, so call it off the main actor.
    @discardableResult
    func importDeck(from url: URL) throws -> LampPresentationDeck {
        let scoped = url.startAccessingSecurityScopedResource()
        defer { if scoped { url.stopAccessingSecurityScopedResource() } }

        let data = try Data(contentsOf: url)
        let deck = try LampPresentationDeckStore.decode(data)
        try PresentationDeckSync.withDecksToItself { _ = try importedStore.save(deck) }
        return deck
    }

    func removeImportedDeck(id: String) throws {
        try PresentationDeckSync.withDecksToItself { try importedStore.delete(id: id) }
    }

    // MARK: - Sync

    /// Writes what a pull decided, stamping each deck with the modification
    /// date it was published with so the next pull compares like with like.
    ///
    /// The published bytes are stored verbatim rather than re-encoded: when two
    /// copies share a modification time the merge decision falls back to
    /// comparing bytes, and re-encoding could make an identical deck look
    /// different.
    ///
    /// Whether it wrote or removed anything. A file is removed only when it
    /// says it is the deck deleted. One that can't be read stays, unlisted,
    /// until the server sends a copy to write over it.
    @discardableResult
    func applySyncPlan(_ plan: LampPresentationDeckPortablePull.Plan) throws -> Bool {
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
        var changed = !plan.decksToSave.isEmpty
        for id in plan.deckIDsToDelete {
            // Several IDs can share a filename, so the file may hold another
            // deck, one just saved over it even.
            let url = syncedStore.deckFileURL(for: id)
            guard LampExactID.same(deckID(at: url), id) else { continue }
            try fileManager.removeItem(at: url)
            changed = true
        }
        return changed
    }

    // MARK: - Deleting a synced deck

    /// How a deletion that wasn't refused ended.
    enum SyncedDeletion: Equatable, Sendable {
        case done
        /// Recorded, so it's sent, but the deck's file couldn't be removed.
        /// `finishDeletions` removes it, and what goes with it, later.
        case removalPending
        /// The deck went, and a copy opened on this device couldn't be read
        /// or removed, for the reason given.
        case openedCopyStays(String)
    }

    /// Deletes a synced deck, and any copy of it opened on this device by `now`.
    /// `shown` is the date the person saw it saved (`modifiedAt` of its
    /// entry): a copy saved at any other time isn't the one they chose.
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
        id: String, savedAt shown: Date?, source: String?, at now: Date = Date(),
        evicting: (Set<String>) -> Void = PresentationDeckSync.evictICloudCopies
    ) throws -> SyncedDeletion {
        guard LampPresentationDeckSync.mirrorCanDelete(id) else {
            throw LampPresentationDeckSync.MirrorDeletionRefusal.unsupportedID
        }
        let (ended, videos) = try PresentationDeckSync.withDecksToItself { () throws -> (SyncedDeletion, Set<String>) in
            let url = syncedStore.deckFileURL(for: id), saved = try savedDate(of: url)
            if saved != nil, saved != shown { throw DeckDeletionStopped.deckChanged }
            let before = revisions(in: syncedStore).map(\.deck)
            if let source {
                do {
                    // False says the deck had already gone, and what was kept
                    // for it goes all the same.
                    try LampPresentationDeckSync.deleteDeck(id, in: syncedStore.rootURL, mirroring: source, at: now)
                } catch where !(error is LampPresentationDeckSync.MirrorDeletionRefusal) && isRecorded(id, mirroring: source) {
                    return (.removalPending, [])
                }
            } else if saved != nil {
                guard LampExactID.same(deckID(at: url), id) else {
                    throw LampPresentationDeckSync.MirrorDeletionRefusal.unconfirmedFile
                }
                try FileManager.default.removeItem(at: url)
            }
            let ended: SyncedDeletion
            do { try clearAfterDeleting(id, at: now); ended = .done } catch { ended = .openedCopyStays(error.localizedDescription) }
            let videos = LampPresentationLargeAssets.largeNames(in: before.filter { LampExactID.same($0.id, id) })
            guard !videos.isEmpty else { return (ended, []) }
            return (ended, videos.subtracting(wantedSyncedAssets(of: revisions(in: syncedStore).map(\.deck))))
        }
        guard ended != .removalPending else { return ended }
        if !videos.isEmpty { evicting(videos) }
        // Files a failed prune leaves are pruned by the next pull.
        try? PresentationDeckSync.pruneAfterDownloadChange(self)
        tellViews()
        return ended
    }

    /// Whether a deletion kept for `source` covers the copy stored here, so
    /// `finishDeletions` will remove it.
    private func isRecorded(_ id: String, mirroring source: String) -> Bool {
        guard let deletions = try? LampPresentationDeckSync.deletions(in: syncedStore.rootURL, mirroring: source),
              let saved = try? savedDate(of: syncedStore.deckFileURL(for: id)) else { return false }
        return deletions.deletes(id, modifiedAt: saved)
    }

    /// Removes the decks whose deletion was recorded here for `source` and
    /// stopped before the deck went, as when the app was closed between the
    /// two or the file couldn't be removed, and clears up after them and any
    /// other recorded deck that has gone. Whether anything went; what can't
    /// go yet is tried the next time. `telling` is false for a fixture, whose
    /// decks the app's views don't show.
    @discardableResult
    func finishDeletions(mirroring source: String, telling: Bool = true) -> Bool {
        let changed = PresentationDeckSync.withDecksToItself { () -> Bool in
            guard let deletions = try? LampPresentationDeckSync.deletions(in: syncedStore.rootURL, mirroring: source)
            else { return false }
            let stored = deletions.deletedAt.keys.filter { !hasGone($0) }
            // Core stops at the first file it can't remove, so what went
            // before that is read from the files.
            _ = try? LampPresentationDeckSync.finishDeletions(in: syncedStore.rootURL, mirroring: source)
            let cleared = clearAfter(deletions)
            return cleared || stored.contains(where: hasGone)
        }
        guard changed else { return false }
        // Files a failed prune leaves are pruned by the next pull.
        try? PresentationDeckSync.pruneAfterDownloadChange(self)
        if telling { tellViews() }
        return true
    }

    /// Clears what goes with every deck deleted here that is no longer
    /// stored, whatever removed it. Read from the record and the files, not
    /// from what one removal did, so a stop anywhere is made good later. A
    /// copy opened after the deletion stays. Whether anything was cleared.
    func clearAfter(_ deletions: LampPresentationDeckDeletionLedger) -> Bool {
        var cleared = false
        for (id, deletedAt) in deletions.deletedAt where hasGone(id) {
            if (try? clearAfterDeleting(id, at: deletedAt)) == true { cleared = true }
        }
        return cleared
    }

    private func hasGone(_ id: String) -> Bool {
        do { return try savedDate(of: syncedStore.deckFileURL(for: id)) == nil } catch { return false }
    }

    private func tellViews() {
        Task { @MainActor in
            NotificationCenter.default.post(name: .presentationDecksDidChange, object: nil)
        }
    }

    /// What goes with a deleted deck: the choice to download its videos, and
    /// a copy opened here by then, which would otherwise take its place in
    /// the list. Whether there was either. Throws where the copy stays.
    @discardableResult
    private func clearAfterDeleting(_ id: String, at deletedAt: Date) throws -> Bool {
        let hadChoice = decksDownloadingLarge.contains(id)
        if hadChoice { setDownloadsLargeFiles(false, forDeck: id) }
        let url = importedStore.deckFileURL(for: id)
        guard let saved = try savedDate(of: url), saved <= deletedAt else { return hadChoice }
        guard let held = deckID(at: url) else { throw UnreadableCopy() }
        guard LampExactID.same(held, id) else { return hadChoice }
        try FileManager.default.removeItem(at: url)
        return true
    }

    private struct UnreadableCopy: LocalizedError {
        var errorDescription: String? { "Lamp couldn’t read that copy." }
    }

    /// When each deck file in `store` was saved, by filename.
    private func savedDates(in store: LampPresentationDeckStore) -> [String: Date] {
        let names = (try? FileManager.default.contentsOfDirectory(atPath: store.decksDirectoryURL.path)) ?? []
        return names.reduce(into: [:]) { dates, name in
            dates[name] = try? savedDate(of: store.decksDirectoryURL.appendingPathComponent(name))
        }
    }

    /// When the file was saved, or nil where there is none.
    private func savedDate(of url: URL) throws -> Date? {
        do {
            return try FileManager.default.attributesOfItem(atPath: url.path)[.modificationDate] as? Date ?? .distantFuture
        } catch let error as CocoaError where error.code == .fileReadNoSuchFile || error.code == .fileNoSuchFile {
            return nil
        }
    }

    /// The deck a file says it is, or nil where that can't be read. Read
    /// apart from the slides, as core does, so a later version's is known.
    private func deckID(at url: URL) -> String? {
        struct Header: Decodable { let id: String }
        guard (try? url.resourceValues(forKeys: [.isRegularFileKey]))?.isRegularFile == true,
              let data = try? Data(contentsOf: url) else { return nil }
        return (try? JSONDecoder().decode(Header.self, from: data))?.id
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

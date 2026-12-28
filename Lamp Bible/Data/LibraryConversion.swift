import Foundation
import GRDB
import LampCore
import LampModuleKit
import os

/// Only a file still matching our staging note can be pruned. Only usermodules.db
/// decides which store owns a kind, including on the first launch after a kill.
///
/// Final conversion can rebuild against a different revision, keeping the
/// agreement so core can decide the change. An undated rebuild is never
/// a new local choice.
///
/// Only staging a module can make a later start wait for the next run.
/// A started module is staged or named in a diagnostic. A fully staged kind
/// always gets to finish its claim, subject to cancellation.
struct LibraryConversion {
    // XCTest launches the app against its shared stores. Only fixtures should convert there.
    static func productionKinds(in environment: [String: String]) -> [ModuleType] {
        environment["XCTestConfigurationFilePath"] == nil
            ? [.quiz, .plan, .dictionary, .book, .commentary, .translation, .highlights, .notes, .devotional] : []
    }

    /// The order kinds are moved in.
    static let order = productionKinds(in: [:])
    static let enabledKinds = productionKinds(in: ProcessInfo.processInfo.environment)
    static let live = LibraryConversion(
        database: .shared, phone: .shared,
        support: FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0],
        exceptionDefaults: .standard, isSyncOff: liveSyncOff { UserDatabase.shared.getSyncSettings() }
    )

    /// Where the staging note is. A fixture's is beside its store.
    static func support(for database: ModuleDatabase) -> URL {
        database.isAppDatabase ? live.support : database.documentsURL.appendingPathComponent("Support")
    }

    static func liveSyncOff(_ settings: @escaping () -> SyncSettings?) -> () -> Bool {
        { (settings() ?? .default).backend == .none }
    }

    @MainActor static let launchTask = Task {
        guard !enabledKinds.isEmpty else { return }
        await PhoneLibrary.launchTask.value
        // The old store may be removed below, and its upkeep may be running.
        await SearchIndexMaintenance.waitUntilFinished()
        @MainActor func schedule() {
            if let storage = libraryEndpoint(for: ModuleSyncManager.shared.getStorage()) {
                LibrarySyncPass.schedule(on: storage, after: 0)
            }
        }
        await live.runAtLaunch(manager: .shared, schedule: schedule)
        LibraryRecordsMove.schedule()
        await ClaimedPassTally.atLaunch(live.database)
        await OldStoreRemoval(database: live.database, defaults: .standard).atLaunch(manager: .shared, schedule: schedule)
    }

    // Older editors copied the bundle into Documents for file access.
    // A folder created at that path after migration belongs to the user.
    private func removeOldEditorCache() {
        let files = FileManager.default
        let marker = support.appendingPathComponent(".removed-tiptap-cache")
        guard !files.fileExists(atPath: marker.path) else { return }
        let cache = database.documentsURL.appendingPathComponent("TipTapEditorCache")
        do {
            if files.fileExists(atPath: cache.path), try cache.resourceValues(forKeys: [.isDirectoryKey]).isDirectory == true {
                try files.removeItem(at: cache)
            }
            try files.createDirectory(at: support, withIntermediateDirectories: true)
            try Data().write(to: marker, options: .atomic)
        } catch {
            logDeferred(.init(publicText: "Editor cache cleanup deferred"))
        }
    }

    /// What needn't hold the app up once `LibraryLaunchGate` has let it open.
    /// A device that moved long ago needs these at every launch too.
    @MainActor func runAtLaunch(manager: ModuleSyncManager, schedule: () -> Void) async {
        do {
            try await LibrarySyncPass.withPassGate(manager, waiting: true, schedule: schedule) {
                let off = await Task.detached {
                    removeOldEditorCache()
                    // One from before the move removed its own.
                    if database.isSyncClaimed { removeStagingNote() }
                    return isSyncOff()
                }.value
                // Those of a pass cut short, with sync off since or not.
                if let exceptionDefaults {
                    _ = try await StandInHolds(database: database, defaults: exceptionDefaults).settleUp()
                }
                if off { await adoptInstalled() }
            }
        } catch {
            logDeferred(.init(publicText: "Launch adoption deferred: \(PhoneLibrary.errorCase(error))"))
        }
    }

    @discardableResult
    @MainActor func finishMove(manager: ModuleSyncManager, checks: SyncCoordinator, source: String?) async -> Pause? {
        guard !database.isSyncClaimed, database.claimedKinds.isSuperset(of: ModuleType.allCases) else { return nil }
        do { try await restorePublication() }
        catch { return .failure(error) }
        // Nothing reads it once every kind is claimed, and it holds names.
        await Task.detached { removeStagingNote() }.value
        return await LibraryRecordsMove.run(manager: manager, source: source, checks: checks)
    }

    /// With sync on the pass does this.
    @concurrent private func adoptInstalled() async {
        if database.isClaimed(.devotional) {
            do { try await database.adoptInstalledWriting() }
            catch {
                logDeferred(.init(publicText: "Writing adoption deferred: \(PhoneLibrary.errorCase(error))"))
            }
        }
        if database.isClaimed(.notes) {
            do { try await database.adoptInstalledNotes() }
            catch {
                logDeferred(.init(publicText: "Notes adoption deferred: \(PhoneLibrary.errorCase(error))"))
            }
        }
    }

    /// The pass gate serializes conversions. A hand import or removal can
    /// already be in flight when that gate is taken, including across awaits.
    final class Gate: Sendable {
        private struct Key: Hashable {
            let kind: ModuleType
            let endpoint: String?
        }

        enum Attempt { case listing, revision, fetch, device, collision, other }

        private struct Rest {
            let until: ContinuousClock.Instant
            let pause: Pause
            let failedStarts: Int
            var failedListings: Int
            var interruption: Attempt?

            func secondsLeft(at now: ContinuousClock.Instant) -> Int64 {
                let left = now.duration(to: until).components
                return left.seconds + (left.attoseconds > 0 ? 1 : 0)
            }
        }

        private struct State {
            var advances = 0
            var converting: ModuleType?
            var background = false
            var interrupted = false
            var rests: [Key: Rest] = [:]
            var edits: [ModuleType: Int] = [:]
        }
        private let state = OSAllocatedUnfairLock(initialState: State())

        func setBackground(_ background: Bool) {
            state.withLock {
                $0.background = background
                if background { $0.interrupted = true }
            }
        }

        var inBackground: Bool { state.withLock { $0.background } }

        // A later request in the same kind gets a fresh deadline.
        func beginRequest() { state.withLock { $0.interrupted = $0.background } }

        func beginEdit(_ kind: ModuleType) throws {
            try state.withLock {
                guard $0.converting != kind else { throw SyncError.alreadyRunning }
                $0.edits[kind, default: 0] += 1
            }
        }

        func endEdit(_ kind: ModuleType) {
            state.withLock { $0.edits[kind, default: 0] -= 1 }
        }

        @discardableResult
        func begin(
            _ kind: ModuleType, endpoint: String? = nil, at now: ContinuousClock.Instant = .now
        ) throws -> (seconds: Int64, pause: Pause)? {
            try state.withLock {
                guard $0.converting == nil, $0.edits[kind, default: 0] == 0 else { throw SyncError.alreadyRunning }
                $0.converting = kind
                guard let rest = $0.rests[Key(kind: kind, endpoint: endpoint)], rest.until > now else { return nil }
                return (rest.secondsLeft(at: now), rest.pause)
            }
        }

        // Expiry allows another attempt. Only a durable stage breaks the start failure streak.
        func staged(_ kind: ModuleType, endpoint: String?) {
            state.withLock {
                $0.advances &+= 1
                $0.rests[Key(kind: kind, endpoint: endpoint)] = nil
            }
        }

        func progress(at endpoint: String?, excluding claimed: Set<ModuleType>) -> (advances: Int, earliest: ContinuousClock.Instant?) {
            state.withLock { state in
                let rests = state.rests.filter { $0.key.endpoint == endpoint && !claimed.contains($0.key.kind) }
                return (state.advances, rests.values.map(\.until).min())
            }
        }

        func succeeded(_ attempt: Attempt, kind: ModuleType, endpoint: String?) {
            let key = Key(kind: kind, endpoint: endpoint)
            state.withLock {
                if attempt == .listing { $0.rests[key]?.failedListings = 0 }
                // A fresh listing also precedes every retry of an interrupted fetch.
                if $0.rests[key]?.interruption == attempt { $0.rests[key]?.interruption = nil }
            }
        }

        func clearRests() { state.withLock { $0.rests.removeAll() } }

        func failed(
            _ kind: ModuleType, endpoint: String?, from start: ContinuousClock.Instant? = nil,
            to now: ContinuousClock.Instant, attempt: Attempt = .other, pause: Pause = .failed
        ) throws -> Int64 {
            try state.withLock {
                try Task.checkCancellation()
                let key = Key(kind: kind, endpoint: endpoint)
                let starts = $0.rests[key]?.failedStarts ?? 0
                let listings = $0.rests[key]?.failedListings ?? 0
                // Suspension can break a connection as well as expire its deadline.
                // Neither that nor a concurrent edit should grow the failure count.
                let listing = attempt == .listing
                let interrupted = $0.interrupted && (listing || attempt == .revision || attempt == .fetch)
                if interrupted || attempt == .collision {
                    let delay = interrupted && $0.rests[key]?.interruption == nil ? 0 : 60
                    $0.rests[key] = Rest(until: now + .seconds(delay), pause: pause,
                                         failedStarts: starts, failedListings: listings,
                                         interruption: interrupted ? attempt : nil)
                    if delay == 0 { throw CancellationError() }
                    return Int64(delay)
                }
                let previous = listing ? listings : starts
                let cap = Duration.seconds(3600)
                let costly = attempt == .device || (attempt == .fetch && pause == .timeout)
                let first = Duration.seconds(costly ? 300 : 60)
                // A planning blocker has no timed request. Skip at least the next poll.
                var delay = first
                if let start, attempt != .device { delay = min(first, start.duration(to: now) * 10) }
                // Even a one-attosecond attempt reaches the cap within 72 doublings.
                for _ in 0..<previous where delay > .zero && delay < cap {
                    delay = min(cap, delay * 2)
                }
                let rest = Rest(until: now + delay, pause: pause, failedStarts: listing ? starts : min(starts + 1, 72),
                                failedListings: listing ? min(listings + 1, 72) : listings)
                $0.rests[key] = rest
                return rest.secondsLeft(at: now)
            }
        }

        func end() { state.withLock { $0.converting = nil } }
    }

    enum Step: Equatable {
        case preflight, installed(String), staged(String), pruned, checked, beforeFlip, beforeCommit, committed, notified
        case exported, backedUp, joined, personalStaged
        case placingMedia([String]), beforeInstall(String), beforeRecordingIdentity(String)
        case replacing(String), keptFile(String), discardedFile(String), erasedRows, differed, keptKind, storeAside, listed, listingAgain
    }

    enum Failure: Error {
        case blocked, changed, identity, incomplete, counts, expired, unsupported, laterStart, waitingForRevision, missingOnRead
        case replaced
    }

    enum ClaimChange: String, Error {
        case settlement, modules, ledger, conflicts, userData, library, record, sync
    }

    struct Server {
        let source: String
        let storage: any LampSyncRemoteStore
        let manifest: LampSyncLibraryManifest
    }

    private enum Method: String, Codable { case fetched, rebuilt }

    private struct Entry: Codable {
        let id: String
        let path: String
        let endpoint: String?
        let recorded: Bool
        let revision: String?
        var method: Method
        var rebuiltWithRecord: Bool?
        let fingerprint: String
        var digest: String
        // Only while staging, and only for the same usermodules.db file.
        var stagedIn: LampFileIdentity?

        /// Whether this phone and the server still agree on what they did then.
        func isAgreed(endpoint: String?, recorded: Bool, revision: String?) -> Bool {
            self.endpoint == endpoint && self.recorded == recorded && LampExactID.same(self.revision, revision)
        }
    }

    private enum Refusal: String, Error { case editableBook, identity, ownership, invalidDatabase, invalidMedia }

    // A refusal never grants permission to reuse or prune an installed file.
    private struct Refused: Codable {
        let id: String
        let path: String
        let endpoint: String?
        let recorded: Bool
        let revision: String?
        // Bump when a change to these checks could allow previously refused bytes.
        static let currentVersion = 1
        let checkVersion: Int?
        let reason: String

        func matches(_ id: String, path: String, record: LampSyncFileRecords.Record?) -> Bool {
            LampExactID.same(self.path, path) && LampExactID.same(self.id, id) &&
            recorded == (record != nil) && LampExactID.same(revision, record?.installedRevision)
        }
    }

    private struct Publication: Codable {
        let kind: ModuleType
        let owner: LampFileIdentity
        let data: Data
    }

    /// What was in a picture's place in the library, copied to Set Aside
    /// before it left. Settings lists it at the claim, and until then only the
    /// note knows of it.
    private struct Aside: Codable {
        let name: String
        let folder: String
        var personal: Bool?
    }

    /// A file about to be put in the library under this ID, written once the
    /// place was seen to have nothing in it or only this conversion's. So
    /// whatever a kill leaves there is this conversion's too.
    private struct Placing: Codable {
        let id: String
        let store: LampFileIdentity
    }

    /// The whole old store on its way to Set Aside, for Settings to list it
    /// even if the app stops in between.
    private struct StoreAside: Codable {
        let kinds: [ModuleType]
        let owner: LampFileIdentity
    }

    private struct Note: Codable {
        var entries: [String: [Entry]] = [:]
        var personal: [String: PersonalStage]?
        var refused: [String: [Refused]]?
        var exports: [String: [Export]]?
        var publication: Publication?
        var asides: [String: [Aside]]?
        var placing: [String: [Placing]]?
        var storeAside: StoreAside?

        mutating func refuse(
            _ reason: Refusal, kind: ModuleType, id: String, path: String, endpoint: String?, recorded: Bool, revision: String?
        ) {
            if refused == nil { refused = [:] }
            refused?[kind.rawValue]?.removeAll { $0.endpoint == endpoint && LampExactID.same($0.id, id) }
            refused?[kind.rawValue, default: []].append(Refused(
                id: id, path: path, endpoint: endpoint, recorded: recorded,
                revision: revision, checkVersion: Refused.currentVersion, reason: reason.rawValue
            ))
        }

        mutating func replace(_ entry: Entry, kind: ModuleType) {
            refused?[kind.rawValue]?.removeAll { $0.endpoint == entry.endpoint && LampExactID.same($0.id, entry.id) }
            entries[kind.rawValue]?.removeAll { LampExactID.same($0.id, entry.id) }
            entries[kind.rawValue, default: []].append(entry)
            placing?[kind.rawValue]?.removeAll { LampExactID.same($0.id, entry.id) }
        }

        mutating func keep(_ aside: Aside, kind: ModuleType) {
            if asides == nil { asides = [:] }
            guard asides?[kind.rawValue]?.contains(where: { $0.folder == aside.folder }) != true else { return }
            asides?[kind.rawValue, default: []].append(aside)
        }

        /// Once claimed, the kind's list is in Settings.
        mutating func finish(_ kind: ModuleType) {
            refused?[kind.rawValue] = nil
            asides?[kind.rawValue] = nil
            placing?[kind.rawValue] = nil
        }
    }

    let database: ModuleDatabase
    /// What isn't claimed yet is still in its file.
    private var storeURL: URL {
        get throws {
            guard let url = database.storeURL else { throw Failure.unsupported }
            return url
        }
    }
    let phone: PhoneLibrary
    let support: URL
    var kinds = enabledKinds
    var exceptionDefaults: UserDefaults?
    var offlineSource: String?
    var isSyncOff: () -> Bool = { true }
    var readNote: (URL) throws -> Data = { try Data(contentsOf: $0, options: .mappedIfSafe) }
    var fileDigest: (URL) throws -> String = { try LampSyncContentRevision.digest(forFileAt: $0) }
    var requireFreeSpace: ((Int64, URL) throws -> Void)? = nil
    var logMedia: (LibraryConversionPreflight.LogLine) -> Void = { $0.write() }
    var availableBytes: (URL) -> Int64? = LibraryConversionPreflight.capacity(at:)
    var logBlocker: (LibraryConversionPreflight.LogLine) -> Void = { $0.write() }
    var logProgress: (LibraryConversionPreflight.LogLine) -> Void = { $0.write() }
    var logDeferred: (LibraryConversionPreflight.LogLine) -> Void = { $0.write(level: .error) }
    var fingerprint: (ModuleType, String, Database) throws -> String = ConversionInventory.fingerprint
    var onRebuildCheck: @Sendable () -> Void = {}
    var afterPersonalSnapshot: () throws -> Void = {}
    var copyBackup: (URL, URL) throws -> Void = { try FileManager.default.copyItem(at: $0, to: $1) }
    var hook: (Step) throws -> Void = { _ in }
    var clock: @Sendable () -> ContinuousClock.Instant = { .now }
    var sleepUntil: @Sendable (ContinuousClock.Instant) async throws -> Void = { try await Task.sleep(until: $0) }

    private var library: LampLibrary { phone.conversionLibrary }
    var noteURL: URL { support.appendingPathComponent(".lamp-conversion-staging.json") }

    private func load() throws -> Note {
        let data: Data
        do { data = try readNote(noteURL) }
        catch CocoaError.fileReadNoSuchFile { return Note() }
        do { return try JSONDecoder().decode(Note.self, from: data) }
        catch is DecodingError {
            // It will never read better, and waiting for it would end the
            // move. Without it nothing in the library counts as staged, so
            // what is there is adopted or set aside, never erased.
            try keepDamagedNote()
            return Note()
        }
    }

    /// The names it is kept under, beside the one it had.
    static let damagedNotePrefix = ".lamp-conversion-staging damaged "

    private func keepDamagedNote() throws {
        let kept = support.appendingPathComponent(Self.damagedNotePrefix + UUID().uuidString + ".json")
        try FileManager.default.moveItem(at: noteURL, to: kept)
        logDeferred(.init(publicText: "Library conversion set a damaged staging note aside"))
    }

    private func removeStagingNote() {
        do { try FileManager.default.removeItem(at: noteURL) }
        catch CocoaError.fileNoSuchFile {} catch {
            logDeferred(.init(publicText: "Staging note kept: \(PhoneLibrary.errorCase(error))"))
        }
    }

    /// A wipe's part. `remove` takes each file and says what stayed.
    @concurrent func eraseNotes(_ remove: (URL) throws -> Void) async throws {
        // First what is still to be listed, or a later run would bring back
        // what the wipe takes off the list.
        try await restorePublication()
        if database.isSyncClaimed || database.claimedKinds.isSuperset(of: ModuleType.allCases) {
            if try PathKind(at: noteURL) != .nothing { try? remove(noteURL) }
        } else if try PathKind(at: noteURL) != .nothing {
            // A wipe leaves installed modules, and this still says which of
            // them the move put in the library.
            var note = try load()
            for kind in PersonalConversionPreflight.kinds {
                note.entries[kind.rawValue] = nil
                note.personal?[kind.rawValue] = nil
                note.refused?[kind.rawValue] = nil
                note.exports?[kind.rawValue] = nil
                note.finish(kind)
            }
            try save(note)
        }
        guard try PathKind(at: support) == .folder else { return }
        for file in try FileManager.default.contentsOfDirectory(at: support, includingPropertiesForKeys: nil)
        where file.lastPathComponent.hasPrefix(Self.damagedNotePrefix) { try? remove(file) }
    }

    private func save(_ note: Note) throws {
        try FileManager.default.createDirectory(at: support, withIntermediateDirectories: true)
        try JSONEncoder().encode(note).write(to: noteURL, options: .atomic)
    }

    func endpoint(_ source: String) -> String {
        LibrarySyncPass.digest(Data(source.utf8))
    }

    /// A replacement usermodules.db has lost the claims as well as its rows.
    /// Recover the claims before staging anything: with nothing of a kind in
    /// the old store, what the library has of it is the only copy.
    ///
    /// `orEmpty` also claims those that neither has anything of, which have
    /// nothing to move or to compare.
    @concurrent func recoverClaims(source: String?, orEmpty: Bool = false) async throws {
        // A claim here writes its list over the last one's.
        try await restorePublication()
        var installed: [LampInstalledModuleFile]?
        for kind in kinds where !database.isClaimed(kind) {
            // One being imported or removed by hand is left for later.
            do { try database.conversionGate.begin(kind) } catch { continue }
            defer { database.conversionGate.end() }
            guard try database.read({ try ConversionInventory.isEmpty(kind, in: $0) }) else { continue }
            if installed == nil {
                try hook(.listed)
                installed = try await installedFiles(phone.library)
            }
            _ = try await recoverClaim(kind, source: source, installed: installed, orEmpty: orEmpty)
        }
    }

    /// What the library has, as every decision here takes it to be. Core
    /// leaves out a module it can't read, without a word, and a claim made
    /// then would never list it: so if there is an archive of none of them,
    /// this looks once more. One that can't be read twice is taken as damaged,
    /// and stops nothing.
    private func installedFiles(_ library: LampLibrary) async throws -> [LampInstalledModuleFile] {
        let first = try await library.installedModuleFiles()
        guard try !Self.unlisted(in: library.rootURL, by: first).isEmpty else { return first }
        try hook(.listingAgain)
        var files = try await library.installedModuleFiles()
        // The second time it can be another that can't be read.
        let missed = try Self.unlisted(in: library.rootURL, by: files)
        files += first.filter { missed.contains($0.fileURL.lastPathComponent) }
        let left = try Self.unlisted(in: library.rootURL, by: files)
        if !left.isEmpty {
            // Only for the log. An install or a discard cut short leaves one with no database.
            var alone = 0
            for name in left {
                let database = "Databases/" + (name as NSString).deletingPathExtension + ".sqlite"
                do { if try PathKind(at: library.rootURL.appendingPathComponent(database)) == .nothing { alone += 1 } } catch {}
            }
            logDeferred(.init(publicText: "Library conversion can't list every file: withoutDatabase=\(alone) unreadable=\(left.count - alone)"))
        }
        return files
    }

    /// The archives, by name, that are of no module in `files`. Core lists one
    /// only where its storage key puts it, so its name is that key.
    private static func unlisted(in root: URL, by files: [LampInstalledModuleFile]) throws -> Set<String> {
        let archives = try FileManager.default.contentsOfDirectory(
            at: root.appendingPathComponent("Modules"), includingPropertiesForKeys: nil, options: .skipsHiddenFiles
        ).filter { $0.pathExtension == "lamp" }
        return Set(archives.map(\.lastPathComponent)).subtracting(files.map(\.fileURL.lastPathComponent))
    }

    /// One just installed. Without it the attempt ends, and is made again.
    private func justInstalled(_ id: String, _ kind: ModuleType) async throws -> LampInstalledModuleFile {
        guard let file = file(id, kind, in: try await library.installedModuleFiles()) else { throw Failure.incomplete }
        return file
    }

    /// Claims the kind as the library has it, if the old store has nothing of
    /// it and the library has some this store didn't stage. Call it with the
    /// kind begun at the gate: a module imported meanwhile would go into the
    /// old store, where nothing looks once the kind is claimed.
    private func recoverClaim(
        _ kind: ModuleType, source: String?, installed: [LampInstalledModuleFile]? = nil, orEmpty: Bool = false
    ) async throws -> Bool {
        try Task.checkCancellation()
        let generation = database.generation
        guard try database.read({ try ConversionInventory.isEmpty(kind, in: $0) }) else { return false }
        let library = phone.library
        let store = try LampFileIdentity(regularFileAt: storeURL)
        if installed == nil { try hook(.listed) }
        let listing = if let installed { installed } else { try await installedFiles(library) }
        let files = listing.filter { $0.module.kind == kind }
        let held = try files.map { ($0.fileURL, try LampFileIdentity(regularFileAt: $0.fileURL)) }
        let personal = PersonalConversionPreflight.kinds.contains(kind)
        let userData = library.rootURL.appendingPathComponent("UserData.sqlite")
        let move = PersonalConversion(database: database, library: library)
        // Anything the note has of it is for a conversion to settle.
        func isNowhere() throws -> Bool {
            guard try orEmpty && files.isEmpty && !(personal && move.hasPersonalRows(kind)) else { return false }
            let note = try load(), key = kind.rawValue
            return note.personal?[key] == nil && note.entries[key]?.isEmpty != false && note.placing?[key]?.isEmpty != false
        }
        func holdsPersonal() throws -> Bool {
            guard try !files.isEmpty || move.hasPersonalRows(kind) else { return false }
            let pair = PersonalStage(owner: store, destination: try LampFileIdentity(regularFileAt: userData))
            return try load().personal?[kind.rawValue]?.belongs(to: pair) != true
        }
        if personal { _ = try await library.editableModules() }
        let isNew = try isNowhere()
        if !isNew {
            if personal {
                guard try holdsPersonal() else { return false }
            } else {
                let note = try load()
                guard !files.isEmpty, try !files.contains(where: { try isStaged($0, by: store, in: note) }) else { return false }
            }
        }
        // The move of the sync records needs a listing, even of nothing.
        if !files.isEmpty || phone.installedModuleFiles == nil { try await phone.load() }
        let kept = try standIns(for: files.map(\.module.id), of: kind)
        try hook(.beforeFlip)
        // `claim` lists what an earlier run set aside before the store was replaced.
        try claim(kind, staged: [], standIns: kept.map(\.standIn), source: source, generation: generation, recovering: true) { db, _ in
            guard try ConversionInventory.isEmpty(kind, in: db), try areUnchanged(kept),
                  try LampFileIdentity(regularFileAt: storeURL).place == store.place,
                  try held.allSatisfy({ try LampFileIdentity(regularFileAt: $0.0) == $0.1 }),
                  try isNew ? isNowhere() : !personal || holdsPersonal()
            else { throw Failure.changed }
            guard !isNew || source != nil || isSyncOff() else { throw ClaimChange.sync }
        }
        if try PathKind(at: noteURL) != .nothing {
            var note = try load()
            note.finish(kind)
            try save(note)
        }
        await notify(kind)
        return true
    }

    /// Whether the note says this store put the file there. Without that it
    /// may be the only copy, even under the ID of a module the store has, and
    /// is never discarded or installed over.
    private func isStaged(_ file: LampInstalledModuleFile, by store: LampFileIdentity, in note: Note) throws -> Bool {
        try isStaged(file.module.id, kind: file.module.kind, by: store, in: note)
    }

    private func isStaged(_ id: String, kind: ModuleType, by store: LampFileIdentity, in note: Note) throws -> Bool {
        if isPlacing(id, kind: kind, by: store, in: note) { return true }
        guard let entry = note.entries[kind.rawValue]?.first(where: { LampExactID.same($0.id, id) }),
              let origin = entry.stagedIn, origin.place == store.place else { return false }
        // A discard cut short can have taken the archive alone.
        let archive = places(of: id)[0]
        return try PathKind(at: archive) == .nothing || (PathKind(at: archive) == .file && fileDigest(archive) == entry.digest)
    }

    /// Whether it was about to put it there, and can't say more of the file.
    private func isPlacing(_ id: String, kind: ModuleType, by store: LampFileIdentity, in note: Note) -> Bool {
        note.placing?[kind.rawValue]?.contains { LampExactID.same($0.id, id) && $0.store.place == store.place } == true
    }

    /// A module's file on a server. An ID no file can have gives none.
    private static func path(of id: String, _ kind: ModuleType) -> String? {
        try? LampSyncFolderLayout.modulePath(kind: .init(kind), moduleID: id)
    }

    /// Where core keeps a module, archive first (`LampLibrary.storageKey`).
    private func places(of id: String) -> [URL] { Self.places(of: id, in: library.rootURL) }

    static func archive(of id: String, in root: URL) -> URL { places(of: id, in: root)[0] }

    private static func places(of id: String, in root: URL) -> [URL] {
        let key = LibrarySyncPass.digest(Data(id.utf8))
        return ["Modules/\(key).lamp", "Databases/\(key).sqlite", "Databases/\(key).sqlite-wal"].map {
            root.appendingPathComponent($0)
        }
    }

    /// Whether the library has anything where a module of this ID goes. Core
    /// lists only one it can read, and installs over whatever else is there.
    private func isOccupied(_ id: String) throws -> Bool {
        try places(of: id).contains { try PathKind(at: $0) != .nothing }
    }

    // A failure ends only its own kind's turn. Until a module is staged,
    // even a run past its budget must let the next kind try.
    private struct Budget {
        static let duration = Duration.seconds(20)
        private let until: ContinuousClock.Instant
        var staged = false

        init(now: ContinuousClock.Instant) { until = now + Self.duration }

        func start(at now: ContinuousClock.Instant) throws {
            try Task.checkCancellation()
            if staged && now >= until { throw Failure.laterStart }
        }
    }

    private final class Progress {
        typealias Line = LibraryConversionPreflight.LogLine
        var retryAfter: Int64?
        enum Phase { case preparing, revision, verifying }
        var phase = Phase.preparing

        func attempt(for error: Error) -> Gate.Attempt {
            if error is ClaimChange || (phase == .verifying && (error as? Failure) == .changed) { return .collision }
            return phase == .revision ? .revision : .other
        }

        var suffix: String { retryAfter.map { " retryAfter=\($0)" } ?? "" }

        // A listing or start may set a rest after preparation or picture
        // placement. Give all diagnostics for this kind the same retry time.
        private var messages: [(Line, (Line) -> Void)] = []

        func queue(_ line: Line, to emit: @escaping (Line) -> Void) {
            messages.append((line, emit))
        }

        func flush() {
            for (line, emit) in messages {
                emit(Line(publicText: line.publicText + suffix, moduleID: line.moduleID, path: line.path))
            }
        }

        var moduleID: String?
        var staged = 0
        var total = 0
    }

    struct Pause: Error, Equatable {
        let reason: String
        let moduleID: String?

        static let failed = Pause(reason: "failed", moduleID: nil)
        static let timeout = Pause(reason: "timeout", moduleID: nil)
        /// Something was written meanwhile. Another try can go through.
        static let changed = Pause(reason: "changed", moduleID: nil)

        static func failure(_ error: Error, moduleID: String? = nil) -> Pause {
            switch error {
            case let pause as Pause: return pause
            // The one thing that settles by neither a pass nor another try.
            case ClaimChange.settlement: return Pause(reason: LibraryConversionPreflight.Blocker.backendTransition.rawValue, moduleID: nil)
            case is ClaimChange: return .changed
            case Failure.missingOnRead: return Pause(reason: "missingOnRead", moduleID: moduleID)
            case Failure.waitingForRevision: return Pause(reason: "waitingForRevision", moduleID: moduleID)
            case Failure.expired: return .timeout
            case let url as URLError where url.code == .timedOut: return .timeout
            case LampLibraryError.insufficientSpace:
                return Pause(reason: "lowSpace", moduleID: nil)
            case let file as NSError where file.domain == NSPOSIXErrorDomain && file.code == Int(ENOSPC):
                return Pause(reason: "lowSpace", moduleID: nil)
            case let db as GRDB.DatabaseError where db.resultCode == .SQLITE_FULL:
                return Pause(reason: "lowSpace", moduleID: nil)
            case let file as CocoaError where file.code == .fileWriteOutOfSpace:
                return Pause(reason: "lowSpace", moduleID: nil)
            default: return .failed
            }
        }
    }

    /// Moves what isn't claimed yet from the phone's own rows, for a device that
    /// syncs with `source`. It asks that server nothing: the first pass after it
    /// compares the files.
    @concurrent func runWithoutServer(source: String) async throws -> Pause? {
        guard !database.isSyncClaimed else { return nil }
        var job = self
        job.offlineSource = source
        try await job.recoverClaims(source: source)
        return try await job.runAttempt(nil)
    }

    // The claim and defaults live in different stores. A kill between
    // commits leaves a journal in the staging note. Replay only against
    // that same, claimed database and before another kind reuses the note.
    @concurrent private func restorePublication() async throws {
        guard !database.isSyncClaimed, let defaults = exceptionDefaults else { return }
        var note = try load()
        guard note.publication != nil || note.storeAside != nil else { return }
        let store = try LampFileIdentity(regularFileAt: storeURL).place
        if let pending = note.publication, database.isClaimed(pending.kind), store == pending.owner.place {
            defaults.set(pending.data, forKey: LibraryExceptions.key)
        }
        // With another store in its place, that one went.
        if let aside = note.storeAside, !aside.kinds.isEmpty, store != aside.owner.place {
            var state = try LibraryExceptions.load(defaults)
            let before = state.store ?? []
            state.store = before + aside.kinds.filter { !before.contains($0) }
            try state.save(defaults)
        }
        // On disk before what it is read from goes.
        defaults.synchronize()
        note.publication = nil
        note.storeAside = nil
        try save(note)
    }

    /// For a launch with nothing left to move, where no conversion would.
    /// What can't be replayed now stays in the note for the next.
    @concurrent func replayPublication() async {
        do { try await restorePublication() } catch {
            logDeferred(.init(publicText: "Set aside list deferred: \(PhoneLibrary.errorCase(error))"))
        }
    }

    /// Puts the whole old store in Set Aside, for someone who would rather
    /// start without it than go on waiting. The next run claims every kind as
    /// the library then has it. Call it under the pass gate, as `run`.
    ///
    /// A kind half moved would look like the library's own to that run, so it
    /// is taken out again first. Content is whole files, each checked as it
    /// went in, and stays. So does all that this store didn't put there.
    @concurrent func setStoreAside() async throws {
        try await restorePublication()
        for kind in PersonalConversionPreflight.kinds where !database.isClaimed(kind) { try await takeBackStage(of: kind) }
        try Task.checkCancellation()
        var note = try load()
        note.storeAside = StoreAside(kinds: Self.order.filter { !database.isClaimed($0) && holdsRows(of: $0) },
                                     owner: try LampFileIdentity(regularFileAt: storeURL))
        try save(note)
        try database.setAsideUnconvertedStore()
        database.conversionGate.clearRests()
        try hook(.storeAside)
        try await restorePublication()
    }

    /// Whether the old store has any row of the kind. One that can't be read may.
    func holdsRows(of kind: ModuleType) -> Bool {
        (try? database.read { try Selection.everything(of: kind).hasRows(in: $0) }) ?? true
    }

    /// Whether anything of the kind is waiting for its claim, in the old store
    /// or in the library. With nothing, a claim that can't be made now is no
    /// reason to stop anyone.
    @concurrent func awaitsClaim(_ kind: ModuleType) async -> Bool {
        do {
            guard try database.read({ try ConversionInventory.isEmpty(kind, in: $0) }) else { return true }
            let library = phone.library
            // Without this file the library has never held anything.
            guard try PathKind(at: library.rootURL.appendingPathComponent("UserData.sqlite")) != .nothing else { return false }
            if try await installedFiles(library).contains(where: { $0.module.kind == kind }) { return true }
            return try PersonalConversionPreflight.kinds.contains(kind)
                && PersonalConversion(database: database, library: library).hasPersonalRows(kind)
        } catch { return true }
    }

    /// Opens the way past `kinds` for someone who would rather start without
    /// them, and only by their own tap. Each is set aside whole. Where one
    /// can't be, the old store goes as it is: that is a rename, which needs no
    /// room and reads nothing, so it is all that is left on a full disk or
    /// with rows that can't be read. Call it under the pass gate, as `run`.
    @concurrent func openWithout(source: String?) async throws {
        guard !database.isSyncClaimed else { return }
        var job = self
        job.offlineSource = source
        database.conversionGate.clearRests()
        do {
            try await job.restorePublication()
            for kind in kinds where !database.isClaimed(kind) { try await job.setKindAside(kind) }
            return
        } catch {
            try checkCancellation(error)
            logDeferred(.init(publicText: "Library conversion couldn't set a kind aside: \(PhoneLibrary.errorCase(error))"))
        }
        try await job.setStoreAside()
        // The claims went with it. What the library has is claimed again as it
        // is. A kind it has nothing of waits for the pass where that brings it.
        for kind in Self.order {
            do {
                var one = job
                one.kinds = [kind]
                try await one.recoverClaims(source: source)
                if kinds.contains(kind), !database.isClaimed(kind) { try await job.setKindAside(kind) }
            } catch {
                // The new store is empty, so the next launch can claim it.
                try checkCancellation(error)
                logDeferred(.init(publicText: "Library conversion \(kind.rawValue) not claimed: \(PhoneLibrary.errorCase(error))"))
            }
        }
    }

    @discardableResult
    @concurrent func run(_ server: Server?) async -> Pause? {
        try? await runAttempt(server)
    }

    @concurrent func runAttempt(_ server: Server?) async throws -> Pause? {
        var pause: Pause?
        var interrupted: Error?
        guard !kinds.isEmpty else { return nil }
        do { try await restorePublication() }
        catch { return .failure(error) }
        var budget = Budget(now: clock())
        for kind in kinds where !database.isClaimed(kind) {
            guard !Task.isCancelled else { return pause }
            let progress = Progress()
            func stop(_ reason: Pause, attempt: Gate.Attempt = .other) {
                if progress.retryAfter == nil, !database.isClaimed(kind) {
                    do {
                        progress.retryAfter = try database.conversionGate.failed(
                            kind, endpoint: (server?.source ?? offlineSource).map(endpoint), to: clock(),
                            attempt: attempt, pause: reason
                        )
                    } catch { interrupted = error; return }
                }
                pause = pause ?? reason
            }
            do {
                try await convert(kind, server: server, budget: &budget, progress: progress)
            } catch let problem as Pause {
                stop(problem)
            } catch Failure.blocked {
                stop(.failed)
            } catch let change as ClaimChange {
                stop(.failure(change), attempt: .collision)
                logDeferred(.init(publicText: "Library conversion \(kind.rawValue) deferred: changed \(change.rawValue)\(progress.suffix)"))
            } catch let refusal as Refusal {
                stop(Pause(reason: refusal.rawValue, moduleID: progress.moduleID))
                logBlocker(.init(publicText: "Library conversion \(kind.rawValue) blocked: \(refusal.rawValue)\(progress.suffix)",
                                 moduleID: progress.moduleID))
            } catch Failure.missingOnRead {
                stop(Pause(reason: "missingOnRead", moduleID: progress.moduleID))
                logBlocker(.init(publicText: "Library conversion \(kind.rawValue) blocked: missingOnRead\(progress.suffix)",
                                 moduleID: progress.moduleID))
            } catch Failure.waitingForRevision {
                stop(Pause(reason: "waitingForRevision", moduleID: progress.moduleID))
                logBlocker(.init(publicText: "Library conversion \(kind.rawValue) blocked: waitingForRevision\(progress.suffix)",
                                 moduleID: progress.moduleID))
            } catch Failure.laterStart where !Task.isCancelled {
                logProgress(.init(publicText: "Library conversion \(kind.rawValue) continues: staged=\(progress.staged) of \(progress.total)"))
            } catch ModuleRebuild.Failure.notRebuildable(let kind, let id, let column) {
                stop(Pause(reason: "notRebuildable", moduleID: id))
                // The source changed after preflight. Leave the whole kind unclaimed.
                logBlocker(.init(publicText: "Library conversion \(kind.rawValue) blocked: notRebuildable \(column)\(progress.suffix)",
                                 moduleID: id))
            } catch {
                if !Task.isCancelled {
                    switch error {
                    case SyncError.alreadyRunning, is CancellationError: interrupted = error
                    case let url as URLError where url.code == .cancelled: interrupted = error
                    default: stop(.failure(error), attempt: progress.attempt(for: error))
                    }
                }
                let reason = PhoneLibrary.errorCase(Task.isCancelled ? CancellationError() : error)
                logDeferred(.init(publicText: "Library conversion \(kind.rawValue) deferred: \(reason)\(progress.suffix)",
                                  moduleID: progress.moduleID))
            }
        }
        if pause == nil, let interrupted { throw interrupted }
        return pause
    }

    func makeDeadline(from start: ContinuousClock.Instant, after duration: Duration) -> Deadline {
        database.conversionGate.beginRequest()
        return Deadline(instant: start + duration, clock: clock, sleepUntil: sleepUntil)
    }

    struct Deadline: Sendable {
        let instant: ContinuousClock.Instant
        let clock: @Sendable () -> ContinuousClock.Instant
        let sleepUntil: @Sendable (ContinuousClock.Instant) async throws -> Void

        private func check() throws {
            try Task.checkCancellation()
            guard clock() < instant else { throw Failure.expired }
        }

        /// The group joins both children before the scratch folder or the gate
        /// can be released. A store that ignores cancellation therefore holds
        /// the gate until it returns, even after the deadline.
        func remote<Value: Sendable>(_ call: @escaping @Sendable () async throws -> Value) async throws -> Value {
            let value = try await withThrowingTaskGroup(of: Value.self) { group in
                group.addTask {
                    try check()
                    return try await call()
                }
                group.addTask {
                    try await sleepUntil(instant)
                    try Task.checkCancellation()
                    throw Failure.expired
                }
                defer { group.cancelAll() }
                return try await group.next()!
            }
            // A late response can beat the timer back to the group.
            try check()
            return value
        }
    }

    private func listing(
        _ kind: ModuleType, paths: [String?], server: Server, endpoint: String, progress: Progress
    ) async throws -> [LampExactID: LampSyncRemoteEntry] {
        // Core groups by Swift String. Reject any other spelling in a
        // requested group, even if the exact file is also listed.
        var expected: [String: LampExactID] = [:]
        for expectedPath in paths {
            try Task.checkCancellation()
            guard let path = expectedPath,
                  expected.updateValue(LampExactID(path), forKey: path) == nil,
                  server.manifest.entry(at: path).map({ LampExactID.same($0.path, path) }) != false
            else { throw Failure.changed }
        }
        guard !expected.isEmpty else { return [:] }
        let folder = kind.libraryFolder + "/"
        let start = clock()
        do {
            let items = try await makeDeadline(from: start, after: .seconds(60)).remote { [storage = server.storage] in
                try await storage.list(directory: folder)
            } ?? []
            var files: [LampExactID: LampSyncRemoteEntry] = [:]
            for item in items where !item.isDirectory {
                try Task.checkCancellation()
                let path = folder + item.name
                guard LampSyncFolderLayout.kind(of: path) == .module(.init(kind)),
                      let key = expected[path] else { continue }
                guard key == LampExactID(path) else { throw Failure.changed }
                files[key] = item
            }
            database.conversionGate.succeeded(.listing, kind: kind, endpoint: endpoint)
            return files
        } catch {
            try checkCancellation(error)
            let now = clock()
            progress.retryAfter = try database.conversionGate.failed(
                kind, endpoint: endpoint, from: start, to: now, attempt: .listing, pause: .failure(error)
            )
            guard case Failure.expired = error else { throw error }
            let seconds = start.duration(to: now).components.seconds
            logBlocker(.init(publicText: "Library conversion \(kind.rawValue) blocked: listTimedOut seconds=\(seconds)\(progress.suffix)"))
            throw Pause.timeout
        }
    }

    private func requireClear(_ report: LibraryConversionPreflight.Report) throws {
        if let blocker = report.blockers.first {
            let module = report.modules.first { $0.blockers.contains(blocker) }
            let reason = blocker == .notRebuildable ? module?.missingColumn.map { " \($0)" } ?? "" : ""
            logBlocker(.init(
                publicText: "Library conversion \(report.kind.rawValue) blocked: \(blocker.rawValue)\(reason)",
                moduleID: module?.id
            ))
            throw Pause(reason: blocker.rawValue, moduleID: module?.id)
        }
    }

    private func prepared(
        _ kind: ModuleType, since start: ContinuousClock.Instant, modules: Int, staged: Int?, progress: Progress
    ) {
        let seconds = start.duration(to: clock()).components.seconds
        let counts = "modules=\(modules)" + (staged.map { " staged=\($0)" } ?? "")
        progress.queue(.init(publicText: "Library conversion \(kind.rawValue) prepared: \(counts) seconds=\(seconds)"),
                       to: logProgress)
    }

    private func convert(
        _ kind: ModuleType, server: Server?, budget: inout Budget, progress: Progress
    ) async throws {
        let source = server?.source ?? offlineSource
        let key = source.map(endpoint)
        let preparing = clock()
        let remaining = try database.conversionGate.begin(kind, endpoint: key, at: preparing)
        defer { database.conversionGate.end() }
        defer { progress.flush() }
        if let remaining {
            logProgress(.init(publicText: "Library conversion \(kind.rawValue) resting: seconds=\(remaining.seconds)"))
            // A poll during a failed request's backoff must keep the problem visible.
            progress.retryAfter = remaining.seconds
            throw remaining.pause
        }
        if try await recoverClaim(kind, source: source, orEmpty: true) { return }
        if PersonalConversionPreflight.kinds.contains(kind) {
            var note: Note
            do {
                note = try load()
                try moveOldPictures(of: kind)
                try await convertPersonal(kind, server: server, note: &note, progress: progress, preparing: preparing)
            } catch {
                // Even a refusal before export can repeat a full scan every pass.
                try checkCancellation(error)
                progress.retryAfter = try database.conversionGate.failed(
                    kind, endpoint: key, from: preparing, to: clock(),
                    attempt: progress.attempt(for: error), pause: .failure(error, moduleID: progress.moduleID)
                )
                throw error
            }
            try hook(.committed)
            await notify(kind)
            // `claim` wrote its list there.
            note = try load()
            note.personal?[kind.rawValue] = nil
            note.finish(kind)
            try save(note)
            try hook(.notified)
            return
        }
        var note = try load()
        let refusals = note.refused?[kind.rawValue]?.filter {
            $0.endpoint == key && $0.checkVersion == Refused.currentVersion
        } ?? []

        var finishedPreparation = false
        defer {
            if !finishedPreparation {
                prepared(kind, since: preparing, modules: progress.total, staged: nil, progress: progress)
            }
        }

        try ModuleRebuild.clearTemporaryFiles()
        let generation = database.generation
        // With no server to fetch from, a rebuild has to do for every module.
        guard var report = try LibraryConversionPreflight.read(
            database, kind: kind, source: server?.source, availableBytes: availableBytes(storeURL), forConversion: true
        ).first else { throw Failure.unsupported }
        progress.total = report.count
        func checkRefusal(_ id: String, path: String, record: LampSyncFileRecords.Record?) throws {
            if let refused = refusals.first(where: {
                $0.matches(id, path: path, record: record)
            }), let reason = Refusal(rawValue: refused.reason) {
                progress.moduleID = id
                throw reason
            }
        }

        var exports = [Export]()
        report.modules.removeAll(where: \.leaveOut)
        let installed = try await installedFiles(library)
        // The library has one file to an ID, whatever its kind. The one there
        // stays, and this module is saved in Set Aside.
        let taken = Set(installed.filter { $0.module.kind != kind }.map { LampExactID($0.module.id) })
        for index in report.modules.indices
        where !report.modules[index].needsRawCopy && taken.contains(LampExactID(report.modules[index].id)) {
            report.modules[index].blockers.append(.idCollision)
        }
        let store = try LampFileIdentity(regularFileAt: storeURL)
        if server == nil, report.modules.contains(where: \.cannotBeRebuilt) {
            // An earlier build may have fetched one whole before it was cut
            // short, and that is all there is of a module whose rows can't make one.
            let records = try source.map { try database.libraryRecords(source: $0) }
            for index in report.modules.indices where report.modules[index].cannotBeRebuilt {
                let module = report.modules[index]
                guard let path = module.path, let file = file(module.id, kind, in: installed) else { continue }
                let record = source.flatMap { records?.record(path, in: $0) }
                guard let entry = note.entries[kind.rawValue]?.first(where: {
                    $0.method == .fetched && LampExactID.same($0.id, module.id) && LampExactID.same($0.path, path)
                        && $0.isAgreed(endpoint: key, recorded: record != nil, revision: recordedRevision(record))
                }), try isStaged(file, by: store, in: note), try fileDigest(file.fileURL) == entry.digest,
                      try database.read({ try fingerprint(kind, module.id, $0) }) == entry.fingerprint else { continue }
                report.modules[index].blockers = []
            }
        }
        var eligibleReport = report
        eligibleReport.modules.removeAll(where: \.needsRawCopy)
        try requireClear(eligibleReport)
        let eligible = report.modules.filter { !$0.needsRawCopy }
        let ids = Set(eligible.map { LampExactID($0.id) })
        guard ids.count == eligible.count else { throw Failure.changed }

        var extraIdentities: [LampExactID: LampFileIdentity] = [:]
        var extras: [LampInstalledModuleFile] = []
        // What the library keeps in a module's place. A reset or set-aside can
        // leave the only copy there, even if the staging note survived it too.
        var inPlace = Set<LampExactID>()
        func takeOut(_ extra: LampInstalledModuleFile) throws {
            try Task.checkCancellation()
            let id = LampExactID(extra.module.id)
            guard try isStaged(extra, by: store, in: note) else { inPlace.insert(id); return }
            extraIdentities[id] = try LampFileIdentity(regularFileAt: extra.fileURL)
            extras.append(extra)
        }
        func keepsItsPlace(_ id: String) throws -> Bool {
            guard try isOccupied(id), try !isStaged(id, kind: kind, by: store, in: note) else { return false }
            inPlace.insert(LampExactID(id))
            return true
        }
        let reported = Set(report.modules.map { LampExactID($0.id) })
        for file in installed where file.module.kind == kind && !reported.contains(LampExactID(file.module.id)) {
            try takeOut(file)
        }

        // Only a locally eligible kind needs a fresh listing.
        var listing: [LampExactID: LampSyncRemoteEntry] = [:]
        if let server, let key {
            listing = try await self.listing(kind, paths: eligible.map(\.path), server: server,
                                             endpoint: key, progress: progress)
        }
        // A record may have appeared while the folder was being listed.
        let records = try source.map { try database.libraryRecords(source: $0) }
        func raw(_ id: String, path: String?, editableBook: Bool = false) throws {
            exports.append(try export(Selection(kind: kind, id: id), path: path, server: server,
                                      records: records, editableBook: editableBook, note: &note))
        }
        /// One whose rows can't make a file here. Nothing says that a server's
        /// file wouldn't do, so its path isn't withheld and a pass can bring it.
        func rawWithoutRebuild(_ id: String, path: String?) throws {
            guard server == nil, let path else { return try raw(id, path: path) }
            let isKnown = try source != nil && database.read {
                try SyncFileRecord.filter(Column("path") == path).filter(sql: SyncFileRecord.vouches).fetchCount($0) > 0
            }
            exports.append(try export(Selection(kind: kind, id: id), path: nil, server: nil,
                                      records: records, returns: isKnown, note: &note))
        }
        var plans: [(id: String, path: String, revision: String?, method: Method, recorded: Bool)] = []
        var protect = Set<LampExactID>()
        let rebuilt = Set((note.entries[kind.rawValue] ?? []).compactMap {
            $0.rebuiltWithRecord == true && $0.endpoint == key ? LampExactID($0.path) : nil
        })
        for module in report.modules {
            try Task.checkCancellation()
            progress.moduleID = module.id
            if module.needsRawCopy { continue }
            guard let path = module.path else { throw Failure.changed }
            let record = source.flatMap { records?.record(path, in: $0) }
            let revision = recordedRevision(record)
            let method: Method
            if let server {
                let remote = listing[LampExactID(path)]
                let entry = server.manifest.entry(at: path)
                var listed = remote?.revision ?? (entry?.isMember == true ? entry?.revision : nil)
                // Core cannot include a name without a revision in its
                // listing. A rebuild could then look like a fresh upload.
                // On resume the manifest can still name the old revision.
                // Recheck a staged rebuild so a long replacement doesn't
                // consume every pass's start budget ahead of the next file.
                if let remote, remote.revision == nil,
                   listed == nil || (rebuilt.contains(LampExactID(path)) && LampSyncConditionalWrite.namesSameRevision(listed, revision)) {
                    progress.phase = .revision
                    listed = try await makeDeadline(from: clock(), after: .seconds(60)).remote {
                        try await server.storage.revision(path: path)
                    }
                    progress.phase = .preparing
                    database.conversionGate.succeeded(.revision, kind: kind, endpoint: key)
                    guard listed != nil else { throw Failure.waitingForRevision }
                }
                // No local file may become an offer in either agreement gap.
                if remote == nil && ((entry == nil && revision != nil) || (entry?.isMember == true && revision == nil)) {
                    do {
                        let selection = Selection(kind: kind, id: module.id)
                        let expected = try database.read { try selection.stamp(in: $0) }
                        let copy = try await ModuleRebuild.withDatabase(kind: kind, moduleID: module.id, from: storeURL) {
                            try export(selection, path: path, server: server, records: records,
                                       rebuilt: $0, expected: expected, note: &note)
                        }
                        exports.append(copy)
                    } catch where Self.permanentShape(error) {
                        try raw(module.id, path: path)
                    }
                    continue
                }
                if remote != nil, let listed, let revision,
                   LampSyncConditionalWrite.namesSameRevision(listed, revision) {
                    // A tombstone can cover an older copy than the one put
                    // back on the server. Ask core which copy it deletes.
                    if entry?.isMember == false {
                        let local = LampSyncFilePlan.Local(path: path, changedSinceUpload: false,
                                                          lastRevision: revision, savedAt: nil)
                        let plan = LampSyncFilePlan.plan(manifest: server.manifest, local: [local],
                                                        deletedLocally: [:], listing: [path: listed])
                        method = plan.deleteLocally.contains(path) ? .rebuilt : .fetched
                    } else {
                        method = .fetched
                    }
                } else {
                    method = .rebuilt
                    if revision == nil, remote != nil || entry != nil { protect.insert(LampExactID(path)) }
                }
            } else {
                method = .rebuilt
            }
            if method == .fetched {
                do { try checkRefusal(module.id, path: path, record: record) }
                catch Refusal.editableBook {
                    try raw(module.id, path: path, editableBook: true)
                    continue
                } catch is Refusal {
                    plans.append((module.id, path, revision, .rebuilt, record != nil))
                    continue
                }
            }
            plans.append((module.id, path, revision, method, record != nil))
        }

        // Rule out blockers for the whole kind before scanning any module.
        var staged: [Entry] = []
        for plan in plans {
            try Task.checkCancellation()
            progress.moduleID = plan.id
            let hash = try database.read { try fingerprint(kind, plan.id, $0) }
            staged.append(Entry(id: plan.id, path: plan.path, endpoint: key, recorded: plan.recorded,
                                revision: plan.revision, method: plan.method,
                                rebuiltWithRecord: plan.method == .rebuilt && plan.recorded ? true : nil,
                                fingerprint: hash, digest: ""))
        }
        progress.moduleID = nil
        try hook(.preflight)
        var identities: [LampExactID: LampFileIdentity] = [:]
        func pin(_ file: LampInstalledModuleFile) throws {
            // Neither a fetch nor a rebuild is a local save. This includes
            // reused staging after interruption. Date it before pinning its
            // identity and before the claim can expose it to a pass.
            let epoch = Date(timeIntervalSince1970: 0)
            if LampFileModification.date(of: file.fileURL) != epoch {
                try FileManager.default.setAttributes([.modificationDate: epoch], ofItemAtPath: file.fileURL.path)
            }
            identities[LampExactID(file.module.id)] = try LampFileIdentity(regularFileAt: file.fileURL)
        }
        func reusable(_ file: LampInstalledModuleFile, digest: String) throws -> Bool {
            do {
                // Of a file already placed, this has compared the digest.
                guard try isStaged(file, by: store, in: note),
                      try !isPlacing(file.module.id, kind: kind, by: store, in: note) || fileDigest(file.fileURL) == digest
                else { return false }
                try pin(file)
                return true
            } catch {
                try checkCancellation(error)
                return false
            }
        }
        // Count every verified file, including ones after a gap. Keep the
        // registry order for the final inventory check in the transaction.
        var pending: [Int] = []
        for index in staged.indices {
            try Task.checkCancellation()
            var entry = staged[index]
            progress.moduleID = entry.id
            if let cached = note.entries[kind.rawValue]?.first(where: {
                guard LampExactID.same($0.path, entry.path), LampExactID.same($0.id, entry.id), $0.fingerprint == entry.fingerprint
                else { return false }
                let isAgreed = $0.isAgreed(endpoint: entry.endpoint, recorded: entry.recorded, revision: entry.revision)
                // With no server, one made from the same rows does whatever a
                // server said then, and one fetched for them is kept.
                if server == nil { return $0.method == .rebuilt || isAgreed }
                return isAgreed && $0.method == entry.method && $0.rebuiltWithRecord == entry.rebuiltWithRecord
            }), let file = file(entry.id, kind, in: installed),
               try reusable(file, digest: cached.digest) {
                if cached.method == .fetched {
                    entry.method = .fetched
                    entry.rebuiltWithRecord = nil
                }
                entry.digest = cached.digest
                entry.stagedIn = store
                staged[index] = entry
                progress.staged += 1
            } else {
                pending.append(index)
            }
            progress.moduleID = nil
        }
        finishedPreparation = true
        prepared(kind, since: preparing, modules: progress.total, staged: progress.staged, progress: progress)

        for index in pending {
            var entry = staged[index]
            let start = clock()
            try budget.start(at: start)
            progress.moduleID = entry.id
            func install() async throws {
                try await attempt(entry, kind: kind, server: server, start: start, progress: progress, refuse: { reason in
                    note.refuse(reason, kind: kind, id: entry.id, path: entry.path, endpoint: entry.endpoint,
                                recorded: entry.recorded, revision: entry.revision)
                    try save(note)
                }) {
                    try hook(.installed(entry.id))
                    try Task.checkCancellation()
                    let file = try await justInstalled(entry.id, kind)
                    entry.stagedIn = store
                    try pin(file)
                    entry.digest = try fileDigest(file.fileURL)
                    note.replace(entry, kind: kind)
                    try save(note)
                }
            }
            // Installing replaces what is there. Nothing may await between
            // this and the note that says the place is the conversion's.
            if try keepsItsPlace(entry.id) {
                try raw(entry.id, path: nil)
                progress.moduleID = nil
                continue
            }
            if note.placing == nil { note.placing = [:] }
            note.placing?[kind.rawValue]?.removeAll { LampExactID.same($0.id, entry.id) }
            note.placing?[kind.rawValue, default: []].append(Placing(id: entry.id, store: store))
            try save(note)
            try hook(.replacing(entry.id))
            do {
                do { try await install() }
                catch where entry.method == .fetched && Self.shouldRebuild(error) {
                    if case Refusal.editableBook = error { throw error }
                    entry.method = .rebuilt
                    entry.rebuiltWithRecord = entry.recorded ? true : nil
                    try await install()
                }
            } catch where Self.permanentShape(error) {
                try checkCancellation(error)
                if (error as? Refusal) == .editableBook { try raw(entry.id, path: entry.path, editableBook: true) }
                else { try rawWithoutRebuild(entry.id, path: entry.path) }
                continue
            }
            budget.staged = true
            database.conversionGate.staged(kind, endpoint: key)
            try hook(.staged(entry.id))
            staged[index] = entry
            progress.staged += 1
            let elapsed = start.duration(to: clock())
            if elapsed >= Budget.duration {
                progress.queue(.init(publicText: "Library conversion \(kind.rawValue) ran over: seconds=\(elapsed.components.seconds)",
                                     moduleID: entry.id), to: logProgress)
            }
            progress.moduleID = nil
        }

        staged.removeAll { $0.digest.isEmpty }
        for module in report.modules where module.needsRawCopy {
            progress.moduleID = module.id
            // With the library's file there, the server's needn't stay away.
            let held = try !taken.contains(LampExactID(module.id)) && keepsItsPlace(module.id)
            if !held && module.cannotBeRebuilt { try rawWithoutRebuild(module.id, path: module.path) }
            else { try raw(module.id, path: held ? nil : module.path, editableBook: !held && module.editableBook) }
        }
        let rest = Selection.rest(of: kind)
        if try database.read({ try rest.hasRows(in: $0) }) {
            exports.append(try export(rest, path: nil, server: server, records: records, note: &note))
        }
        // An interrupted run may have staged a module we now export,
        // including a fetch refused or a rebuild rejected during this run.
        let aside = Set(exports.map { LampExactID($0.selection.id) })
        for file in installed where file.module.kind == kind && aside.contains(LampExactID(file.module.id)) {
            try takeOut(file)
        }
        // Once everything is staged the claim must be able to finish this pass.
        progress.phase = .verifying
        try Task.checkCancellation()
        // Core records plan removals in the library's UserData.sqlite.
        // The phone reads and syncs selection and progress from UserData/user.db.
        for extra in extras {
            try Task.checkCancellation()
            guard database.generation == generation,
                  try LampFileIdentity(regularFileAt: extra.fileURL) == extraIdentities[LampExactID(extra.module.id)]
            else { throw Failure.changed }
            guard let observed = extraIdentities[LampExactID(extra.module.id)] else { throw Failure.changed }
            guard try await library.discardInstalledCopy(moduleID: extra.module.id, ifUnchangedSince: observed)
            else { throw Failure.changed }
            try hook(.discardedFile(extra.module.id))
        }
        // A failed flip leaves these files staged, even if the person
        // removes the last module from the old store before the next pass.
        note.entries[kind.rawValue] = staged
        try save(note)
        try hook(.pruned)
        try await phone.load()
        let files = try phone.installedModules().filter { $0.module.kind == kind }
        guard files.count == staged.count + files.filter({ inPlace.contains(LampExactID($0.module.id)) }).count
        else { throw Failure.incomplete }
        for entry in staged {
            progress.moduleID = entry.id
            try Task.checkCancellation()
            guard let installed = file(entry.id, kind, in: files),
                  try LampFileIdentity(regularFileAt: installed.fileURL) == identities[LampExactID(entry.id)]
            else { throw Failure.incomplete }
            do {
                try ConversionInventory.checkCounts(in: database, phone: phone, kind: kind, id: entry.id)
                if kind == .translation {
                    _ = try phone.read(moduleID: entry.id, kind: kind) { try TranslationSummary.read(in: $0, moduleID: entry.id) }
                }
            } catch where Self.differs(error) {
                // The same rows and file would give the same answer every time.
                guard try database.read({ try fingerprint(kind, entry.id, $0) }) == entry.fingerprint else { throw Failure.changed }
                // Nothing is wrong with a server's file that only has other rows.
                let isSound = entry.method == .fetched && error is Failure
                if isSound, server != nil { try raw(entry.id, path: nil) }
                else { try rawWithoutRebuild(entry.id, path: entry.path) }
                guard let identity = identities[LampExactID(entry.id)],
                      try await library.discardInstalledCopy(moduleID: entry.id, ifUnchangedSince: identity)
                else { throw Failure.changed }
                staged.removeAll { LampExactID.same($0.id, entry.id) }
                try await phone.load()
                continue
            }
            if protect.contains(LampExactID(entry.path)) {
                try Self.setAside(installed.fileURL, path: entry.path, digest: entry.digest,
                                  database: database, fileDigest: fileDigest)
            }
        }
        progress.moduleID = nil
        try hook(.checked)
        let leftInPlace = try standIns(for: inPlace.map(\.string), of: kind)
        try hook(.beforeFlip)
        try Task.checkCancellation()
        try flip(kind, staged, leaving: leftInPlace, report: report, exports: exports, source: source,
                 generation: generation, progress: progress)
        try hook(.committed)
        await notify(kind)
        for index in staged.indices { staged[index].stagedIn = nil }
        // `claim` wrote its list there.
        note = try load()
        note.entries[kind.rawValue] = staged
        note.finish(kind)
        try save(note)
        try hook(.notified)
    }

    // Conversion protects the rebuild before the claim. A later pass can
    // meet the same deletion, or the first one at a different source.
    @discardableResult
    static func setAside(
        _ archive: URL, path: String, digest: String, database: ModuleDatabase,
        fileDigest: (URL) throws -> String
    ) throws -> URL {
        let fm = FileManager.default
        let folder = try database.setAsideParent()
        guard try folder.resourceValues(forKeys: [.isSymbolicLinkKey]).isSymbolicLink != true else { throw Failure.changed }
        let name = (path as NSString).lastPathComponent
        let suffix = name.utf8.count <= 180 ? "-" + name : ".lamp"
        var destination = folder.appendingPathComponent(digest + suffix)
        // Leave other items alone, including dangling links. Walk the same
        // names on retry so a verified copy under a later name still counts.
        var number = 2
        while true {
            try Task.checkCancellation()
            do { _ = try fm.attributesOfItem(atPath: destination.path) }
            catch CocoaError.fileNoSuchFile, CocoaError.fileReadNoSuchFile { break }
            if (try? LampFileIdentity(regularFileAt: destination)) != nil,
               (try? fileDigest(destination)) == digest { return destination }
            destination = folder.appendingPathComponent(digest + "-\(number)" + suffix)
            number += 1
        }
        let scratch = folder.appendingPathComponent("." + UUID().uuidString)
        defer { try? fm.removeItem(at: scratch) }
        try fm.copyItem(at: archive, to: scratch)
        _ = try LampFileIdentity(regularFileAt: scratch)
        guard try fileDigest(scratch) == digest else { throw Failure.changed }
        try fm.moveItem(at: scratch, to: destination)
        return destination
    }

    private func recordedRevision(_ record: LampSyncFileRecords.Record?) -> String? {
        record?.effectiveRevision
    }

    private func file(_ id: String, _ kind: ModuleType, in files: [LampInstalledModuleFile]) -> LampInstalledModuleFile? {
        files.first { $0.module.kind == kind && LampExactID.same($0.module.id, id) }
    }

    private func notify(_ kind: ModuleType) async {
        if kind == .devotional {
            await database.refreshWritingList()
            return
        }
        if kind == .notes {
            await database.refreshNotesList()
            return
        }
        guard database.isAppDatabase else { return }
        await MainActor.run {
            NotificationCenter.default.post(name: .libraryModulesDidChange, object: nil,
                userInfo: [LibraryModulesChange.typesKey: Set([kind])])
        }
    }

    private func checkCancellation(_ error: Error) throws {
        try Task.checkCancellation()
        if error is CancellationError || (error as? URLError)?.code == .cancelled {
            throw CancellationError()
        }
        switch error {
        case SyncError.alreadyRunning, Failure.laterStart: throw error
        default: break
        }
    }

    private static func installFailure(_ error: Error) -> LampSyncLibraryPass.InstallFailure {
        switch error {
        case is Refusal, ModuleRebuild.Failure.notRebuildable: .refusal
        // The phone decompresses the download before core sees it.
        case is LampZlib.DecompressionError: .suspectedDamage
        default: LampSyncLibraryPass.classifyInstallFailure(error)
        }
    }

    private static func permanentShape(_ error: Error) -> Bool {
        installFailure(error) != .retryable
    }

    /// The rows and the file made for them don't agree, or the file can't be
    /// used, whatever the device does.
    private static func differs(_ error: Error) -> Bool {
        switch error {
        case Failure.counts, Failure.identity, CocoaError.fileReadCorruptFile: true
        default: permanentShape(error)
        }
    }

    private static func shouldRebuild(_ error: Error) -> Bool {
        (error as? Failure) == .replaced || permanentShape(error)
    }

    // Include installation, the digest and the durable staging note in one
    // attempt. A failure after accepting the download would repeat that
    // download on every pass, even when the failure itself is immediate.
    private func attempt(
        _ entry: Entry, kind: ModuleType, server: Server?, start: ContinuousClock.Instant,
        progress: Progress, refuse: (Refusal) throws -> Void, record: () async throws -> Void
    ) async throws {
        var accepted = false
        do {
            if let server, entry.method == .fetched {
                try await fetch(entry, kind: kind, server: server, accepted: &accepted, progress: progress)
            } else {
                try await ModuleRebuild.withDatabase(
                    kind: kind, moduleID: entry.id, from: storeURL, onCopyCheck: onRebuildCheck
                ) {
                    try hook(.beforeInstall(entry.id))
                    try Task.checkCancellation()
                    _ = try await library.installReporting(compiledDatabaseAt: $0)
                }
            }
            try await record()
        } catch {
            try checkCancellation(error)
            var failure = error
            if let reason = error as? Refusal {
                do { try refuse(reason) }
                catch {
                    try checkCancellation(error)
                    failure = error
                }
            }
            if Self.shouldRebuild(failure) { throw failure }
            let now = clock()
            // Bad bytes and permanent refusals belong to this revision.
            // Device work (including saving either note) gets the full rest.
            let attempt: Gate.Attempt
            if failure is Refusal || failure is LampZlib.DecompressionError { attempt = .other }
            else if accepted { attempt = .device }
            else { attempt = entry.method == .fetched ? .fetch : .other }
            progress.retryAfter = try database.conversionGate.failed(
                kind, endpoint: entry.endpoint, from: start, to: now,
                attempt: attempt, pause: .failure(failure, moduleID: entry.id)
            )
            throw failure
        }
    }

    private func download(
        _ path: String, revision: String?, from server: Server, to archive: URL, confirmReplacement: Bool = false
    ) async throws {
        if database.conversionGate.inBackground { throw CancellationError() }
        // As long as the transport allows: a slow one is no failure.
        database.conversionGate.beginRequest()
        guard let body = try await server.storage.read(path: path, into: archive) else { throw Failure.missingOnRead }
        guard let revision, let received = body.revision, !received.isEmpty else { throw Failure.waitingForRevision }
        if !LampSyncConditionalWrite.namesSameRevision(received, revision) {
            // A folder listing can repeat the manifest's old agreement. Only
            // an independent probe matching the body confirms a replacement.
            if confirmReplacement {
                let current = try await server.storage.revision(path: path)
                if LampSyncConditionalWrite.namesSameRevision(received, current) { throw Failure.replaced }
            }
            throw Failure.waitingForRevision
        }
    }

    // Only a failure in the downloaded schema is a verdict on its revision.
    // Local database and filesystem failures must remain retryable.
    private func inspectionFailure(_ error: Error, stagingMedia: Bool = false) -> Error {
        switch error {
        case LampPortableModuleInspector.InspectionError.foreignRows:
            return Refusal.ownership
        case LampPortableModuleInspector.InspectionError.missingIdentity,
             LampPortableModuleInspector.InspectionError.wrongKind, Failure.identity:
            return Refusal.identity
        case LampLibraryError.invalidModuleMedia:
            return Refusal.invalidMedia
        case is LampPortableModuleInspector.InspectionError, is DecodingError:
            return Refusal.invalidDatabase
        case let failure as GRDB.DatabaseError where !stagingMedia:
            switch failure.resultCode {
            case .SQLITE_NOTADB, .SQLITE_CORRUPT, .SQLITE_ERROR, .SQLITE_MISMATCH:
                return Refusal.invalidDatabase
            default: return error
            }
        default: return error
        }
    }

    private func fetch(
        _ entry: Entry, kind: ModuleType, server: Server, accepted: inout Bool, progress: Progress
    ) async throws {
        try await LampSyncScratchFile.with { scratch in
            let folder = scratch.deletingLastPathComponent()
            let archive = scratch.appendingPathExtension("lamp")
            try await download(entry.path, revision: entry.revision, from: server, to: archive,
                               confirmReplacement: true)
            accepted = true
            // Canonical read-only .lamp files cannot use a filename fallback.
            // Inspect on disk so media preparation can use the same unpack.
            try LampZlib.decompress(fileAt: archive, to: scratch, maximumBytes: LampZlib.largestModule)
            try Task.checkCancellation()
            let prepared: LampModuleMedia.Prepared
            var stagingMedia = false
            do {
                let content = try LampPortableModuleInspector.inspect(databaseAt: scratch)
                guard content.kind == kind, LampExactID.same(content.id, entry.id),
                      LampSyncModuleFiles.matchesContentIdentity(listedID: entry.id, contentID: content.id, isNotes: false)
                else { throw Refusal.identity }
                try LampPortableModuleInspector.validateOwnership(
                    databaseURL: scratch, expectedID: entry.id, kind: kind, verifyIntegrity: false
                )
                if kind == .book, try ConversionInventory.editableBook(at: scratch, id: entry.id) {
                    throw Refusal.editableBook
                }
                try Task.checkCancellation()
                let here = await LibrarySyncPass.here
                prepared = try LampModuleMedia.prepare(
                    databaseAt: scratch, moduleID: entry.id, kind: kind,
                    stagingFolder: folder.appendingPathComponent("media"),
                    beforeStaging: { bytes in
                        stagingMedia = true
                        if let requireFreeSpace { try requireFreeSpace(bytes, folder) }
                        else { try ModuleSyncManager.requireFreeSpace(bytes, at: folder, here: here) }
                    }
                )
            } catch {
                throw inspectionFailure(error, stagingMedia: stagingMedia)
            }
            guard let stripped = prepared.strippedDatabaseURL else {
                try FileManager.default.removeItem(at: scratch)
                try hook(.beforeInstall(entry.id))
                try Task.checkCancellation()
                _ = try await library.installReporting(from: archive)
                return
            }
            var placed: [LampModuleMedia.Placed] = []
            do {
                let paths = server.manifest.paths.sorted()
                try hook(.placingMedia(paths))
                try Task.checkCancellation()
                let report = try ModuleSyncManager.forPass(in: database).placeCarriedMedia(
                    prepared, of: entry.id, type: kind, libraryPaths: paths,
                    conversionCache: ModuleMediaStorage(documentsURL: database.documentsURL),
                    stagingFolder: folder.appendingPathComponent("placing"), placed: &placed
                )
                for file in report.files {
                    if case .leftAlone(let reason) = file.outcome {
                        progress.queue(.init(publicText: "Library conversion picture refused: \(reason)",
                                             moduleID: entry.id, path: file.path), to: logMedia)
                    }
                }
                if report.skippedForKind > 0 {
                    progress.queue(.init(publicText: "Library conversion pictures skipped: \(report.skippedForKind)",
                                         moduleID: entry.id), to: logMedia)
                }
                try hook(.beforeInstall(entry.id))
                try Task.checkCancellation()
                _ = try await library.installReporting(compiledDatabaseAt: stripped)
            } catch {
                placed.forEach { $0.removeIfStillHere() }
                throw error
            }
        }
    }

    /// The bytes are new, so each record's digest is, too. A record of nothing
    /// that was ever exchanged stays as it is: with a digest it would say that
    /// the server had this file, and a deletion there would take it.
    private func rebase(_ path: String, digest: String, in db: Database) throws {
        try db.execute(sql: """
            UPDATE sync_file_records SET uploaded_digest = ? WHERE path = ?
            AND (last_revision IS NOT NULL OR uploaded_digest IS NOT NULL OR pending_revision IS NOT NULL)
            """, arguments: [digest, path])
    }

    /// A file the library has as it is claimed, with the identity it must still
    /// have then.
    private typealias Kept = (standIn: LibraryExceptions.StandIn, url: URL, identity: LampFileIdentity)

    /// What is in the library under these IDs, for a pass to keep a copy of
    /// before a server's file goes over it. A server can't name an ID with no
    /// path, and a place with no archive in it has nothing to copy.
    private func standIns(for ids: [String], of kind: ModuleType) throws -> [Kept] {
        try ids.compactMap { id in
            try Task.checkCancellation()
            let archive = places(of: id)[0]
            guard let path = Self.path(of: id, kind), try PathKind(at: archive) == .file else { return nil }
            let identity = try LampFileIdentity(regularFileAt: archive)
            // One that can't be read may never be, and the claim can't wait for
            // it. With no digest, a pass won't replace it before it has a copy.
            var digest: String?
            do { digest = try fileDigest(archive) } catch {
                try checkCancellation(error)
                logDeferred(.init(publicText: "Library conversion \(kind.rawValue) left a file unread: \(PhoneLibrary.errorCase(error))",
                                  moduleID: id))
            }
            return (.init(kind: kind, id: id, path: path, digest: digest), archive, identity)
        }
    }

    private func areUnchanged(_ kept: [Kept]) throws -> Bool {
        try kept.allSatisfy { try LampFileIdentity(regularFileAt: $0.url) == $0.identity }
    }

    private func flip(
        _ kind: ModuleType, _ staged: [Entry], leaving inPlace: [Kept], report: LibraryConversionPreflight.Report,
        exports: [Export], source: String?, generation: UUID, progress: Progress
    ) throws {
        let standIns = inPlace.map(\.standIn) + staged.map { entry in
            // One fetched whole is that server's own file, but no other's.
            LibraryExceptions.StandIn(kind: kind, id: entry.id, path: entry.path, digest: entry.digest,
                                      settled: entry.method == .fetched ? source.map { [$0] } ?? [] : [])
        }
        try claim(kind, staged: staged.map(\.path), standIns: standIns, exports: exports, source: source,
                  generation: generation, progress: progress) { db, records in
            guard try areUnchanged(inPlace) else { throw ClaimChange.library }
            guard try ConversionInventory.registryOwners(in: db) == report.owners,
                  staged.count + exports.filter({ $0.selection.loose != true }).count == report.modules.count else { throw Failure.changed }
            try verifyExports(exports, of: kind, in: db, source: source, records: records)
            for entry in staged {
                if let source, let records {
                    let record = records.record(entry.path, in: source)
                    guard (record != nil) == entry.recorded,
                          LampExactID.same(recordedRevision(record), entry.revision) else { throw Failure.changed }
                }
                guard try ConversionInventory.fingerprint(kind, id: entry.id, in: db) == entry.fingerprint else { throw Failure.changed }
                try rebase(entry.path, digest: entry.digest, in: db)
            }
        }
    }

    /// `staged` is the file of each module that is in the library just as the
    /// old store had it. `standIns` is every file of the kind the library has.
    private func claim(
        _ kind: ModuleType, staged: [String], standIns: [LibraryExceptions.StandIn], exports: [Export] = [], changed: Bool = false,
        form: LibraryExceptions.Form? = nil, libraryHeld: Bool = false, source: String?, generation: UUID,
        recovering: Bool = false, progress: Progress? = nil, verify: (Database, LampSyncFileRecords?) throws -> Void
    ) throws {
        try database.writeWithoutTransaction { db in
            // Count only the time after BEGIN IMMEDIATE succeeds. A rollback
            // can keep other writes waiting just as long as a commit.
            var start: ContinuousClock.Instant?
            var committed = false
            defer {
                if let start, let progress {
                    let parts = start.duration(to: clock()).components
                    let ms = parts.seconds * 1000 + parts.attoseconds / 1_000_000_000_000_000
                    let label = committed ? "flip" : "flip rolled back"
                    progress.queue(.init(publicText: "Library conversion \(kind.rawValue) \(label): modules=\(staged.count) ms=\(ms)"),
                                   to: logProgress)
                }
            }
            try db.inTransaction(.immediate) {
                if kind == .translation || PersonalConversionPreflight.kinds.contains(kind) { start = clock() }
                guard database.generation == generation else { throw Failure.changed }
                let blockers = try LibraryConversionPreflight.blockers(in: db, source: source, documents: database.documentsURL)
                if recovering {
                    // Only this kind must be empty. Other kinds can have work
                    // that only the pass about to start can settle.
                    guard !blockers.contains(.backendTransition) else { throw ClaimChange.settlement }
                    try verify(db, nil)
                } else {
                    guard blockers.allSatisfy(\.settlesByPass) else { throw ClaimChange.settlement }
                    let records = try source.map {
                        try database.isSyncClaimed ? database.fileRecords() : ModuleDatabase.libraryRecords(source: $0, in: db)
                    }
                    try verify(db, records)
                }
                try remember(exports, standIns: standIns, kind: kind, changed: changed, form: form,
                             libraryHeld: libraryHeld, source: source, in: db)
                // No server agreed to any other file the library has. A record
                // would send it up over the server's, instead of merging them.
                // `remember` reads them first.
                try ModuleDatabase.disownRecords(of: kind, except: Set(staged.map(NotesSyncSnapshot.currentPath)), in: db)
                try database.recordClaim(kind, in: db)
                try hook(.beforeCommit)
                // Settings live in the personal database. Check as late as
                // possible so a change during the fingerprint reads rolls back
                // the provisional claim and every digest with it.
                // Recovery only restores ownership. It publishes no files or digests.
                guard recovering || source != nil || isSyncOff() else { throw ClaimChange.sync }
                try Task.checkCancellation()
                return .commit
            }
            committed = true
        }
        database.conversionGate.staged(kind, endpoint: source.map(endpoint))
    }
}

private extension LibraryConversion {
    private struct PersonalStage: Codable {
        let owner: LampFileIdentity
        let destination: LampFileIdentity
        struct Install: Codable {
            let id: String
            // Older notes recorded only the identity after installation.
            let digest: String?
            var identity: LampFileIdentity?
        }
        // Older staging notes predate read-only installs.
        var installs: [Install]? = []
        /// The pictures it put there. Older notes don't say, and nothing is
        /// taken out for those.
        var pictures: [PersonalConversion.Placed]?
        func belongs(to other: Self) -> Bool {
            owner.place == other.owner.place && destination.place == other.destination.place
        }
    }

    // A read-only personal file must survive adoption as an installed archive.
    // The pass writer cannot reproduce it, even when every row matches.
    private func fetchReadOnlyModule(
        kind: ModuleType, id: String, path: String, revision: String, server: Server, move: PersonalConversion,
        recordIntent: (String) throws -> Void
    ) async throws -> PersonalConversion.FetchedModule? {
        try await LampSyncScratchFile.with { scratch in
            let archive = scratch.appendingPathExtension("lamp")
            do {
                try await download(path, revision: revision, from: server, to: archive)
            } catch where !(error is Failure) && !(error is CocoaError) {
                try checkCancellation(error)
                if Pause.failure(error).reason == "lowSpace" { throw error }
                throw Failure.waitingForRevision
            }
            let digest = try fileDigest(archive)
            try LampZlib.decompress(fileAt: archive, to: scratch, maximumBytes: LampZlib.largestModule)
            try Task.checkCancellation()
            do {
                let content = try LampPortableModuleInspector.inspect(databaseAt: scratch, requireImportSchema: true)
                guard content.kind == kind, LampExactID.same(content.id, id) else { throw Refusal.identity }
                try LampPortableModuleInspector.validateOwnership(
                    databaseURL: scratch, expectedID: id, kind: kind, verifyIntegrity: false
                )
                try move.readOnly(scratch) { db in
                    // Core strips carried media on install. We need the exact server bytes.
                    guard try !db.tableExists(LampModuleMedia.tableName) else { throw Refusal.invalidMedia }
                    let flag = try Int64.fetchOne(db, sql: "SELECT is_editable FROM module_meta WHERE id = ?", arguments: [id])
                    guard LampSyncEditableModules.moduleFileReadOnly(isEditable: flag) else { throw Refusal.identity }
                }
            } catch {
                if Self.installFailure(error) == .suspectedDamage { throw error }
                throw inspectionFailure(error)
            }
            let matches = try move.readOnly(scratch) { db in
                try PersonalConversionPreflight.matchesReadOnlyRows(database, kind: kind, id: id, server: db)
            }
            guard matches else { return nil }
            try FileManager.default.removeItem(at: scratch)
            try FileManager.default.setAttributes([.modificationDate: Date(timeIntervalSince1970: 0)],
                                                  ofItemAtPath: archive.path)
            try recordIntent(digest)
            try hook(.beforeInstall(id))
            try Task.checkCancellation()
            try await library.installReporting(from: archive, dating: .keepSourceDate)
            try hook(.beforeRecordingIdentity(id))
            let installed = try await justInstalled(id, kind)
            return .init(archive: installed.fileURL, identity: try LampFileIdentity(regularFileAt: installed.fileURL),
                         digest: digest)
        }
    }

    private func discardArchive(_ kind: ModuleType, _ id: String, identity: LampFileIdentity) async throws {
        let discarded = try await library.discardInstalledCopy(moduleID: id, ifUnchangedSince: identity)
        if !discarded {
            logDeferred(.init(publicText: "Library conversion \(kind.rawValue) discard skipped: archive changed or missing",
                              moduleID: id))
        }
    }

    /// Takes back out of the library what a stage of the kind put there.
    /// Other pictures in the folders of its rows can be the only copies.
    private func discardStage(_ stage: PersonalStage, of kind: ModuleType, move: PersonalConversion) async throws {
        if let installs = stage.installs, !installs.isEmpty {
            let files = try await installedFiles(library)
            for install in installs {
                try Task.checkCancellation()
                guard let archive = file(install.id, kind, in: files)?.fileURL else { continue }
                let current = try LampFileIdentity(regularFileAt: archive)
                if current != install.identity {
                    // A kill can leave just the intent. A later local choice
                    // can have the same bytes, but not the download date.
                    guard current.modifiedSeconds == 0, current.modifiedNanoseconds == 0,
                          let digest = install.digest, try fileDigest(archive) == digest else { continue }
                }
                try Task.checkCancellation()
                try await discardArchive(kind, install.id, identity: current)
            }
            try await phone.load()
        }
        try await PictureSparingFileManager.$spared.withValue(library.rootURL.appendingPathComponent("Media", isDirectory: true)) {
            try await eraseLibraryRows(kind)
        }
        // The note says what they are until they are all out.
        try move.takeBack(stage.pictures ?? [])
    }

    /// Takes out what this store had half moved of a personal kind, if it had.
    private func takeBackStage(of kind: ModuleType) async throws {
        try Task.checkCancellation()
        // Without one there is no need for a library that opens.
        guard let staged = try load().personal?[kind.rawValue] else { return }
        let library = phone.library
        _ = try await library.editableModules()
        let userData = library.rootURL.appendingPathComponent("UserData.sqlite")
        let stage = PersonalStage(owner: try LampFileIdentity(regularFileAt: storeURL),
                                  destination: try LampFileIdentity(regularFileAt: userData))
        guard staged.belongs(to: stage) else { return }
        try await discardStage(staged, of: kind, move: PersonalConversion(database: database, library: library))
        try hook(.erasedRows)
    }

    private func eraseLibraryRows(_ kind: ModuleType) async throws {
        // Until the claim, this kind's entire ledger derives from the phone.
        let group: LampPersonalDataKind = kind == .highlights ? .highlights : kind == .notes ? .notes : .writing
        try await library.erasePersonalData(kinds: [group], includingLedger: true, keepingModules: false)
        // The queue may also hold an earlier wipe. Keep the unclaimed
        // kind's agreements because they still describe the old store.
        let pending = try await library.pendingErasure()
        try database.forgetErasedRecords(pending.paths, claims: database.claimedKinds)
        try await library.clearPendingErasure(pending)
    }

    /// Each comparison that finds more than form changed gives its reason up:
    /// first what it could name, and then the kind, whole. Nothing but a
    /// comparison counts, and only of rows that were still the same after it.
    private func convertPersonal(
        _ kind: ModuleType, server: Server?, note: inout Note, progress: Progress, preparing: ContinuousClock.Instant
    ) async throws {
        guard let first = try await attemptPersonal(
            kind, server: server, leavingOut: .init(), note: &note, progress: progress, preparing: preparing
        ) else { return }
        try hook(.differed)
        guard let second = try await attemptPersonal(
            kind, server: server, leavingOut: first.differing, since: first.snapshot, note: &note, progress: progress, preparing: clock()
        ) else { return }
        try hook(.differed)
        try await setKindAside(kind, exports: second.exports, since: first.snapshot, server: server, note: &note, progress: progress)
    }

    private typealias Difference = (differing: PersonalConversion.Differing, exports: [Export], snapshot: PersonalConversion.Snapshot)

    /// Claims the kind, or says what a comparison found once the library is
    /// as it was before. What an earlier one found is only of the rows as they
    /// were then, in `earlier`.
    private func attemptPersonal(
        _ kind: ModuleType, server: Server?, leavingOut differing: PersonalConversion.Differing,
        since earlier: PersonalConversion.Snapshot? = nil,
        note: inout Note, progress: Progress, preparing: ContinuousClock.Instant
    ) async throws -> Difference? {
        progress.phase = .preparing
        progress.moduleID = nil
        var finishedPreparation = false
        defer {
            if !finishedPreparation {
                prepared(kind, since: preparing, modules: progress.total, staged: nil, progress: progress)
            }
        }
        let source = server?.source ?? offlineSource
        let generation = database.generation
        // Opening through core ensures its schema is current. Pin both
        // stores before writing the note that authorizes a later discard.
        _ = try await library.editableModules()
        let userData = library.rootURL.appendingPathComponent("UserData.sqlite")
        var stage = PersonalStage(owner: try LampFileIdentity(regularFileAt: storeURL),
                                 destination: try LampFileIdentity(regularFileAt: userData))
        func requireSameStores() throws {
            guard database.generation == generation,
                  try LampFileIdentity(regularFileAt: storeURL).place == stage.owner.place,
                  try LampFileIdentity(regularFileAt: userData).place == stage.destination.place else { throw Failure.changed }
        }
        func discard() async throws {
            guard let prior = note.personal?[kind.rawValue], prior.belongs(to: stage) else { throw Failure.changed }
            try requireSameStores()
            try database.read { try ModuleDatabase.requireUnclaimed(kind, in: $0) }
            try await discardStage(prior, of: kind, move: PersonalConversion(database: database, library: library))
        }
        try Task.checkCancellation()
        guard database.generation == generation else { throw Failure.changed }
        if let prior = note.personal?[kind.rawValue], prior.belongs(to: stage) {
            try await discard()
            // A kill can leave part of an install, which core doesn't list or
            // discard. The place is still this conversion's to install to.
            let listed = try await installedFiles(library)
            stage.installs = prior.installs?.filter { file($0.id, kind, in: listed) == nil }
        }

        let snapshot = try database.read { try PersonalConversion.Snapshot(kind, in: $0) }
        if let earlier { try snapshot.verifyUnchanged(from: earlier) }
        try afterPersonalSnapshot()
        if try PersonalConversion(database: database, library: library).hasPersonalRows(kind) {
            try await keepLibraryKind(kind, since: snapshot, server: server, note: &note, progress: progress)
            return nil
        }
        let inputs = try LibraryConversionPreflight.Inputs(database, source: source, forConversion: true)
        guard var scan = try PersonalConversionPreflight.read(database, inputs: inputs, kind: kind).first
        else { throw Failure.unsupported }
        progress.total = scan.modules.count
        func block(_ reason: String, id: String? = nil) throws -> Never {
            logBlocker(.init(publicText: "Library conversion \(kind.rawValue) blocked: \(reason)", moduleID: id))
            throw Pause(reason: reason, moduleID: id)
        }
        if let reason = scan.common.first?.rawValue {
            let owner = scan.modules.first { module in
                module.counts.keys.contains { $0.rawValue == reason && $0.blocks(kind, role: module.role) }
            }
            try block(reason, id: owner?.id)
        }
        let registered = scan.modules.filter { $0.role != nil }
        let ids = Set(registered.map { LampExactID($0.id) })
        guard ids.count == registered.count, ids == Set(snapshot.changes.keys) else { throw Failure.changed }
        for index in scan.modules.indices {
            let id = LampExactID(scan.modules[index].id)
            let conflicts = differing.conflicts[id] ?? []
            scan.modules[index].orphans.formUnion(conflicts)
            scan.modules[index].conflictsAside.formUnion(conflicts)
            guard let items = differing.items[id] else { continue }
            scan.modules[index].rejected.formUnion(items)
            // An item's own conflict is set aside with it.
            scan.modules[index].conflictsAside.formUnion(try items.map { item in
                guard kind == .notes else { return item }
                var note = Selection(kind: kind, id: id.string, item: item.string)
                try database.read { try note.resolveVerse(in: $0) }
                guard let verse = note.verseID else { throw Failure.changed }
                return LampExactID(String(verse))
            })
        }
        var exports = [Export]()
        var withheldLedger = differing.ledger
        var omitted = Set<LampExactID>()
        var changed = false
        func setAside(_ selection: Selection, path: String? = nil, withholding keys: Set<PersonalConversion.Key>? = nil,
                      returns: Bool = false) throws {
            exports.append(try export(selection, path: path, server: server, records: inputs.records,
                                      returns: returns, note: &note))
            withheldLedger.formUnion(try keys ?? database.read { try selection.ledgerKeys(in: $0) })
        }
        let rest = Selection.rest(of: kind)
        if try database.read({ try rest.hasRows(in: $0) }) { try setAside(rest) }
        // Those of no module are in that copy.
        scan.modules.removeAll { $0.role == nil }
        func setWholeAside(_ module: PersonalConversionPreflight.Module) throws {
            try setAside(Selection(kind: kind, id: module.id), path: module.path ?? Self.path(of: module.id, kind))
            omitted.insert(LampExactID(module.id))
        }
        for module in scan.modules {
            try Task.checkCancellation()
            if module.needsCopy(kind) {
                try setWholeAside(module)
                continue
            }
            if differing.modules.contains(LampExactID(module.id)) {
                // Its own rows didn't move whole. The server's file still can.
                try setAside(Selection(kind: kind, id: module.id))
                omitted.insert(LampExactID(module.id))
                continue
            }
            for key in module.orphans.sorted() {
                try setAside(Selection(kind: kind, id: module.id, conflict: key.string))
            }
            for key in module.rejected.sorted() {
                try setAside(Selection(kind: kind, id: module.id, item: key.string))
            }
            if module.counts[.differingPairs] != nil || module.counts[.oldCollection] != nil {
                changed = true
            }
        }
        scan.modules.removeAll { omitted.contains(LampExactID($0.id)) }
        // What this conversion put in the library is gone by now. A file still
        // there stays, and the library has one module to a folded ID.
        let installed = try await installedFiles(library)
        func holds(_ id: String, by files: [LampInstalledModuleFile]) -> Bool {
            let key = LampBookMediaFiles.fileSystemKey(id)
            return files.contains { LampBookMediaFiles.fileSystemKey($0.module.id) == key }
        }
        func isTaken(_ id: String) throws -> Bool {
            try stage.installs?.contains { LampExactID.same($0.id, id) } != true && isOccupied(id)
        }
        for module in scan.modules {
            if holds(module.id, by: installed.filter { $0.module.kind != kind }) {
                try setWholeAside(module)
            } else if try holds(module.id, by: installed) || isTaken(module.id) {
                // With the library's file there, the server's needn't stay away.
                try setAside(Selection(kind: kind, id: module.id))
                omitted.insert(LampExactID(module.id))
            }
        }
        scan.modules.removeAll { omitted.contains(LampExactID($0.id)) }

        let paths = try scan.modules.map { try LampSyncFolderLayout.modulePath(kind: .init(kind), moduleID: $0.id) }
        var readOnly = scan.modules.indices.filter { kind != .highlights && scan.modules[$0].role == .readOnly }
        func omit(_ index: Int) throws {
            let id = scan.modules[index].id
            try setAside(Selection(kind: kind, id: id), path: paths[index])
            omitted.insert(LampExactID(id))
        }
        func unconfirmed(_ index: Int) throws {
            // Keep the rows without blocking a retry when the server copy is uncertain.
            let id = scan.modules[index].id
            try setAside(Selection(kind: kind, id: id), returns: source != nil)
            omitted.insert(LampExactID(id))
        }
        func leaveToNextPass(_ index: Int) throws {
            // The pass brings the server's copy, which lacks what the person
            // saved in this one. That must not hold the server's copy out.
            // Nor may a row here hold back a deletion: a writing deleted from
            // another module can have the same ID.
            let selection = Selection(kind: kind, id: scan.modules[index].id)
            let saved = try database.read { try selection.ledgerKeys(in: $0, saved: true) }
            if !saved.isEmpty { try setAside(selection, withholding: saved) }
            omitted.insert(LampExactID(selection.id))
        }
        if server == nil {
            for index in readOnly { try unconfirmed(index) }
            readOnly = []
        }
        // The dry run skips these archives. A real move must clone their
        // pictures, so reject missing or malformed references before fetching.
        if kind == .devotional {
            for index in readOnly {
                let module = scan.modules[index]
                for check in [PersonalConversionPreflight.Check.invalidMedia, .readOnlyMissingPictures]
                    where module.counts[check] != nil {
                    try block(check.rawValue, id: module.id)
                }
            }
        }
        func reject(_ check: PersonalConversionPreflight.Check, at index: Int) throws -> Never {
            // A launch scan has no remote bytes. Report the evidence learned during the pass.
            scan.modules[index].add(check)
            logProgress(.init(publicText: "Library conversion \(kind.rawValue) \(check.rawValue)=\(scan.count(check))"))
            try block(check.rawValue, id: scan.modules[index].id)
        }
        if let server {
            if !readOnly.isEmpty {
                let key = endpoint(server.source)
                let files: [LampExactID: LampSyncRemoteEntry]
                do {
                    files = try await listing(kind, paths: readOnly.map { paths[$0] }, server: server,
                                              endpoint: key, progress: progress)
                } catch {
                    try checkCancellation(error)
                    guard !(error is Failure) else { throw error }
                    for index in readOnly { try unconfirmed(index) }
                    readOnly = []
                    files = [:]
                }
                for index in readOnly {
                    let path = paths[index]
                    let member = server.manifest.entry(at: path)
                    guard member?.isMember != false, let remote = files[LampExactID(path)] else {
                        // Still a member, so its file can come back: keep the
                        // rows without holding that file's revision out.
                        if member?.isMember == true { try unconfirmed(index) }
                        else { try omit(index) }
                        continue
                    }
                    let recorded = recordedRevision(inputs.records?.record(path, in: server.source))
                    if let listed = remote.revision ?? member?.revision,
                       !LampSyncConditionalWrite.namesSameRevision(listed, recorded) {
                        try leaveToNextPass(index)
                        continue
                    }
                    if recorded == nil { try leaveToNextPass(index) }
                }
                readOnly.removeAll { omitted.contains(LampExactID(scan.modules[$0].id)) }
            }
        }
        try hook(.preflight)
        try Task.checkCancellation()
        var backup: URL?
        var move = PersonalConversion(database: database, library: library, hook: hook, keepBackup: {
            backup = try Self.saveBackup($0, kind: kind, in: database, copyBackup: copyBackup)
        })
        move.lastSyncedSource = exceptionDefaults.flatMap(UserSettingsSyncManager.lastSyncedSource)
        move.activeSource = source
        try requireSameStores()
        // The stage's note claims these places, and what is in them later is
        // taken back out. Nothing may await between the look and the note.
        guard try !move.hasPersonalRows(kind),
              try !scan.modules.contains(where: { try !omitted.contains(LampExactID($0.id)) && isTaken($0.id) })
        else { throw Failure.changed }
        if kind == .notes || kind == .devotional {
            try move.sweepTemporaryPictures(kind == .notes ? .note : .devotional)
        }
        if note.personal == nil { note.personal = [:] }
        note.personal?[kind.rawValue] = stage
        try save(note)
        func record(_ change: (inout PersonalStage) -> Void) throws {
            change(&stage)
            note.personal?[kind.rawValue] = stage
            try save(note)
        }
        func willPlace(_ coming: [PersonalConversion.Placed]) throws {
            try record { $0.pictures = ($0.pictures ?? []) + coming }
        }

        if let server, let records = inputs.records {
            move.damagedPicture = { id, path, kept in
                let action = kept ? "kept published picture" : "set aside"
                progress.queue(.init(publicText: "Library conversion \(kind.rawValue) \(action): local bytes differ from the published copy",
                                     moduleID: id, path: path), to: kept ? logMedia : logBlocker)
            }
            move.uploadedDigest = { records.record($0, in: server.source)?.uploadedDigest }
            for index in readOnly {
                try Task.checkCancellation()
                let id = scan.modules[index].id
                let path = paths[index]
                progress.moduleID = id
                guard let revision = recordedRevision(records.record(path, in: server.source)) else {
                    try reject(.readOnlyNoServerCopy, at: index)
                }
                let fetched: PersonalConversion.FetchedModule
                do {
                    let copy = try await fetchReadOnlyModule(kind: kind, id: id, path: path, revision: revision,
                                                           server: server, move: move) { digest in
                        guard try !isTaken(id) else { throw Failure.changed }
                        try record {
                            $0.installs = ($0.installs ?? []).filter { !LampExactID.same($0.id, id) }
                                + [.init(id: id, digest: digest, identity: nil)]
                        }
                    }
                    guard let copy else {
                        try omit(index)
                        continue
                    }
                    fetched = copy
                } catch Failure.waitingForRevision, Failure.expired {
                    try leaveToNextPass(index)
                    continue
                } catch Failure.missingOnRead {
                    if server.manifest.entry(at: path)?.isMember == true {
                        try unconfirmed(index)
                    } else {
                        try omit(index)
                    }
                    continue
                } catch where Self.permanentShape(error) {
                    try checkCancellation(error)
                    if Self.installFailure(error) == .suspectedDamage {
                        try unconfirmed(index)
                    } else {
                        try omit(index)
                    }
                    continue
                }
                guard let offset = stage.installs?.indices.last else { throw Failure.changed }
                stage.installs?[offset].identity = fetched.identity
                note.personal?[kind.rawValue] = stage
                do { try save(note) }
                catch {
                    try await discardArchive(kind, id, identity: fetched.identity)
                    throw error
                }
                move.fetchedModules[LampExactID(id)] = fetched
                try hook(.installed(id))
                progress.moduleID = nil
            }
            move.renameTimes = { [scan] exported in
                try await renameTimes(scan, paths: paths, server: server, records: records, exported: exported)
            }
        }

        let fetchedIDs = readOnly.filter { !omitted.contains(LampExactID(scan.modules[$0].id)) }
            .map { (scan.modules[$0].id, paths[$0]) }
        scan.modules.removeAll { omitted.contains(LampExactID($0.id)) }
        move.withheldLedger = withheldLedger
        progress.phase = .verifying
        let (report, fingerprint) = try await LampSyncScratchFile.with { file in
            try await move.compare(scan, exporter: .forPass(in: database),
                                   folder: file.deletingLastPathComponent(), snapshot: snapshot, willPlace: willPlace) {
                try takeOutPicture($0, of: kind, note: &note)
            }
        }
        try hook(.checked)
        let total = report.total
        changed = changed || !total.differences.isEmpty
        if total.losesWords {
            // Rows or a library that moved under the comparison say nothing
            // of the rows themselves, so those only try again.
            let unmoved = Result {
                try requireSameStores()
                guard try move.libraryFingerprint(kind) == fingerprint else { throw ClaimChange.library }
                try database.read { try PersonalConversion.Snapshot(kind, in: $0).verifyUnchanged(from: snapshot) }
                guard total.differences[.changedDuringRead] == nil else { throw ClaimChange.modules }
            }
            try await discard()
            let failure = report.modules.first { $0.result.firstPictureMismatch != nil }
                ?? report.modules.first { $0.result.losesWords }
            let message = "Library conversion \(kind.rawValue) differs: \(total.fields(for: kind))\(total.columns)"
            progress.queue(.init(publicText: message, moduleID: failure?.id, path: failure?.result.firstPictureMismatch),
                           to: logBlocker)
            try unmoved.get()
            return (report.differing, exports, snapshot)
        }
        if kind == .devotional, let server, let records = inputs.records {
            try move.keepPublishedPictures(server, records: records, placed: report.placedPictures, willPlace: willPlace) {
                try takeOutPicture($0, of: kind, note: &note)
            }
        }
        finishedPreparation = true
        prepared(kind, since: preparing, modules: paths.count, staged: paths.count, progress: progress)
        if !readOnly.isEmpty { try await phone.load() }
        let form = try backup.flatMap { try self.form(of: report.changedForm, in: $0) }
        let kept = try standIns(for: installed.filter { $0.module.kind == kind }.map(\.module.id), of: kind)
        try hook(.beforeFlip)
        try Task.checkCancellation()
        // What was left out of a file comes back from the server's copy.
        let less = Set(exports.map { LampExactID($0.selection.id) })
        let whole = scan.modules.compactMap { less.contains(LampExactID($0.id)) ? nil : Self.path(of: $0.id, kind) }
        let standIns = try kept.map(\.standIn) + fetchedIDs.compactMap { id, path in
            try move.fetchedModules[LampExactID(id)].map {
                .init(kind: kind, id: id, path: path, digest: $0.digest, settled: source.map { [$0] } ?? [])
            }
        }
        try claim(kind, staged: whole, standIns: standIns, exports: exports, changed: changed, form: form, source: source,
                  generation: generation, progress: progress) { db, records in
            guard try areUnchanged(kept) else { throw ClaimChange.library }
            try PersonalConversion.Snapshot(kind, in: db).verifyUnchanged(from: snapshot)
            guard try LampFileIdentity(regularFileAt: userData).place == stage.destination.place else {
                throw ClaimChange.userData
            }
            if let source, let records {
                for path in paths {
                    let before = inputs.records?.record(path, in: source)
                    let current = records.record(path, in: source)
                    guard (current == nil) == (before == nil),
                          LampExactID.same(recordedRevision(current), recordedRevision(before))
                    else { throw ClaimChange.record }
                }
            }
            guard try move.libraryFingerprint(kind) == fingerprint else { throw ClaimChange.library }
            try verifyExports(exports, of: kind, in: db, source: source, records: records)
            for (id, path) in fetchedIDs {
                guard let fetched = move.fetchedModules[LampExactID(id)],
                      try LampFileIdentity(regularFileAt: fetched.archive) == fetched.identity else {
                    throw ClaimChange.library
                }
                try rebase(path, digest: fetched.digest, in: db)
            }
        }
        return nil
    }

    /// The names of the writings that moved with less than they had, and where
    /// they are as they were.
    private func form(of writings: Set<LampExactID>, in backup: URL) throws -> LibraryExceptions.Form? {
        guard !writings.isEmpty else { return nil }
        let names = try database.read { db in
            try writings.sorted().map { id in
                try String.fetchOne(db, sql: "SELECT NULLIF(title, '') FROM devotional_entries WHERE id = CAST(? AS TEXT)",
                                    arguments: [Data(id.string.utf8)]) ?? id.string
            }
        }
        return .init(names: names, folder: backup.lastPathComponent)
    }

    /// The library had the kind before this store did, by a claim made with a
    /// store since lost. It keeps what it has, and the old store's goes to Set
    /// Aside, so nothing here is replaced or merged on a guess.
    private func keepLibraryKind(
        _ kind: ModuleType, since snapshot: PersonalConversion.Snapshot, server: Server?, note: inout Note, progress: Progress
    ) async throws {
        try await setKindAside(kind, exports: [], since: snapshot, libraryHeld: true, server: server, note: &note, progress: progress)
    }

    /// The store tries this as it opens, and can't say that it failed. Until
    /// it has gone through, a copy of a writing could lack its pictures.
    private func moveOldPictures(of kind: ModuleType) throws {
        if kind == .devotional, holdsRows(of: kind) { try database.moveOldWritingPictures() }
    }

    /// The person's own tap (`openWithout`). Whatever stopped the kind can be
    /// in a row no model can read, so this reads none: the copy is of the rows.
    private func setKindAside(_ kind: ModuleType) async throws {
        try database.conversionGate.begin(kind, endpoint: offlineSource.map(endpoint))
        defer { database.conversionGate.end() }
        let isPersonal = PersonalConversionPreflight.kinds.contains(kind)
        let library = phone.library
        let progress = Progress()
        defer { progress.flush() }
        var libraryHeld: Bool
        if isPersonal {
            try moveOldPictures(of: kind)
            try await takeBackStage(of: kind)
            _ = try await library.editableModules()
            libraryHeld = try PersonalConversion(database: database, library: library).hasPersonalRows(kind)
        } else {
            // Content is whole files, each checked as it went in. They stay.
            libraryHeld = try await installedFiles(library).contains { $0.module.kind == kind }
        }
        var note = try load()
        try await setKindAside(kind, exports: [], since: nil, libraryHeld: libraryHeld, server: nil, note: &note, progress: progress)
        try hook(.committed)
        await notify(kind)
        note = try load()
        note.personal?[kind.rawValue] = nil
        note.entries[kind.rawValue] = nil
        note.finish(kind)
        try save(note)
    }

    /// The last ending: every row and picture of the kind goes to Set Aside,
    /// and the library is claimed as it is.
    private func setKindAside(
        _ kind: ModuleType, exports: [Export], since earlier: PersonalConversion.Snapshot?, libraryHeld: Bool = false,
        server: Server?, note: inout Note, progress: Progress
    ) async throws {
        let source = server?.source ?? offlineSource
        let generation = database.generation
        let move = PersonalConversion(database: database, library: library)
        let userData = library.rootURL.appendingPathComponent("UserData.sqlite")
        var held: (destination: LampFileIdentity, fingerprint: PersonalConversion.LibraryFingerprint)?
        let files = try await installedFiles(library).filter { $0.module.kind == kind }
        // They stay, whoever put them there.
        let kept = try standIns(for: files.map(\.module.id), of: kind)
        if PersonalConversionPreflight.kinds.contains(kind) {
            held = (try LampFileIdentity(regularFileAt: userData), try move.libraryFingerprint(kind))
            guard try move.hasPersonalRows(kind) == libraryHeld else { throw ClaimChange.library }
        } else {
            guard files.isEmpty != libraryHeld else { throw ClaimChange.library }
            if !files.isEmpty { try await phone.load() }
        }
        let snapshot = try earlier.map { earlier in
            let snapshot = try database.read { try PersonalConversion.Snapshot(kind, in: $0) }
            try snapshot.verifyUnchanged(from: earlier)
            return snapshot
        }
        let everything = Selection.everything(of: kind)
        var exports = exports
        if try database.read({ try everything.hasRows(in: $0) }) {
            exports.append(try export(everything, path: nil, server: server, records: nil, note: &note))
        }
        try hook(.keptKind)
        try hook(.beforeFlip)
        try claim(kind, staged: [], standIns: kept.map(\.standIn), exports: exports, libraryHeld: libraryHeld, source: source,
                  generation: generation, progress: progress) { db, records in
            if let snapshot { try PersonalConversion.Snapshot(kind, in: db).verifyUnchanged(from: snapshot) }
            guard try exports.contains(where: { $0.selection.all == true }) || !everything.hasRows(in: db) else {
                throw ClaimChange.modules
            }
            if let held {
                guard try LampFileIdentity(regularFileAt: userData).place == held.destination.place else { throw ClaimChange.userData }
                guard try move.libraryFingerprint(kind) == held.fingerprint else { throw ClaimChange.library }
            }
            guard try areUnchanged(kept) else { throw ClaimChange.library }
            try verifyExports(exports, of: kind, in: db, source: source, records: records)
        }
        progress.queue(.init(publicText: "Library conversion \(kind.rawValue) set aside whole"), to: logBlocker)
    }

    // Only the date of the name can come from a server. A missing date,
    // failed listing or failed fetch leaves the editable record undated.
    private func renameTimes(
        _ scan: PersonalConversionPreflight.Report, paths: [String], server: Server, records: LampSyncFileRecords,
        exported: PersonalConversion.Records
    ) async throws -> [LampExactID: Int64] {
        let candidates = zip(scan.modules, paths).filter { $0.0.role == .editable }
        guard !candidates.isEmpty else { return [:] }
        let folder = scan.kind.libraryFolder + "/"
        let deadline = makeDeadline(from: clock(), after: .seconds(60))
        let listing: [LampSyncRemoteEntry]
        do {
            listing = try await deadline.remote { try await server.storage.list(directory: folder) } ?? []
        } catch {
            try checkCancellation(error)
            return [:]
        }
        var times: [LampExactID: Int64] = [:]
        for (module, path) in candidates {
            try Task.checkCancellation()
            guard let local = exported[LampExactID(module.id)],
                  let revision = recordedRevision(records.record(path, in: server.source)),
                  let file = listing.first(where: { !$0.isDirectory && LampExactID.same(folder + $0.name, path) }),
                  LampSyncConditionalWrite.namesSameRevision(file.revision ?? server.manifest.entry(at: path)?.revision, revision)
            else { continue }
            do {
                times[LampExactID(module.id)] = try await LampSyncScratchFile.with { scratch -> Int64? in
                    let archive = scratch.appendingPathExtension("lamp")
                    guard let body = try await deadline.remote({ try await server.storage.read(path: path, into: archive) }),
                          LampSyncConditionalWrite.namesSameRevision(body.revision, revision) else { return nil }
                    try LampZlib.decompress(fileAt: archive, to: scratch, maximumBytes: LampZlib.largestModule)
                    let meta = try LampPortableModuleInspector.inspect(databaseAt: scratch)
                    guard meta.kind == scan.kind, LampExactID.same(meta.id, module.id) else { return nil }
                    var config = Configuration()
                    config.readonly = true
                    let queue = try DatabaseQueue(path: scratch.path, configuration: config)
                    return try await queue.read { db in
                        // Match the actual export (including its default version).
                        // IS distinguishes an absent field from an empty string.
                        try Int64.fetchOne(db, sql: """
                            SELECT renamed_at FROM module_meta WHERE id = ? AND typeof(renamed_at) = 'integer'
                              AND name COLLATE BINARY IS ? AND description COLLATE BINARY IS ?
                              AND author COLLATE BINARY IS ? AND version COLLATE BINARY IS ?
                            """, arguments: [module.id, local.name, local.description, local.author, local.version])
                    }
                }
            } catch {
                try checkCancellation(error)
            }
        }
        return times
    }
}

extension LibraryConversion {
    static let notMovedFolder = "Not moved"

    private static func backupPrefix(_ kind: ModuleType) -> String { "Before moving \(kind.rawValue) " }

    private static let backupScratchPrefix = ".lamp-conversion-backup-"

    /// Whether a folder in Set Aside is a backup of one kind, named as
    /// `saveBackup` does. One the person renamed or copied is theirs.
    static func isBackup(_ name: String, of kind: ModuleType) -> Bool {
        if name.hasPrefix(backupScratchPrefix) { return UUID(uuidString: String(name.dropFirst(backupScratchPrefix.count))) != nil }
        let prefix = backupPrefix(kind)
        guard name.hasPrefix(prefix) else { return false }
        return name.dropFirst(prefix.count).wholeMatch(of: /\d{4}-\d\d-\d\dT\d\d-\d\d-\d\d\.\d{3}Z/) != nil
    }

    /// The folder it is kept in, an earlier one if that has the same bytes.
    @discardableResult
    static func saveBackup(
        _ folder: URL, kind: ModuleType, in database: ModuleDatabase,
        copyBackup: (URL, URL) throws -> Void = { try FileManager.default.copyItem(at: $0, to: $1) }
    ) throws -> URL {
        let fm = FileManager.default
        let parent = try database.setAsideParent()
        // UTC timestamps sort in creation order. A repeated failed compare
        // needs another backup only if an input or the last copy changed.
        let prefix = Self.backupPrefix(kind)
        let temporaryPrefix = Self.backupScratchPrefix
        let entries = try fm.contentsOfDirectory(at: parent, includingPropertiesForKeys: [.isDirectoryKey])
        for entry in entries where entry.lastPathComponent.hasPrefix(temporaryPrefix) {
            if try entry.resourceValues(forKeys: [.isDirectoryKey]).isDirectory == true {
                try fm.removeItem(at: entry)
            }
        }
        let newest = entries.filter {
            $0.lastPathComponent.hasPrefix(prefix) && (try? $0.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) == true
        }.max { $0.lastPathComponent < $1.lastPathComponent }
        if let newest, fm.contentsEqual(atPath: folder.path, andPath: newest.path) { return newest }
        let format = ISO8601DateFormatter()
        format.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        let stamp = format.string(from: Date()).replacingOccurrences(of: ":", with: "-")
        let name = prefix + stamp
        let target = parent.appendingPathComponent(name, isDirectory: true)
        // Keep private inputs for comparison even if someone opens or
        // replaces a backup in Files. Never overwrite an earlier attempt.
        let temporary = parent.appendingPathComponent(temporaryPrefix + UUID().uuidString, isDirectory: true)
        do {
            try copyBackup(folder, temporary)
            guard fm.contentsEqual(atPath: folder.path, andPath: temporary.path) else { throw Failure.counts }
            try fm.moveItem(at: temporary, to: target)
            return target
        } catch {
            try? fm.removeItem(at: temporary)
            throw error
        }
    }
}

private extension LibraryConversion {
    typealias Selection = ConversionInventory.Selection

    struct Export: Codable {
        let selection: Selection
        let stamp: Selection.Stamp
        let name: String
        let folder: String
        let digest: String
        let path: String?
        let revision: String?
        let agreement: String?
        let rebuilt: Bool
        let editableBook: Bool?
        /// Whether a pass is left to bring the module, if the server has it.
        var returns: Bool?
    }

    func directory(_ url: URL, create: Bool = false) throws {
        if create { try FileManager.default.createDirectory(at: url, withIntermediateDirectories: false) }
        let values = try url.resourceValues(forKeys: [.isDirectoryKey, .isSymbolicLinkKey])
        guard values.isDirectory == true, values.isSymbolicLink != true else { throw Failure.changed }
    }

    func exportParent(_ kind: ModuleType) throws -> URL {
        var url = try database.setAsideParent()
        try directory(url)
        for part in [Self.notMovedFolder, kind.rawValue] {
            url.appendPathComponent(part, isDirectory: true)
            try directory(url, create: !FileManager.default.fileExists(atPath: url.path))
        }
        return url
    }

    // Check every file, including pictures, without following links supplied
    // through Files. Frame the names so different trees cannot hash alike.
    func treeDigest(_ place: URL) throws -> String {
        switch try PathKind(at: place) {
        case .nothing: throw CocoaError(.fileReadNoSuchFile)
        case .file: return "f" + (try fileDigest(place))
        // Where it leads is all there is of it here.
        case .link: return "l" + LibrarySyncPass.digest(try linkText(place))
        case .folder: break
        case .other: throw Failure.changed
        }
        let children = try FileManager.default.contentsOfDirectory(at: place, includingPropertiesForKeys: nil)
        var parts = [String]()
        for child in children.sorted(by: { $0.path.utf8.lexicographicallyPrecedes($1.path.utf8) }) {
            try Task.checkCancellation()
            parts.append(child.lastPathComponent)
            parts.append((try PathKind(at: child) == .folder ? "d" : "") + (try treeDigest(child)))
        }
        return LibrarySyncPass.digest(try JSONEncoder().encode(parts))
    }

    /// Its bytes, as they need not be text.
    private func linkText(_ link: URL) throws -> Data {
        var bytes = [UInt8](repeating: 0, count: Int(PATH_MAX))
        let count = readlink(link.path, &bytes, bytes.count)
        guard count >= 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
        return Data(bytes.prefix(count))
    }

    func pictureSource(_ selection: Selection) throws -> URL? {
        guard let url = selection.all == true ? database.oldPictureFolder(selection.kind) : selection.pictures(in: database.documentsURL)
        else { return nil }
        var cursor = url
        var chain = [URL]()
        let root = database.documentsURL.standardizedFileURL.path
        while cursor.standardizedFileURL.path != root {
            guard cursor.path != "/", chain.count < 4 else { throw Failure.changed }
            chain.append(cursor)
            cursor.deleteLastPathComponent()
        }
        // One that isn't a folder is as far as this goes, and is kept as it is.
        for place in chain.reversed() {
            switch try PathKind(at: place) {
            case .nothing: return nil
            case .folder: continue
            case .file, .link: return place
            case .other: throw Failure.changed
            }
        }
        return url
    }

    // A rebuilt archive is never installed on the way to Files. For personal
    // modules keep the exact rows too, since the portable writer normalizes
    // fields and has no place for pending conflicts or ledger entries.
    private func export(
        _ selection: Selection, path: String?, server: Server?, records: LampSyncFileRecords?,
        editableBook: Bool = false, returns: Bool = false, rebuilt: URL? = nil,
        expected: Selection.Stamp? = nil, note: inout Note
    ) throws -> Export {
        try Task.checkCancellation()
        let kind = selection.kind
        var selection = selection
        let (stamp, name) = try database.read { db in
            try selection.resolveVerse(in: db)
            return (try selection.stamp(in: db), try selection.name(in: db))
        }
        guard expected == nil || expected == stamp, stamp.hasRows else { throw Failure.changed }
        let parent = try exportParent(kind)
        let agreement = (server?.source ?? offlineSource).flatMap { source in
            path.flatMap { records?.record($0, in: source)?.effectiveRevision }
        }
        let member = path.flatMap { server?.manifest.entry(at: $0) }
        func publish(_ destination: URL, digest: String) throws -> Export {
            let receipt = Export(selection: selection, stamp: stamp, name: name, folder: destination.lastPathComponent,
                                 digest: digest, path: path, revision: editableBook ? nil : member?.revision ?? agreement,
                                 agreement: agreement, rebuilt: rebuilt != nil, editableBook: editableBook ? true : nil,
                                 returns: returns ? true : nil)
            if note.exports == nil { note.exports = [:] }
            note.exports?[kind.rawValue]?.removeAll { $0.folder == receipt.folder }
            note.exports?[kind.rawValue, default: []].append(receipt)
            try save(note)
            return receipt
        }
        if let cached = note.exports?[kind.rawValue]?.last(where: {
            $0.stamp == stamp && $0.rebuilt == (rebuilt != nil) && Selection.component($0.folder)
                && $0.selection.all == selection.all && $0.selection.loose == selection.loose
                && LampExactID.same($0.selection.id, selection.id)
                && LampExactID.same($0.selection.item, selection.item)
                && LampExactID.same($0.selection.conflict, selection.conflict)
        }) {
            let folder = parent.appendingPathComponent(cached.folder)
            if (try? treeDigest(folder)) == cached.digest, try picturesMatch(selection, folder: folder) {
                return try publish(folder, digest: cached.digest)
            }
        }
        let id = selection.all == true || selection.loose == true ? name : selection.item ?? selection.conflict ?? selection.id
        let copy = try keep(as: id, in: parent) { scratch, name in
            let archive = scratch.appendingPathComponent(name + ".lamp")
            if let rebuilt {
                try LampZlib.compress(fileAt: rebuilt, to: archive)
                guard try LampZlib.sha256OfDecompressed(fileAt: archive, maximumBytes: LampZlib.largestModule) == fileDigest(rebuilt)
                else { throw Failure.counts }
                try PersonalConversion(database: database, library: library).readOnly(rebuilt) { db in
                    for shape in LampModuleCompiledSchema.tables(for: kind) {
                        guard let table = CompiledModuleLanding.table(shape.table, of: kind)?.destination,
                              let count = stamp.counts[table], try db.tableExists(shape.table) else { continue }
                        guard try Int.fetchOne(db, sql: "SELECT COUNT(*) FROM \(shape.table.quotedDatabaseIdentifier)") == count
                        else { throw Failure.counts }
                    }
                }
            } else {
                try selection.copy(from: storeURL, to: scratch.appendingPathComponent("Rows.sqlite"), expected: stamp)
                if selection.all == true {
                    if PersonalConversionPreflight.kinds.contains(kind) { try archiveModules(of: kind, in: scratch) }
                } else if selection.whole, kind == .notes || kind == .devotional {
                    guard var module = try database.read({ try Module.fetchOne($0,
                        sql: "SELECT * FROM modules WHERE id = CAST(? AS TEXT)", arguments: [Data(selection.id.utf8)]) }),
                        module.type == kind else { throw Failure.changed }
                    module.id = selection.id
                    try write(try self.archive(of: module), to: archive)
                }
            }
            if let pictures = try pictureSource(selection) {
                try copyTree(pictures, to: scratch.appendingPathComponent("Pictures", isDirectory: true))
            }
        }
        return try publish(copy.folder, digest: copy.digest)
    }

    /// Fills a folder out of sight, which checks what it copies there, and
    /// only then gives it a name in Set Aside. A kill can fall between that
    /// and saving the note, so one already there with the same contents is it.
    private func keep(as id: String, in parent: URL, fill: (URL, String) throws -> Void) throws -> (folder: URL, digest: String) {
        let fm = FileManager.default
        let scratch = parent.appendingPathComponent("." + UUID().uuidString, isDirectory: true)
        try directory(scratch, create: true)
        defer { try? fm.removeItem(at: scratch) }
        let safe = Self.fileStem(id)
        try fill(scratch, safe)
        try Task.checkCancellation()
        let digest = try treeDigest(scratch)
        let prefix = safe + " "
        let siblings = try fm.contentsOfDirectory(at: parent, includingPropertiesForKeys: nil)
        if let existing = siblings.first(where: {
            $0.lastPathComponent.utf8.starts(with: prefix.utf8) && (try? treeDigest($0)) == digest
        }) { return (existing, digest) }
        let destination = parent.appendingPathComponent(prefix + Self.stamp(), isDirectory: true)
        try fm.moveItem(at: scratch, to: destination)
        return (destination, digest)
    }

    private static func fileStem(_ id: String) -> String {
        Selection.component(id) && id.utf8.count <= 175 && !id.hasPrefix(".")
            ? id : "Item-" + LibrarySyncPass.digest(Data(id.utf8))
    }

    private static func stamp() -> String {
        let format = ISO8601DateFormatter()
        format.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return format.string(from: Date()).replacingOccurrences(of: ":", with: "-")
    }

    private func copyTree(_ source: URL, to copy: URL) throws {
        let digest = try treeDigest(source)
        try FileManager.default.copyItem(at: source, to: copy)
        guard try treeDigest(copy) == digest else { throw Failure.counts }
    }

    private func write(_ data: Data, to file: URL) throws {
        try data.write(to: file)
        guard try fileDigest(file) == LampSyncContentRevision.digest(for: data) else { throw Failure.counts }
    }

    private func archive(of module: Module) throws -> Data {
        let writer = ModuleSyncManager.forPass(in: database)
        return switch module.type {
        case .notes: try writer.exportNoteModuleToSQLite(module)
        case .devotional: try writer.exportDevotionalModuleToSQLite(module)
        default: try writer.exportHighlightModuleToSQLite(module)
        }
    }

    /// The archives are for importing. The rows beside them are the whole
    /// copy, so one that can't be made must not hold up the others.
    private func addArchive(_ id: String, to folder: URL, _ make: (URL) throws -> Void) throws {
        let file = newArchive(id, in: folder)
        do { try make(file) } catch { try skipArchive(id, at: file, after: error) }
    }

    /// IDs that differ only in case are one name on this volume.
    private func newArchive(_ id: String, in folder: URL) -> URL {
        let stem = Self.fileStem(id)
        var file = folder.appendingPathComponent(stem + ".lamp"), number = 2
        while FileManager.default.fileExists(atPath: file.path) {
            file = folder.appendingPathComponent("\(stem) \(number).lamp")
            number += 1
        }
        return file
    }

    private func skipArchive(_ id: String, at file: URL, after error: Error) throws {
        try? FileManager.default.removeItem(at: file)
        try checkCancellation(error)
        if error is GRDB.DatabaseError || Pause.failure(error).reason == "lowSpace" { throw error }
        logDeferred(.init(publicText: "Library conversion set-aside archive skipped: \(PhoneLibrary.errorCase(error))", moduleID: id))
    }

    private func archiveModules(of kind: ModuleType, in folder: URL) throws {
        let modules = try database.read {
            try Module.fetchAll($0, sql: "SELECT * FROM modules WHERE type = ? ORDER BY id", arguments: [kind.rawValue])
        }
        for module in modules {
            try Task.checkCancellation()
            try addArchive(module.id, to: folder) { try write(try archive(of: module), to: $0) }
        }
    }

    /// Saves what is in a picture's place in the library, and takes it out.
    private func takeOutPicture(_ place: URL, of kind: ModuleType, note: inout Note) throws {
        let fm = FileManager.default, name = place.lastPathComponent
        let digest = try treeDigest(place)
        let copy = try keep(as: name, in: try exportParent(kind)) { scratch, _ in
            let target = scratch.appendingPathComponent(name)
            try fm.copyItem(at: place, to: target)
            guard try treeDigest(target) == digest else { throw Failure.counts }
        }
        note.keep(Aside(name: name, folder: copy.folder.lastPathComponent, personal: true), kind: kind)
        try save(note)
        logProgress(.init(publicText: "Library conversion \(kind.rawValue) set a library picture aside"))
        try hook(.keptFile(name))
        guard try treeDigest(place) == digest else { throw Failure.changed }
        // It leaves whole, so a kill can't leave part of a folder to be saved again.
        let bin = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try fm.moveItem(at: place, to: bin)
        try? fm.removeItem(at: bin)
        try hook(.discardedFile(name))
    }

    func picturesMatch(_ selection: Selection, folder: URL) throws -> Bool {
        let pictures = folder.appendingPathComponent("Pictures")
        guard let original = try pictureSource(selection) else {
            return try PathKind(at: pictures) == .nothing
        }
        guard try PathKind(at: pictures) != .nothing else { return false }
        return try treeDigest(original) == treeDigest(pictures)
    }

    func verifyExports(
        _ exports: [Export], of kind: ModuleType, in db: Database, source: String?, records: LampSyncFileRecords?
    ) throws {
        guard try exports.contains(where: \.selection.sweeps) || !Selection.rest(of: kind).hasRows(in: db) else { throw Failure.changed }
        for copy in exports {
            let folder = try exportParent(copy.selection.kind).appendingPathComponent(copy.folder)
            guard try copy.selection.stamp(in: db) == copy.stamp, try treeDigest(folder) == copy.digest else {
                throw Failure.changed
            }
            guard try picturesMatch(copy.selection, folder: folder) else { throw Failure.changed }
            if let source, let path = copy.path {
                guard LampExactID.same(records?.record(path, in: source)?.effectiveRevision, copy.agreement)
                else { throw ClaimChange.record }
            }
        }
    }

    private func remember(
        _ exports: [Export], standIns: [LibraryExceptions.StandIn], kind: ModuleType, changed: Bool,
        form: LibraryExceptions.Form?, libraryHeld: Bool, source: String?, in db: Database
    ) throws {
        var journal = try load()
        // What the person has since taken out of Set Aside isn't listed.
        let asides = try (journal.asides?[kind.rawValue] ?? []).filter { aside in
            try PathKind(at: exportParent(kind).appendingPathComponent(aside.folder)) == .folder
        }
        // A removal waiting to go out can be of a module put back since. None
        // may delete a server's copy of one the store still has, or of what
        // goes to Set Aside with no module to say whose it was.
        let swept = exports.contains(where: \.selection.sweeps)
        let registered = Set(try ConversionInventory.registryOwners(in: db).filter { ($0["type"] as String) == kind.rawValue }.flatMap { row in
            [Self.path(of: row.exactID("id").string, kind), (row["file_path"] as String?).map { "\(kind.libraryFolder)/\($0)" }]
                .compactMap { $0.map { NotesSyncSnapshot.currentPath($0).string } }
        })
        let held = try Row.fetchAll(db, sql: "SELECT source, path FROM sync_pending_manifest_changes WHERE change = 'delete'").filter { row in
            let path = NotesSyncSnapshot.currentPath(row["path"]).string
            return registered.contains(path) || swept && ConversionInventory.holds(path, of: kind)
        }
        // Of a claim made before, with a store since lost, there can be a list.
        let earlier = try exceptionDefaults.map { try LibraryExceptions.load($0).standIns(of: kind) } ?? []
        guard !exports.isEmpty || !asides.isEmpty || !held.isEmpty || changed || form != nil || !standIns.isEmpty
            || !earlier.isEmpty else { return }
        guard let defaults = exceptionDefaults else { throw Failure.incomplete }
        var state = try LibraryExceptions.load(defaults)
        state.setStandIns(standIns, of: kind)
        if let form { state.form = form } else if changed { state.changed.insert(kind) }
        func list(_ item: LibraryExceptions.Item) {
            guard !state.items.contains(where: { $0.kind == kind && $0.folder == item.folder }) else { return }
            state.items.append(item)
        }
        for aside in asides { list(.init(name: aside.name, kind: kind, folder: aside.folder, personal: aside.personal)) }
        for row in held { state.protectRemoval(source: row["source"], path: row["path"]) }
        for copy in exports {
            let all = copy.selection.all == true
            list(.init(name: copy.name, kind: kind, folder: copy.folder,
                       personal: copy.selection.sweeps && PersonalConversionPreflight.kinds.contains(kind) ? true : nil,
                       whole: all ? true : nil, libraryHeld: all && libraryHeld ? true : nil, returns: copy.returns))
            guard copy.selection.whole, let path = copy.path else { continue }
            func withhold(_ endpoint: String, _ revision: String?) {
                guard revision != nil || copy.editableBook == true else { return }
                state.withheld.insert(.init(source: endpoint, path: path, revision: copy.editableBook == true ? nil : revision))
            }
            if let source { withhold(source, copy.revision) }
            // A revision from Devotionals/ does not identify the Writing/ file.
            let rows = try Row.fetchAll(db, sql: """
                SELECT source, COALESCE(pending_revision, last_revision) AS revision, 0 AS queued
                FROM sync_file_records WHERE path = ?
                UNION ALL SELECT source, revision, 1 FROM sync_pending_manifest_changes
                WHERE path = ? ORDER BY queued
                """, arguments: [path, path])
            var seen = Set<LampExactID>()
            if let source { seen.insert(LampExactID(source)) }
            for row in rows {
                let other: String = row["source"]
                guard seen.insert(LampExactID(other)).inserted else { continue }
                withhold(other, row["revision"])
            }
        }
        let data = try JSONEncoder().encode(state)
        // The last claim's list, if any, is in `state`. It has to be on disk
        // before its own journal goes, as this claim may yet fail.
        if journal.publication != nil { defaults.synchronize() }
        journal.publication = try Publication(kind: kind, owner: LampFileIdentity(regularFileAt: storeURL), data: data)
        try save(journal)
        db.afterNextTransaction(onCommit: { _ in defaults.set(data, forKey: LibraryExceptions.key) })
    }
}

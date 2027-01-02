//
//  SyncCoordinator.swift
//  Lamp Bible
//
//  Created by Claude on 2025-01-17.
//

import Foundation
import Combine
import LampCore
import LampModuleKit
import os

// MARK: - Sync Coordinator

/// Central coordinator for sync operations.
/// Manages sync backend selection (iCloud Drive or WebDAV) and delegates
/// actual sync work to ModuleSyncManager with the appropriate storage provider.
///
/// The abstraction layer is designed to allow CloudKit per-record sync to be
/// added in the future without major refactoring.
@MainActor
class SyncCoordinator: ObservableObject {
    // MARK: - Singleton

    static let shared = SyncCoordinator(database: .shared, userDatabase: .shared)

    // MARK: - Published State

    @Published private(set) var syncState: SyncState = .idle
    /// The library at the active endpoint was kept only by this device and
    /// can move to the new sync, once the person agrees. Nothing syncs until
    /// it has moved.
    @Published private(set) var libraryMovable = false
    /// Asking about the move now. Asked once a launch: after Not Now,
    /// Settings keeps the offer rather than every sync asking again.
    @Published var libraryMoveOffered = false
    private var libraryMoveAsked = false
    /// A device on a Lamp Bible older than 1.2.0 is still writing to a library
    /// that has moved to the new sync, and nothing it does is seen.
    @Published var olderDeviceSyncing = false
    /// The library at the active endpoint is still in the earlier shape, kept
    /// by a Mac that has not moved it yet. Nothing syncs until it does.
    @Published var libraryAwaitingMove = false
    @Published private(set) var moveProgress: MoveProgress?
    var conversionPause: String? { moveProgress?.notice(at: .now) }

    // A complete pass records the first revision. Until then only an
    // earlier library waits for consent or a move on the Mac.
    var shouldTryFirstPass: Bool { !libraryAwaitingMove && !libraryMovable }

    // Claimed libraries no longer use conversion's back-off. Leave a
    // manual sync free to retry as soon as the person makes room.
    private var copyRetry: (until: ContinuousClock.Instant, seconds: Int)?
    @Published private(set) var copyPause: String?

    /// With `stopsSync` false, only the files the message names are waiting.
    func copyingFinished(source: String, message: String?, stopsSync: Bool = true, started: ContinuousClock.Instant,
                         now: ContinuousClock.Instant = .now) {
        guard LampExactID.same(source, moveSource.withLock({ $0 })) else { return }
        if copyPause != message { copyPause = message }
        guard message != nil, stopsSync else { copyRetry = nil; return }
        // A forced pass may have waited for the server past the deadline.
        guard copyDue(at: started) else { return }
        let seconds = min(3600, (copyRetry?.seconds ?? 30) * 2)
        copyRetry = (now + .seconds(seconds), seconds)
    }

    func copyDue(at now: ContinuousClock.Instant) -> Bool {
        copyRetry.map { now >= $0.until } ?? true
    }

    func moveDue(at now: ContinuousClock.Instant = .now) -> Bool {
        // A claimed library can still wait for its bundle to be back.
        moveProgress?.isDue(at: now) != false && (!database.isSyncClaimed || shouldTryFirstPass && copyDue(at: now))
    }

    func setMove(_ next: MoveProgress?, source: String?) {
        if moveProgress != next { moveProgress = next }
        // Nothing can be moved at a server whose library isn't there.
        if source == nil || next?.awaitsBundle == true { hideEarlierLibrary() }
        if next == nil {
            for key in storedPauses.keys { clearPause(source: key) }
            return
        }
        guard let source else { return }
        guard let message = next?.notice() else {
            clearPause(source: source)
            return
        }
        if failedChecks[source] != message { libraryCheckFailed(source: source, reason: message) }
        var pauses = storedPauses
        if pauses[source] != message {
            pauses[source] = message
            checkDefaults.set(pauses, forKey: Self.pausesKey)
        }
    }

    func earlierLibrary(at source: String, phone: Bool?) {
        guard database.isSyncClaimed, LampExactID.same(source, moveSource.withLock({ $0 })) else { return }
        // Either answer ends a wait for the bundle, or what an earlier launch said of it.
        if moveProgress?.awaitsBundle ?? (storedPauses[source] != nil) { setMove(nil, source: source) }
        if let phone { showEarlierLibrary(phone: phone) } else { hideEarlierLibrary() }
    }

    private func hideEarlierLibrary() {
        if libraryMovable { libraryMovable = false }
        if libraryAwaitingMove { libraryAwaitingMove = false }
        if libraryMoveOffered { libraryMoveOffered = false }
    }

    private func showEarlierLibrary(phone: Bool) {
        libraryMovable = phone
        libraryAwaitingMove = !phone
        if !phone && libraryMoveOffered { libraryMoveOffered = false }
        if phone && !libraryMoveAsked {
            libraryMoveAsked = true
            libraryMoveOffered = true
        }
    }

    /// Pictures the notes name that neither this device nor the server holds,
    /// by library path. The notes sync all the same; on other devices these
    /// show as missing until the file is back here.
    @Published private(set) var unsuppliedAttachments: [String] = []
    /// Writings whose words here the last pass couldn't send, each over a
    /// picture link or list (core's `heldWritings`). A pass that doesn't
    /// finish leaves them, and a change of server or a wipe takes them away.
    @Published private(set) var heldWritings: [LampWritingPictureFault] = []
    /// What to say of changes here that wait for another device's copy to
    /// arrive (core's `lateCopies`), kept and taken away as those are.
    @Published private(set) var lateCopies: String?
    private var anotherPass: (until: ContinuousClock.Instant, wait: Duration)?
    /// When the poll may next make a pass, the last having ended beside
    /// copies iCloud keeps of the bundle. Apart from `anotherPass`, whose
    /// wait can have grown to half an hour over something else.
    private var besideCopies: (until: ContinuousClock.Instant, wait: Duration)?
    /// The time, for a test to set.
    var clock: () -> ContinuousClock.Instant = { .now }

    /// Takes what core's part of a pass at `source` left waiting, before the
    /// decks come down, which can take minutes.
    func passFinished(at source: String, held: [LampWritingPictureFault], lost: Set<LostPictures.Picture> = [],
                      unsupplied: [String] = [], lateCopies late: String? = nil) {
        // One that ended as the server changed says nothing of the new one.
        guard LampExactID.same(source, moveSource.withLock({ $0 })) else { return }
        if heldWritings != held { heldWritings = held }
        if lateCopies != late { lateCopies = late }
        if unsuppliedAttachments != unsupplied { unsuppliedAttachments = unsupplied }
        database.lostPictures.replace(with: lost)
        besideCopies = nil
    }

    /// Settles, once all of a pass at `source` is done, whether it needs
    /// another. That is no failure: the poll makes one after two minutes, then
    /// waits twice as long each time, up to half an hour. The poll stops while
    /// Lamp is in the background, so this never wakes it there.
    func settleAnotherPass(at source: String, isOwed: Bool, now: ContinuousClock.Instant = .now) {
        guard LampExactID.same(source, moveSource.withLock({ $0 })) else { return }
        if isOwed { oweAnotherPass(at: source, now: now) } else { anotherPass = nil }
    }

    /// Has the poll make another pass, though no revision moves and nothing
    /// here waits to be sent. One already owed keeps its time and its wait,
    /// and only a pass that finishes settles it (`settleAnotherPass`).
    func oweAnotherPass(at source: String, now: ContinuousClock.Instant = .now) {
        guard LampExactID.same(source, moveSource.withLock({ $0 })), anotherPass == nil else { return }
        let wait = Duration.seconds(LampSyncFilePlan.firstRetryInterval)
        anotherPass = (now + wait, wait)
    }

    /// A pass at `source` ended beside copies iCloud keeps of the bundle. One
    /// that combines them can meet another, as from a device doing the same.
    /// The bundle has moved by then, so the poll would write it twice more
    /// every 30 seconds while the library never synced. So the poll waits
    /// twice as long each time, up to eight minutes, until a pass finishes
    /// (`passFinished`). The pass an edit asks for, or the person, goes ahead,
    /// and one that ends here too leaves the wait as it is.
    func endedBesideCopies(at source: String, now: ContinuousClock.Instant = .now) {
        guard LampExactID.same(source, moveSource.withLock({ $0 })), !waitsBesideCopies(at: now) else { return }
        let wait = min(.seconds(480), besideCopies.map { $0.wait * 2 } ?? .seconds(30))
        besideCopies = (now + wait, wait)
    }

    /// Whether the poll is to make no pass, nor ask the server anything.
    func waitsBesideCopies(at now: ContinuousClock.Instant) -> Bool {
        besideCopies.map { now < $0.until } ?? false
    }

    /// Whether the poll should try the copies again now, whatever it would
    /// find to do. That pass does for another one owed by now as well.
    func claimPassBesideCopies(at now: ContinuousClock.Instant) -> Bool {
        guard besideCopies != nil, !waitsBesideCopies(at: now) else { return false }
        _ = claimAnotherPass(at: now)
        return true
    }

    /// Whether the poll should make that other pass now, and if so takes it:
    /// the longer wait starts here, so a pass that fails doesn't repeat at
    /// every poll.
    func claimAnotherPass(at now: ContinuousClock.Instant = .now) -> Bool {
        guard let due = anotherPass, now >= due.until else { return false }
        let wait = min(.seconds(LampSyncFilePlan.probeRetryInterval), due.wait * 2)
        anotherPass = (now + wait, wait)
        return true
    }

    private func forgetLastPass() {
        if !heldWritings.isEmpty { heldWritings = [] }
        if lateCopies != nil { lateCopies = nil }
        database.lostPictures.replace(with: [])
        if !unsuppliedAttachments.isEmpty { unsuppliedAttachments = [] }
        anotherPass = nil
        besideCopies = nil
    }

    /// Modules this device holds that the last pass to reach each library
    /// did not find there, by library source and then path, with why (core's
    /// `LampSyncFilePlan.missing`). The Module Manager marks them; nothing
    /// deletes them, since absence is no evidence of a deletion. Kept across
    /// launches, and replaced by each pass that reaches the library.
    @Published private(set) var missingModules: [String: [String: MissingModule.Cause]] = [:]
    /// The module each missing path is held as here, by source and path,
    /// where the pass knew it.
    private(set) var missingModuleIDs: [String: [String: String]] = [:]
    /// The libraries, by source, whose last sync never got as far as
    /// checking their files (not connected, signed out, the server down),
    /// with why. A sync that checked them and then failed over one file
    /// leaves its library out: its report of what is missing is fresh. Kept
    /// across launches with the reports, so a stale report never reads as
    /// confirmed.
    @Published private var failedChecks: [String: String] = [:]

    var uncheckedLibraries: [String: String] {
        failedChecks
    }
    /// Libraries a pass now running has checked the files of.
    private var checkedThisPass: Set<String> = []
    // A scheduled pass can overlap a provider edit. The move is made for
    // the server it began with.
    let moveSource = OSAllocatedUnfairLock(initialState: String?.none)
    @Published private(set) var settings: SyncSettings {
        willSet {
            showsProvider = true
            let source = LibraryConversionPreflight.librarySource(for: newValue)
            let changed = moveSource.withLock { current in
                defer { current = source }
                return !LampExactID.same(current, source)
            }
            if changed {
                copyRetry = nil
                copyPause = nil
                forgetLastPass()
                setMove(database.isSyncClaimed ? nil : .due, source: nil)
                libraryMoveAsked = false
            }
        }
    }

    // MARK: - Storage Provider

    /// The active storage provider (iCloud Documents or WebDAV)
    private var storage: ModuleStorage?
    private var backendRecoveryError: Error? {
        didSet {
            let notice = (backendRecoveryError as? WipeUnfinished)?.errorDescription
            if wipeNotice != notice { wipeNotice = notice }
        }
    }
    /// What a wipe still has to do, while it keeps sync off.
    @Published private(set) var wipeNotice: String?
    /// A change of server is waiting for the pass at the one being left.
    /// `stopWaitingForPass` can still call it off.
    @Published private(set) var isWaitingForPass = false
    private var serverChange: (ticket: UUID, calledOff: Bool, endsPasses: Bool)?
    /// A change of server is ending the passes at the one being left.
    var endsPasses: Bool { serverChange?.endsPasses == true }
    private var backendTransitionInProgress = false
    private var syncOperationInProgress = false
    /// Something asked for a pass while one ran, which may have read before
    /// the change it's for: one more follows it.
    private var syncAgainAfterPass = false

    struct SyncSession {
        let storage: ModuleStorage
        let backend: SyncBackend
    }

    // MARK: - Dependencies

    let checkDefaults: UserDefaults
    private let database: ModuleDatabase
    private let userDatabase: UserDatabase
    /// Holds the pass gate a change of server takes.
    private(set) lazy var manager = ModuleSyncManager.forPass(in: database)
    private var checkedLegacyJournal = false
    /// Whether `settings` is anyone's choice yet.
    private var showsProvider = false
    #if DEBUG
    /// For a test to refuse a read of the saved provider.
    @TaskLocal nonisolated static var readingSettings: (@Sendable () throws -> Void)?
    /// For a test to refuse a read of the switch's record.
    @TaskLocal nonisolated static var readingSwitch: (@Sendable () throws -> Void)?
    /// For a test to stop a switch's wipe where it says.
    @TaskLocal nonisolated static var wipeReached: (@Sendable (ModuleDatabase.WipeStep) async throws -> Void)?
    #endif
    private(set) var launchTask: Task<Void, Never>?
    private var wiped: AnyCancellable?

    // MARK: - Initialization

    init(database: ModuleDatabase, userDatabase: UserDatabase, defaults: UserDefaults = .standard) {
        checkDefaults = defaults
        missingModules = Self.storedMissingModules(defaults)
        missingModuleIDs = defaults.dictionary(forKey: Self.missingModuleIDsKey) as? [String: [String: String]] ?? [:]
        failedChecks = defaults.dictionary(forKey: Self.uncheckedLibrariesKey) as? [String: String] ?? [:]
        defaults.removeObject(forKey: "LibrarySync.pendingMoves.v1")
        self.database = database
        self.userDatabase = userDatabase
        settings = .default
        setMove(database.isSyncClaimed ? nil : .due, source: nil)
        wiped = NotificationCenter.default.publisher(for: .personalDataWiped, object: database).sink { [weak self] _ in
            MainActor.assumeIsolated { self?.forgetLastPass() }
        }
        launchTask = Task { await loadProvider() }
    }

    private func loadProvider() async {
        let storedSettings: SyncSettings?
        do {
            if let recovered = try await recoverSwitch() {
                storedSettings = recovered
            } else {
                storedSettings = try await savedSettings()
            }
        } catch {
            // Resolving a choice that wasn't read would save over it.
            if backendRecoveryError == nil { backendRecoveryError = error }
            print("[SyncCoordinator] Backend recovery pending: \(error)")
            return
        }
        let shouldInspectICloud = LegacySyncBackendResolver.requiresICloudInspection(
            storedSettings: storedSettings,
            isExistingInstallation: userDatabase.databaseExistedAtLaunch
        )
        let resolvedSettings = LegacySyncBackendResolver.resolve(
            storedSettings: storedSettings,
            iCloudContentState: shouldInspectICloud
                ? ICloudModuleStorage.shared.probeExistingContent()
                : .empty,
            isExistingInstallation: userDatabase.databaseExistedAtLaunch
        )
        self.settings = resolvedSettings

        // Persist the one-time resolution so future launches never reinterpret it.
        if !(storedSettings?.backendSelectionWasExplicit ?? false) {
            do {
                try await Task.detached { [userDatabase] in try userDatabase.saveSyncSettings(resolvedSettings) }.value
                print("[SyncCoordinator] Resolved legacy backend: \(resolvedSettings.backend)")
            } catch {
                print("[SyncCoordinator] Failed to persist resolved backend: \(error)")
            }
        }

        configureStorage()
    }

    // MARK: - Configuration

    #if DEBUG
    /// Takes the saved provider as a change of provider would, for a test
    /// that switches it without a server to switch to.
    func takeSavedSettings() async {
        let saved = await Task.detached { [userDatabase] in userDatabase.getSyncSettings() }.value
        if let saved { settings = saved }
        configureStorage()
    }
    #endif

    /// The Keychain's password is the app's own server's, and goes to no
    /// server but the one it was given for.
    private var savedPassword: String? {
        guard database.isAppDatabase, let address = settings.webdavURL else { return nil }
        return WebDAVKeychain().read()?.password(forSavedAddress: address)
    }

    /// Hosted tests share the app's container, so there the app's own library
    /// never reaches its server. A fixture's still does.
    private var isHeldOffline: Bool {
        database.isAppDatabase && ProcessInfo.processInfo.environment["XCTestConfigurationFilePath"] != nil
    }

    /// Configure storage provider based on current settings
    func configureStorage() {
        guard backendRecoveryError == nil && !backendTransitionInProgress && !isHeldOffline else {
            storage = nil
            return
        }
        switch settings.backend {
        case .icloudDrive:
            storage = ICloudModuleStorage.shared

        case .webdav:
            // Configure WebDAV storage with user settings
            if let urlString = settings.webdavURL,
               let baseURL = URL(string: urlString) {
                storage = WebDAVModuleStorage(
                    baseURL: baseURL,
                    username: settings.webdavUsername,
                    password: savedPassword
                )
            } else {
                storage = nil
            }

        case .none:
            storage = nil
        }
    }

    /// Where a wipe keeps the writings' files until it has committed or been
    /// undone. What is here is Lamp's because of where it is: nothing else
    /// writes here, and Files doesn't show it. The same place before and
    /// after the sync claim.
    nonisolated static func wipeSetAside(inLibraryAt root: URL) -> URL {
        root.appendingPathComponent(".lamp-wipe-set-aside", isDirectory: true)
    }

    /// A folder of the writings' files, set aside while a switch that
    /// discards them commits: put back if it didn't, removed once it did. A
    /// pass looks only in the live folders, so none goes up to the new
    /// endpoint meanwhile.
    private struct WritingFolder {
        let live: URL
        let setAside: URL
        /// Puts what's set aside back beside files written since.
        let merge: @MainActor (URL) throws -> Void
    }

    // A pending provider transition blocks the claim until recovery finishes,
    // so the roots needn't be pinned, which would block it after.
    private static func writingFolders(in database: ModuleDatabase, fromEarlierBuild: Bool = false) -> [WritingFolder] {
        let roots = database.readRoots
        let documents = roots.documentStore.rootURL, reviews = roots.reviewStore
        if fromEarlierBuild {
            // It set aside nothing else.
            let beside = documents.deletingLastPathComponent()
                .appendingPathComponent("WritingWorkspaces-discarding", isDirectory: true)
            return [WritingFolder(live: documents, setAside: beside) { try mergeDocuments($0, into: documents) }]
        }
        let place = wipeSetAside(inLibraryAt: database.phone.library.rootURL)
        return [
            WritingFolder(live: documents, setAside: place.appendingPathComponent("WritingWorkspaces", isDirectory: true)) {
                try mergeDocuments($0, into: documents)
            },
            WritingFolder(
                live: reviews.directoryURL, setAside: place.appendingPathComponent("WritingReview", isDirectory: true)
            ) { try mergeReviews($0, into: reviews) }
        ]
    }

    /// Puts back what a switch being undone set aside. Throws where any stays
    /// there, and the switch's record then stays too, to say it goes back.
    /// One that can't doesn't hold up the others.
    private static func putBack(_ folders: [WritingFolder]) throws {
        let files = FileManager.default
        var failure: Error?
        for folder in folders where isThere(folder.setAside) {
            do {
                if files.fileExists(atPath: folder.live.path) {
                    try folder.merge(folder.setAside)
                    try files.removeItem(at: folder.setAside)
                } else {
                    try files.moveItem(at: folder.setAside, to: folder.live)
                }
            } catch { failure = failure ?? error }
        }
        if let failure { throw failure }
    }

    /// Removes what a committed wipe set aside. One that won't go keeps sync
    /// off and holds up nothing else.
    private static func removeSetAsides(in database: ModuleDatabase) throws {
        let files = FileManager.default, place = wipeSetAside(inLibraryAt: database.phone.library.rootURL)
        guard isThere(place) else { return }
        var failure: Error?
        do {
            for item in try files.contentsOfDirectory(at: place, includingPropertiesForKeys: nil) {
                do { try files.removeItem(at: item) } catch { failure = failure ?? error }
            }
            if failure == nil { try files.removeItem(at: place) }
        } catch { failure = error }
        if let failure { throw WipeUnfinished(underlying: failure, erased: true) }
    }

    /// A place that can't be checked counts: what is there may hold the only
    /// copy, or be one a wipe said was gone.
    private static func isThere(_ url: URL) -> Bool {
        do {
            _ = try FileManager.default.attributesOfItem(atPath: url.path)
            return true
        } catch CocoaError.fileReadNoSuchFile { return false } catch { return true }
    }

    private static func mergeReviews(_ setAside: URL, into reviews: LampWritingReviewStore) throws {
        let files = FileManager.default
        for file in try files.contentsOfDirectory(at: setAside, includingPropertiesForKeys: nil) {
            let destination = reviews.directoryURL.appendingPathComponent(file.lastPathComponent)
            guard files.fileExists(atPath: destination.path) else {
                try files.moveItem(at: file, to: destination)
                continue
            }
            // A copy's name would detach these marks from their writing.
            let data = try Data(contentsOf: file)
            let path = "\(LampSyncFolderLayout.writingReviewDirectory)/\(file.lastPathComponent)"
            guard let place = LampWritingDocumentReview.place(
                of: path, record: try? LampWritingReview.decoded(from: data)
            ) else { throw LampWritingReviewStore.StoreError.notThisDocument }
            try reviews.takeIn(downloaded: data, writingID: place.writingID, document: place.document)
            try files.removeItem(at: file)
        }
    }

    private static func mergeDocuments(_ setAside: URL, into documents: URL) throws {
        let fileManager = FileManager.default
        // Written to since, as a save can be: each set-aside file put back
        // beside what's there, under a copy's name where the name is taken.
        let device = LibrarySyncPass.deviceName
        for folder in try fileManager.contentsOfDirectory(at: setAside, includingPropertiesForKeys: nil) {
            let target = documents.appendingPathComponent(folder.lastPathComponent, isDirectory: true)
            try fileManager.createDirectory(at: target, withIntermediateDirectories: true)
            for file in try fileManager.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil) {
                var destination = target.appendingPathComponent(file.lastPathComponent)
                if fileManager.fileExists(atPath: destination.path) {
                    let name = LampWritingWorkspaceLayout.keptCopyName(
                        of: file.lastPathComponent, device: device, at: Date(),
                        taken: { fileManager.fileExists(atPath: target.appendingPathComponent($0).path) }
                    )
                    destination = target.appendingPathComponent(name)
                }
                try fileManager.moveItem(at: file, to: destination)
            }
        }
    }

    /// The new row wins if a kill left both. Keep the decoded choice
    /// available for display even if the carry fails. Retire the old row
    /// before recovering so it can never trigger a second recovery.
    ///
    /// The provider a switch that stopped ends on, or nil with none pending.
    private func recoverSwitch() async throws -> SyncSettings? {
        var pending: UserDatabase.BackendTransition?
        do {
            pending = try await pendingSwitch()
            // From launch too, before anything here can be saved, and before
            // anything else that can fail.
            if pending?.phase == .erasing { Self.setDoor(from: .erasing, of: database, manager: manager) }
            if !checkedLegacyJournal {
                if pending == nil,
                   let previous = try await Task.detached(operation: { [database] in try database.legacyBackendTransition() }).value {
                    pending = .init(previous: previous, isFromEarlierBuild: true)
                    try await Task.detached { [userDatabase] in
                        try userDatabase.prepareBackendTransition(previousSettings: previous, phase: nil)
                    }.value
                }
                if pending != nil {
                    try await Task.detached { [database] in try database.clearLegacyBackendTransition() }.value
                }
            }
            checkedLegacyJournal = true
            guard let pending else {
                Self.setDoor(from: nil, of: database, manager: manager)
                try Self.removeSetAsides(in: database)
                return nil
            }
            guard pending.phase == .asked else {
                try await Self.finishWipe(in: database, manager: manager, removingCopies: removeCopies)
                return try await savedSettings() ?? .default
            }
            try await undoSwitch(pending)
            return pending.previous
        } catch is UserDatabase.BackendTransition.UnknownPhase {
            // It says there was a wipe. One that can't be read at all says
            // nothing, and the door stays as it is.
            Logger().error("Unknown provider switch phase: nothing personal can be saved")
            database.personalWrites.leaveUnfinished()
            throw await stopSync(nil, reached: nil, error: WipeUnfinished(
                underlying: UserDatabase.BackendTransition.UnknownPhase(), erased: false
            ))
        } catch {
            // Finishing a wipe can clear the journal before something fails.
            var phase = pending?.phase
            if pending != nil {
                do {
                    phase = try await pendingSwitch()?.phase
                    Self.setDoor(from: phase, of: database, manager: manager)
                } catch {}
            } else if !(error is WipeUnfinished) {
                Logger().error("""
                    Provider switch journal not read, saves held=\(self.database.personalWrites.isShut) \
                    (\(PhoneLibrary.errorCase(error), privacy: .public))
                    """)
            }
            // A persisted target is never usable until recovery succeeds
            // (`pendingMarkerSuspendsNewBackend`).
            throw await stopSync(pending, reached: phase, error: error)
        }
    }

    /// The record of a switch that wipes this device, nil once it has ended.
    private static func pendingSwitch(
        in user: @escaping @Sendable () -> UserDatabase
    ) async throws -> UserDatabase.BackendTransition? {
        #if DEBUG
        try readingSwitch?()
        #endif
        return try await Task.detached { try user().backendTransition() }.value
    }

    private func pendingSwitch() async throws -> UserDatabase.BackendTransition? {
        try await Self.pendingSwitch(in: { [userDatabase] in userDatabase })
    }

    private var leftovers: WipeLeftovers { WipeLeftovers(database: database, defaults: checkDefaults) }

    /// What a wipe would leave that the person is told of before one.
    func wipeKeeps() async -> WipeLeftovers.Kept { await leftovers.kept() }

    /// Whether the last wipe left older copies it meant to remove. They stay.
    private(set) var wipeLeftCopies = false

    private func removeCopies() async { wipeLeftCopies = await !leftovers.remove() }

    /// The door follows the switch's record, wherever that is read: shut
    /// while an erase may still take what's saved, and open once it has ended
    /// or been taken back. A record that can't be read moves nothing. Making
    /// a manager opens the library, which a launch with nothing to recover
    /// must not do.
    private static func setDoor(
        from phase: UserDatabase.BackendTransition.Phase?, of database: ModuleDatabase,
        manager: @autoclosure () -> ModuleSyncManager
    ) {
        let door = database.personalWrites
        switch phase {
        case .erasing: door.leaveUnfinished()
        case .asked: if door.isShut { door.reopen() }
        // Only the wipe's end clears the record of an erase. With the door
        // open that has been seen to, or there was none.
        case nil: if door.isShut { commitWipe(of: database, manager: manager()) }
        }
    }

    /// Takes back a switch that erased nothing. The folders set aside go back
    /// before a save can reach the ones in use. Where they can't, saves go on
    /// all the same, and the record stays for recovery to try again.
    private func undoSwitch(_ pending: UserDatabase.BackendTransition) async throws {
        let folders = Self.writingFolders(in: database, fromEarlierBuild: pending.isFromEarlierBuild)
        let restored = Result { try Self.putBack(folders) }
        Self.setDoor(from: .asked, of: database, manager: manager)
        try restored.get()
        try await Task.detached { [userDatabase] in
            try userDatabase.clearPendingBackendTransition(restoring: true)
        }.value
    }

    /// The provider saved here, nil with none. One that can't be read is
    /// neither that nor Local Only, so whoever asks keeps what is shown.
    private func savedSettings() async throws -> SyncSettings? {
        #if DEBUG
        try Self.readingSettings?()
        #endif
        return try await Task.detached { [userDatabase] in try userDatabase.savedSyncSettings() }.value
    }

    /// Keeps sync off until recovery succeeds, showing the provider it will
    /// end on. `pending` is the switch's record, nil with none or one that
    /// can't be read, and `phase` how far it says the switch is now. The error
    /// to report is `error`, with what it leaves undone.
    private func stopSync(
        _ pending: UserDatabase.BackendTransition?, reached phase: UserDatabase.BackendTransition.Phase?, error: Error
    ) async -> Error {
        var reported = error
        storage = nil
        let isShut = database.personalWrites.isShut
        if let pending, pending.phase == .asked, phase != .erasing {
            settings = pending.previous
        } else if !(error is WipeUnfinished) {
            if pending == nil, let known = backendRecoveryError as? WipeUnfinished {
                // A failed read says nothing new of it.
                reported = known
            } else if pending != nil || isShut {
                reported = WipeUnfinished(underlying: error, erased: !isShut)
            }
        }
        if reported is WipeUnfinished {
            // At launch nothing is shown yet, and the provider being left
            // is what was.
            do { settings = try await savedSettings() ?? .default } catch {
                if let pending, !showsProvider { settings = pending.previous }
            }
        }
        backendRecoveryError = reported
        return reported
    }

    // A settings edit can arrive during a pass. Serialize only the local
    // provider operations across their awaits, never the network pass.
    private var providerWork: Task<Void, Error>?

    private func withRecoveredProvider(_ work: @escaping @MainActor () async throws -> Void = {}) async throws {
        let previous = providerWork
        let next = Task {
            if let previous { _ = await previous.result }
            try await recoverPendingBackendTransition()
            try await work()
        }
        providerWork = next
        try await next.value
    }

    private func recoverPendingBackendTransition() async throws {
        if let recovered = try await recoverSwitch() {
            settings = recovered
        } else if let backendRecoveryError {
            guard let saved = try await savedSettings() else { throw backendRecoveryError }
            settings = saved
        } else { return }
        backendRecoveryError = nil
        configureStorage()
    }

    // MARK: - Changing Servers

    /// Every change of server commits with the pass gate held. A pass gathers
    /// what it sends as it goes, so one still running at the server being
    /// left would send it what's written after the change.
    ///
    /// The pass is ended, and waited for as it lets go: a server that never
    /// answers would hold the change up for as long as it liked. Everything
    /// stays here, so the next pass anywhere sends what this one didn't.
    /// Only before a wipe is it left to finish. It may be sending the only
    /// other copy of what is about to be erased. Stop ends that one too, and
    /// calls the wipe off.
    private func changeServer(
        endingPasses: Bool, _ change: (UUID) async throws -> Void
    ) async throws {
        await launchTask?.value
        guard serverChange == nil else { throw SyncError.backendTransitionInProgress }
        let ticket = UUID()
        serverChange = (ticket, false, endingPasses)
        if endingPasses { LibrarySyncPass.endPass(of: manager) }
        defer {
            serverChange = nil
            isWaitingForPass = false
            if backendTransitionInProgress {
                backendTransitionInProgress = false
                configureStorage()
            }
        }
        // A sync asked for by hand saves the settings once its pass has let
        // go of the gate, so all of it has to end first.
        while syncOperationInProgress {
            isWaitingForPass = true
            try await LibrarySyncPass.waitForRelease(of: self, ticket: ticket)
            if serverChange?.calledOff == true { throw CancellationError() }
        }
        isWaitingForPass = false
        // No pass has a server from here on.
        backendTransitionInProgress = true
        // Recovery takes the gate itself, so nothing holding it can ask for this.
        try await withRecoveredProvider()
        try await change(ticket)
    }

    private func withGate(
        of manager: ModuleSyncManager, for ticket: UUID, _ commit: () async throws -> Void
    ) async throws {
        isWaitingForPass = manager.isSyncing
        try await LibrarySyncPass.withPassGate(manager, waiting: true, ticket: ticket, schedule: {
            Task { await manager.scheduleLibraryPass() }
        }) {
            try gateTaken()
            try await commit()
        }
    }

    /// The last moment a change can be called off.
    private func gateTaken() throws {
        isWaitingForPass = false
        if serverChange?.calledOff == true { throw CancellationError() }
    }

    /// Calls off a change of server that is still waiting, which throws a
    /// `CancellationError` with nothing changed, and ends the pass it waited
    /// for. One that has the gate goes on.
    func stopWaitingForPass() {
        guard isWaitingForPass, let ticket = serverChange?.ticket else { return }
        serverChange?.calledOff = true
        LibrarySyncPass.stopWaiting(ticket)
        LibrarySyncPass.endPass(of: manager)
    }

    static func wipePersonalData(
        in database: ModuleDatabase, manager: ModuleSyncManager, patience: Duration = .seconds(30),
        removingCopies: () async -> Void = {}, ticket: UUID? = nil, gateTaken: () throws -> Void = {},
        schedule: () -> Void, hook: (ModuleDatabase.WipeStep) async throws -> Void = { _ in }
    ) async throws {
        try await LibrarySyncPass.withPassGate(manager, waiting: true, ticket: ticket, schedule: schedule) {
            try gateTaken()
            try await Task.detached { try database.userDatabase.requireBackendTransition(.asked) }.value
            // The gate holds off passes and the move for the whole wipe,
            // undone or not, and the door everything else that writes here.
            let door = database.personalWrites
            try await door.close(patience: patience)
            let folders = Self.writingFolders(in: database)
            var moved: [WritingFolder] = []
            do {
                try FileManager.default.createDirectory(
                    at: wipeSetAside(inLibraryAt: database.phone.library.rootURL), withIntermediateDirectories: true
                )
                for folder in folders where isThere(folder.live) {
                    // Recovery has removed or put back every earlier one, so
                    // one set aside already isn't this switch's to replace.
                    try FileManager.default.moveItem(at: folder.live, to: folder.setAside)
                    moved.append(folder)
                }
                try await database.wipeAllSyncableData(hook: hook, removingCopies: removingCopies) {
                    commitWipe(of: database, manager: manager)
                }
            } catch {
                // Report what stopped the wipe. The journal still says what
                // to put back if this can't.
                let phase: UserDatabase.BackendTransition.Phase?
                do { phase = try await pendingSwitch(in: { database.userDatabase })?.phase } catch let unread {
                    Logger().error("Provider switch journal not read (\(PhoneLibrary.errorCase(unread), privacy: .public))")
                    // It may have erased, or not. What waits goes on waiting
                    // until the switch can tell, or gives up.
                    throw error
                }
                switch phase {
                case .asked:
                    do { try Self.putBack(moved) } catch {
                        Logger().error("Writing files stay set aside (\(PhoneLibrary.errorCase(error), privacy: .public))")
                    }
                    door.reopen()
                case .erasing:
                    door.leaveUnfinished()
                case nil:
                    // The journal went, though clearing it failed.
                    commitWipe(of: database, manager: manager)
                    throw WipeUnfinished(underlying: error, erased: true)
                }
                throw error
            }
            // Outside all that: it has committed, and what's here now was
            // saved since, so nothing that fails may shut the door again.
            try removeSetAsides(in: database)
            try await hook(.removedSetAsides)
        }
    }

    /// Takes a wipe that stopped past its commit to its end. Nothing it set
    /// aside comes back, and the new provider stays.
    static func finishWipe(
        in database: ModuleDatabase, manager: ModuleSyncManager, removingCopies: () async -> Void = {},
        hook: (ModuleDatabase.WipeStep) async throws -> Void = { _ in }
    ) async throws {
        try await LibrarySyncPass.withPassGate(manager, waiting: true, schedule: {
            Task { await manager.scheduleLibraryPass() }
        }) {
            // Shut already, but for a write that was inside as it shut.
            setDoor(from: .erasing, of: database, manager: manager)
            try await database.personalWrites.close()
            // Files saved since the wipe stopped, whose rows go now.
            for folder in Self.writingFolders(in: database) where isThere(folder.live) {
                try FileManager.default.removeItem(at: folder.live)
            }
            try await database.wipeAllSyncableData(from: .erasing, hook: hook, removingCopies: removingCopies) {
                commitWipe(of: database, manager: manager)
            }
            try removeSetAsides(in: database)
            try await hook(.removedSetAsides)
        }
        await reloadConflicts(manager)
    }

    /// The erase is done and its journal is gone, which happens once. One
    /// turn on the main actor, which waits for nothing: no tap falls between
    /// the new count and a screen still showing what went.
    static func commitWipe(of database: ModuleDatabase, manager: ModuleSyncManager) {
        database.personalWrites.commit()
        database.unrecordedDocumentSaves.forgetAll()
        manager.forgetConflicts()
        NotesPane.forgetRecovered(of: database)
        NotificationCenter.default.post(name: .personalDataWiped, object: database)
        // What only lists them reads again.
        database.personalMarksDidChange()
        guard database.isAppDatabase else { return }
        NotificationCenter.default.post(name: .libraryModulesDidChange, object: nil, userInfo: [
            LibraryModulesChange.typesKey: Set([ModuleType.notes, .devotional, .highlights])
        ])
    }

    /// The conflicts on screen went with the wipe. It has committed, so a
    /// list that can't be read keeps for the next load.
    private static func reloadConflicts(_ manager: ModuleSyncManager) async {
        do { try await manager.reloadPendingModuleConflicts() } catch {
            Logger().error("Conflicts not reloaded after a wipe (\(PhoneLibrary.errorCase(error), privacy: .public))")
        }
    }

    /// Switch to a new sync backend with option to migrate or wipe data.
    /// - Parameters:
    ///   - backend: The new backend to switch to
    ///   - server: The WebDAV server the person confirmed, saved as part of the switch: another window
    ///     can have saved a different one since.
    ///   - migrateData: If true, migrate existing data to new backend. If false, wipe local data.
    /// - Note: The UI should confirm with the user before calling with migrateData=false
    /// - Throws: Only where the provider wasn't changed or its wipe is unfinished, or a
    ///   `CancellationError` for a switch or first pass called off. A first pass that fails is an ending.
    @discardableResult
    func switchBackend(
        to backend: SyncBackend, server: WebDAVServer? = nil, migrateData: Bool
    ) async throws -> BackendSwitch {
        var switched = false
        try await changeServer(endingPasses: migrateData && settings.backend != backend) { ticket in
            guard settings.backend != backend else { return }
            if let server { try saveWebDAV(url: server.url, username: server.signInName, password: server.password) }
            try await commitSwitch(to: backend, migrateData: migrateData, ticket: ticket)
            switched = true
        }
        guard switched else { return .alreadyInUse }
        // The library goes to the new endpoint by the first pass there.
        guard backend.usesRemoteStorage else { return .localOnly }
        var outcome: LibrarySyncPass.Outcome?
        do {
            try await withSyncOperation { outcome = try await runPass(waiting: false, begin: {}) }
        } catch let error where !(error is CancellationError) {
            return .firstPassFailed(error.localizedDescription)
        }
        return .firstPass(outcome ?? .moving(nil))
    }

    /// `switchBackend`, with what its last screen says. Nil for one called off.
    func runSwitch(to backend: SyncBackend, server: WebDAVServer? = nil, migrateData: Bool) async -> SwitchEnding? {
        var ending = SwitchEnding(), failure: String?
        do {
            ending.how = try await switchBackend(to: backend, server: server, migrateData: migrateData)
            if case .firstPassFailed(let why) = ending.how { failure = why }
        } catch is CancellationError {
            return nil
        } catch {
            failure = error.localizedDescription
            ending.wipeUnfinished = wipeNotice != nil
        }
        ending.move = moveProgress
        // One that found the switch made wiped nothing itself.
        ending.copiesLeft = !migrateData && ending.how != .alreadyInUse && wipeLeftCopies
        if let failure {
            ending.result.failedFiles = [MigrationFailure(type: .notes, fileName: "Sync", error: failure)]
        } else { ending.result.successCount = 1 }
        return ending
    }

    private func commitSwitch(to backend: SyncBackend, migrateData: Bool, ticket: UUID) async throws {
        do {
            // Before anything here changes: the new endpoint must exist and
            // answer, or the switch stops with this device's data untouched.
            if backend.usesRemoteStorage {
                guard let target = try createStorage(for: backend) else { throw SyncError.notConfigured }
                guard await target.isAvailable() else { throw SyncError.notAvailable }
                if let iCloud = target as? ICloudModuleStorage {
                    try await Task.detached { try iCloud.makeLibraryFolder() }.value
                }
            }
            // A wipe takes the gate itself, once its journal is written.
            if migrateData {
                try await withGate(of: manager, for: ticket) { try await run() }
            } else {
                try await run()
            }
        } catch {
            // Core reports a rollback that failed around the wipe's own error.
            var wipeError = error
            if case LampSyncBackendTransition.TransitionError.rollbackFailed(let first, _) = error { wipeError = first }
            // Every way out of a wipe comes here, and none leaves the door
            // with saves waiting at it.
            let door = database.personalWrites
            var pending: UserDatabase.BackendTransition?
            do { pending = try await pendingSwitch() } catch let unread {
                // It may have erased, and nothing can wait on a record nobody
                // can read.
                if door.isShut { door.leaveUnfinished() }
                throw await stopSync(nil, reached: nil, error: wipeError is WipeUnfinished ? wipeError : unread)
            }
            // The journal went, though clearing it failed.
            if pending == nil, door.isShut { wipeError = WipeUnfinished(underlying: wipeError, erased: true) }
            if let asked = pending, asked.phase == .asked {
                // Whatever should have undone it couldn't tell, or stopped.
                do {
                    try await undoSwitch(asked)
                    pending = nil
                } catch {
                    Logger().error("Provider switch not undone (\(PhoneLibrary.errorCase(error), privacy: .public))")
                }
            }
            Self.setDoor(from: pending?.phase, of: database, manager: manager)
            // With a record left, or a folder set aside, recovery has yet to
            // undo or finish the wipe, and neither provider may sync until it
            // does.
            if pending != nil || wipeError is WipeUnfinished {
                throw await stopSync(pending, reached: pending?.phase, error: pending?.phase == .asked ? error : wipeError)
            }
            if let saved = try? await savedSettings() { settings = saved }
            throw wipeError
        }
        if !migrateData { await Self.reloadConflicts(manager) }

        func run() async throws {
            let door = database.personalWrites, since = door.count
            // What this one leaves, not an earlier one.
            wipeLeftCopies = false
            // Nothing is copied between providers: this device holds its
            // library, and the first pass at the new endpoint publishes it
            // there, claiming an empty library or merging into the one there.
            // Copying files without their bundle left a library that read as
            // an earlier one waiting to move.
            try await LampSyncBackendTransition.run(
                wipeLocalAfterPublish: !migrateData,
                pullAndMerge: {},
                publish: {},
                persistBackend: {
                    let previousSettings = self.settings
                    var selectedSettings = previousSettings
                    selectedSettings.backend = backend
                    selectedSettings.backendSelectionWasExplicit = true
                    selectedSettings.legacyICloudReconciliationPending = nil
                    if !migrateData {
                        // Serialize with the conversion's final marker check
                        // under BEGIN IMMEDIATE in the old store.
                        try await Task.detached { [database = self.database, user = self.userDatabase] in
                            try database.write { _ in
                                try user.prepareBackendTransition(previousSettings: previousSettings)
                            }
                        }.value
                    }
                    // Keep the recovery record if persistence reports an
                    // error; the next attempt can restore the old choice even
                    // if the database commit outcome was uncertain.
                    try self.userDatabase.saveSyncSettings(selectedSettings)
                    return (previous: previousSettings, selected: selectedSettings)
                },
                wipeLocal: {
                    self.isWaitingForPass = manager.isSyncing
                    try await Self.wipePersonalData(in: self.database, manager: manager, removingCopies: self.removeCopies,
                                                    ticket: ticket, gateTaken: {
                        try self.gateTaken()
                    }, schedule: {
                        Task { await manager.scheduleLibraryPass() }
                    }) { step in
                        #if DEBUG
                        try await Self.wipeReached?(step)
                        #endif
                    }
                },
                rollbackBackend: { _ in
                    // Past the erase there is nothing to go back to, and
                    // recovery finishes the wipe. Once it has committed there
                    // is no journal to ask.
                    guard door.count == since else { return }
                    guard let pending = try await self.pendingSwitch(), pending.phase == .asked else { return }
                    try await self.undoSwitch(pending)
                },
                activateBackend: { selection in
                    self.settings = selection.selected
                    self.configureStorage()
                }
            )
        }
    }

    /// A storage instance for a backend, before it is the active one.
    func createStorage(for backend: SyncBackend) throws -> ModuleStorage? {
        guard !isHeldOffline else { return nil }
        switch backend {
        case .icloudDrive:
            return ICloudModuleStorage.shared
        case .webdav:
            guard let urlString = settings.webdavURL,
                  let baseURL = URL(string: urlString) else {
                throw SyncError.notConfigured
            }
            return WebDAVModuleStorage(
                baseURL: baseURL,
                username: settings.webdavUsername,
                password: savedPassword
            )
        case .none:
            return nil
        }
    }

    /// Saves the WebDAV server and its sign-in. The password is in the
    /// Keychain and the rest in the database, so a kill between the two can
    /// leave one server's password beside another's address, where it isn't
    /// used. In use, it's a change of server like any other. An empty
    /// password removes the one saved.
    func setWebDAVSettings(url: String?, username: String?, password: String = "") async throws {
        await launchTask?.value
        guard settings.backend == .webdav else {
            guard serverChange == nil else { throw SyncError.backendTransitionInProgress }
            return try await withRecoveredProvider {
                try self.saveWebDAV(url: url, username: username, password: password)
                if self.settings.backend == .webdav { self.configureStorage() }
            }
        }
        if backendRecoveryError == nil, url == settings.webdavURL, username == settings.webdavUsername,
           password.utf8.elementsEqual((savedPassword ?? "").utf8) { return }
        try await changeServer(endingPasses: true) { ticket in
            try await withGate(of: manager, for: ticket) {
                try saveWebDAV(url: url, username: username, password: password)
            }
        }
        if database.isAppDatabase { await manager.scheduleLibraryPass() }
    }

    /// Keeps the server a setup tests for next time, unless WebDAV is in use:
    /// that would change the server in use. Recovering a switch that stopped,
    /// or a provider that couldn't be read, can bring it back into use.
    func keepForSetup(_ server: WebDAVServer) async throws {
        await launchTask?.value
        guard settings.backend != .webdav else { return }
        guard serverChange == nil else { throw SyncError.backendTransitionInProgress }
        try await withRecoveredProvider {
            guard self.settings.backend != .webdav else { return }
            // An empty password removes the one saved.
            try self.saveWebDAV(url: server.url, username: server.signInName, password: server.password)
        }
    }

    private func saveWebDAV(url: String?, username: String?, password: String) throws {
        var updated = settings
        updated.webdavURL = url
        updated.webdavUsername = username
        if database.isAppDatabase {
            try WebDAVKeychain().save(password, forServerAt: url, insteadOf: settings.webdavURL) {
                try userDatabase.saveSyncSettings(updated)
            }
        } else {
            try userDatabase.saveSyncSettings(updated)
        }
        settings = updated
    }

    /// A failed launch can leave the previous choice visible without a
    /// usable provider. A healthy provider needs no work on opening Settings.
    func prepareForSettings() async {
        await launchTask?.value
        guard !Task.isCancelled, backendRecoveryError != nil, !backendTransitionInProgress else { return }
        do {
            try await withRecoveredProvider()
        } catch {
            print("[SyncCoordinator] Backend recovery pending: \(error)")
        }
    }

    // MARK: - Sync Operations

    private func retryMove() {
        if !database.isSyncClaimed { database.conversionGate.clearRests() }
        if case .resting = moveProgress { setMove(.due, source: moveSource.withLock { $0 }) }
    }

    func syncNow() async throws {
        try await syncAll(begin: retryMove)
    }

    func syncAll(waiting: Bool = true, begin: @escaping @MainActor () -> Void = {}) async throws {
        try await withSyncOperation(waiting: waiting) {
            try await runPass(waiting: waiting && !database.isSyncClaimed, begin: begin)
        }
    }

    func withSyncOperation(waiting: Bool = false, _ pass: () async throws -> Void) async throws {
        if !syncOperationInProgress { await launchTask?.value }
        while waiting && syncOperationInProgress && !database.isSyncClaimed {
            try await LibrarySyncPass.waitForRelease(of: self)
        }
        guard !backendTransitionInProgress && !syncOperationInProgress else {
            throw SyncError.backendTransitionInProgress
        }
        syncOperationInProgress = true
        defer {
            syncOperationInProgress = false
            LibrarySyncPass.resumeWaiters(for: self)
            if syncAgainAfterPass {
                syncAgainAfterPass = false
                Task { if self.moveDue() { try? await self.syncAll(waiting: false) } }
            }
        }
        try await withRecoveredProvider()
        try await pass()
    }

    /// How the pass ended, nil with no provider to sync with. One that was
    /// ended throws a `CancellationError`, which is no failure to show.
    @discardableResult
    func runPass(waiting: Bool, begin: @escaping @MainActor () -> Void,
                 sync: @escaping LibrarySyncPass.Run = LibrarySyncPass.runIfMigrated) async throws -> LibrarySyncPass.Outcome? {
        guard settings.backend != .none else { return nil }
        guard let session = activeSession else {
            libraryUnreachable(storage: nil)
            throw SyncError.notConfigured
        }
        let activeStorage = session.storage

        syncState = .syncing(progress: nil)

        // The library syncs only through its settings bundle. One still in
        // the earlier shape waits for the Mac to move it, or, kept only by
        // this device, is offered the move here.
        guard let endpoint = libraryEndpoint(for: activeStorage) else {
            syncState = .idle
            libraryUnreachable(storage: activeStorage)
            throw SyncError.notConfigured
        }
        do {
            let outcome = try await sync(endpoint, waiting, begin)
            if case .synced = outcome {
                var updatedSettings = settings
                updatedSettings.lastSyncDate = Date()
                try userDatabase.saveSyncSettings(updatedSettings)
                settings = updatedSettings
            }
            syncState = .idle
            return outcome
        } catch where LibrarySyncPass.isEnded(error) {
            syncState = .idle
            throw CancellationError()
        } catch {
            syncState = .error(error as? SyncError ?? .unknown(error))
            throw error
        }
    }

    /// A pull asks for a fresh pass. If another one is running, queue a
    /// follow-up and bound the wait for the changes it brings back.
    func syncForRefresh(waitingAtMost limit: Duration = .seconds(45)) async {
        await Self.passForRefresh(
            run: { try await self.syncAll(waiting: false) },
            queueAnother: { self.syncAfterChange() },
            isRunning: { ModuleSyncManager.shared.isSyncing },
            passesEnded: { LibrarySyncPass.passesEnded },
            limit: limit
        )
    }

    /// `syncForRefresh`'s order, apart from the app's sync: `run` a pass, or,
    /// where one is running, `queueAnother` and wait until a pass that began
    /// after the pull has ended, as `passesEnded` counts them.
    static func passForRefresh(
        run: () async throws -> Void,
        queueAnother: () -> Void,
        isRunning: () -> Bool,
        passesEnded: () -> Int,
        limit: Duration,
        poll: Duration = .milliseconds(250)
    ) async {
        // Taken before the pass is asked for: one running now began before
        // the pull, so it's the one after it that counts.
        let ended = passesEnded()
        let wasRunning = isRunning()
        do {
            try await run()
            return
        } catch SyncError.alreadyRunning, SyncError.backendTransitionInProgress {
            queueAnother()
        } catch {
            return
        }
        let wanted = ended + (wasRunning ? 2 : 1)
        let deadline = ContinuousClock.now + limit
        while !Task.isCancelled, ContinuousClock.now < deadline, passesEnded() < wanted {
            try? await Task.sleep(for: poll)
        }
    }

    /// A pass that sees a change made elsewhere just now, as the assistant's
    /// to a writing: started now, or, while one runs, right after it.
    func syncAfterChange() {
        guard !backendTransitionInProgress && !syncOperationInProgress else {
            syncAgainAfterPass = true
            return
        }
        // A scheduled or polled pass running: one more follows it.
        if ModuleSyncManager.shared.isSyncing {
            LibrarySyncPass.passAgainAfterThisOne()
            return
        }
        Task { if moveDue() { try? await syncAll(waiting: false) } }
    }

    /// The person agreed to move a library only this device kept.
    func movePhoneLibraryToNewSync() async throws {
        guard let endpoint = libraryEndpoint(for: activeStorage) else { throw SyncError.notConfigured }
        syncState = .syncing(progress: nil)
        do {
            try await LibrarySyncPass.movePhoneLibrary(storage: endpoint)
            syncState = .idle
        } catch where LibrarySyncPass.isEnded(error) {
            // The server was left before the library moved there.
            syncState = .idle
        } catch {
            // Moved, though its first sync failed: Sync Now is what's left.
            if error is LibrarySyncPass.MovedButNotSynced { clearMoveOffer(at: endpoint.librarySource) }
            if let moved = error as? LibrarySyncPass.MovedButNotSynced, LibrarySyncPass.isEnded(moved.underlying) {
                return syncState = .idle
            }
            syncState = .error(error as? SyncError ?? .unknown(error))
            throw error
        }
    }

    func clearMoveOffer(at source: String) {
        guard LampExactID.same(source, moveSource.withLock({ $0 })) else { return }
        libraryMovable = false
        libraryMoveOffered = false
    }

    // MARK: - Availability

    /// Check if sync is available
    var isAvailable: Bool {
        get async {
            switch settings.backend {
            case .icloudDrive, .webdav:
                return await storage?.isAvailable() ?? false
            case .none:
                return false
            }
        }
    }

    func recordsMoveCommitted(handedOver sources: [String] = []) async {
        for source in sources { checkDefaults.set(true, forKey: LibraryRecordsMove.handOverKey(source)) }
        await ClaimedPassTally.atClaim(database, defaults: checkDefaults)
    }

    private static let missingModulesKey = "LibrarySync.missingModules.v1"
    private static let uncheckedLibrariesKey = "LibrarySync.uncheckedLibraries.v1"
    private static let missingModuleIDsKey = "LibrarySync.missingModuleIDs.v1"

    // Remember the cause across launches. A different failure at the same
    // endpoint must survive a quiet conversion retry.
    private static let pausesKey = "LibrarySync.conversionPauses.v1"
    private var storedPauses: [String: String] {
        checkDefaults.dictionary(forKey: Self.pausesKey) as? [String: String] ?? [:]
    }

    private func clearPause(source: String) {
        var pauses = storedPauses
        guard let message = pauses.removeValue(forKey: source) else { return }
        if failedChecks[source] == message {
            failedChecks.removeValue(forKey: source)
            checkDefaults.set(failedChecks, forKey: Self.uncheckedLibrariesKey)
        }
        checkDefaults.set(pauses, forKey: Self.pausesKey)
    }

    func libraryCheckStarted(source: String) {
        checkedThisPass.remove(source)
    }

    /// A pass at `source` failed. Unless it had already checked the
    /// library's files (and failed over one of them), the marks from the
    /// last check there are now unconfirmed.
    func libraryCheckFailed(source: String, reason: String) {
        guard !checkedThisPass.contains(source) else { return }
        failedChecks[source] = reason
        checkDefaults.set(failedChecks, forKey: Self.uncheckedLibrariesKey)
    }

    /// A sync or a poll couldn't reach the library to try a pass at all.
    /// iCloud's library is named without its container, which is what can't
    /// be reached while signed out.
    func libraryUnreachable(storage: ModuleStorage?) {
        let source: String
        let reason: String
        if settings.backend == .icloudDrive {
            source = ICloudLibraryStorage.librarySource
            reason = "iCloud Drive isn’t available"
        } else if let endpoint = libraryEndpoint(for: storage)?.librarySource
                    ?? LibraryConversionPreflight.librarySource(for: settings) {
            source = endpoint
            reason = "your server couldn’t be reached"
        } else {
            return
        }
        libraryUnreachable(source: source, reason: reason)
    }

    func libraryUnreachable(source: String, reason: String) {
        guard !Task.isCancelled else { return }
        checkedThisPass.remove(source)
        libraryCheckFailed(source: source, reason: reason)
    }

    /// What a pass found missing at `source`, in place of what the last one
    /// there found. Whichever pass it was, a scheduled one too, it checked
    /// that library's files.
    func recordMissingModules(
        _ missing: [String: MissingModule.Cause], source: String, checked: Bool = true
    ) {
        // A refusal still reports missing files, but the incomplete pass
        // must be able to flag this library without starting a second check.
        if checked { checkedThisPass.insert(source) }
        if checked, failedChecks.removeValue(forKey: source) != nil {
            checkDefaults.set(failedChecks, forKey: Self.uncheckedLibrariesKey)
        }
        if missingModuleIDs.removeValue(forKey: source) != nil {
            checkDefaults.set(missingModuleIDs, forKey: Self.missingModuleIDsKey)
        }
        guard missingModules[source] ?? [:] != missing else { return }
        missingModules[source] = missing.isEmpty ? nil : missing
        let stored = missingModules.mapValues { paths in
            paths.mapValues(\.rawValue)
        }
        checkDefaults.set(stored, forKey: Self.missingModulesKey)
    }

    private static func storedMissingModules(_ defaults: UserDefaults) -> [String: [String: MissingModule.Cause]] {
        let stored = defaults.dictionary(forKey: missingModulesKey) as? [String: [String: String]] ?? [:]
        return stored.mapValues { paths in
            paths.compactMapValues(MissingModule.Cause.init(rawValue:))
        }
    }

    /// The active storage provider for external use
    var activeStorage: ModuleStorage? {
        backendTransitionInProgress ? nil : storage
    }

    /// The server this device's library syncs with, as a pass names it. Nil
    /// says only that sync is off. Throws while a change of server is waiting
    /// or running, while the last one has yet to be recovered, where the
    /// saved choice can't be read, and for a provider with no usable address.
    func chosenSource() async throws -> String? {
        await launchTask?.value
        guard serverChange == nil, !backendTransitionInProgress else { throw SyncError.backendTransitionInProgress }
        if let backendRecoveryError { throw backendRecoveryError }
        guard showsProvider else { throw SyncError.notConfigured }
        guard settings.backend != .none else { return nil }
        if settings.backend == .webdav {
            // Settings saves whatever was typed, and `URL` reads an address
            // with no scheme as a path.
            let address = settings.webdavURL.flatMap(URL.init(string:))
            guard ["http", "https"].contains(address?.scheme?.lowercased()), address?.host()?.isEmpty == false else {
                throw SyncError.notConfigured
            }
        }
        guard let source = LibraryConversionPreflight.librarySource(for: settings) else { throw SyncError.notConfigured }
        return source
    }

    var activeSession: SyncSession? {
        guard let activeStorage else { return nil }
        return SyncSession(storage: activeStorage, backend: settings.backend)
    }
}

/// A wipe past its commit that couldn't finish. Sync stays off until it has.
struct WipeUnfinished: LocalizedError {
    let underlying: Error
    /// Whether anything can be added now. Until the erase is known to have
    /// finished it's repeated, so nothing is let in for it to take.
    let erased: Bool

    var errorDescription: String? {
        // The reason is a sentence of its own, inside this one.
        "Lamp couldn’t finish clearing this device (\(underlying.localizedDescription.trimmingCharacters(in: CharacterSet(charactersIn: ".")))), so sync is off. "
            + (erased ? "What you add now is kept. "
                : "You can’t add notes, writing or highlights until it has finished. ")
            + "Lamp tries again each time you open the app or Settings."
    }
}

// MARK: - Migration Types

/// Progress of an ongoing migration
struct MigrationProgress {
    let currentFile: String
    let filesCompleted: Int
    let totalFiles: Int
    let currentType: ModuleType?

    var progress: Double {
        guard totalFiles > 0 else { return 0 }
        return Double(filesCompleted) / Double(totalFiles)
    }

    var isComplete: Bool {
        filesCompleted >= totalFiles
    }
}

/// Result of a migration operation
struct MigrationResult {
    var successCount: Int = 0
    var failedFiles: [MigrationFailure] = []

    var totalAttempted: Int {
        successCount + failedFiles.count
    }

    var isFullySuccessful: Bool {
        failedFiles.isEmpty
    }
}

enum MigrationError: LocalizedError {
    case incomplete(MigrationResult)

    var errorDescription: String? {
        switch self {
        case .incomplete(let result):
            "Migration could not copy \(result.failedFiles.count) file(s). The sync backend was not changed."
        }
    }
}

/// A file that failed to migrate
struct MigrationFailure {
    let type: ModuleType
    let fileName: String
    let error: String
}

// Note: getSyncSettings() and saveSyncSettings() are implemented in UserDatabase.swift

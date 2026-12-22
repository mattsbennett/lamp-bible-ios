//
//  SyncCoordinator.swift
//  Lamp Bible
//
//  Created by Claude on 2025-01-17.
//

import Foundation
import Combine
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

    func moveDue(at now: ContinuousClock.Instant = .now) -> Bool {
        database.isSyncClaimed || moveProgress?.isDue(at: now) != false
    }

    func setMove(_ next: MoveProgress?, source: String?) {
        if moveProgress != next { moveProgress = next }
        if case .awaitingServer(let phone) = next {
            showEarlierLibrary(phone: phone)
        } else {
            if libraryMovable { libraryMovable = false }
            if libraryAwaitingMove { libraryAwaitingMove = false }
            if libraryMoveOffered { libraryMoveOffered = false }
        }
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

    private func showEarlierLibrary(phone: Bool) {
        libraryMovable = phone
        libraryAwaitingMove = !phone
        if phone && !libraryMoveAsked {
            libraryMoveAsked = true
            libraryMoveOffered = true
        }
    }

    /// Attachments the writings name that neither this device nor the server
    /// holds, by library path. Their writings sync all the same; on other
    /// devices these show as missing until the file is back here.
    @Published var unsuppliedAttachments: [String] = []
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
    @Published private var pendingMoves: Set<String> = []

    var uncheckedLibraries: [String: String] {
        var flags = failedChecks
        if let source = moveSource.withLock({ $0 }), let conversionPause, flags[source] == storedPauses[source] {
            flags[source] = conversionPause
        }
        for source in pendingMoves {
            flags[source] = "Sync records haven’t moved. Lamp will try again at the next launch."
        }
        return flags
    }
    /// Libraries a pass now running has checked the files of.
    private var checkedThisPass: Set<String> = []
    private(set) var unreachableSource: String?
    // A scheduled pass can overlap a provider edit. The removal file
    // ceases to be source-specific at the sync claim.
    let moveSource = OSAllocatedUnfairLock(initialState: String?.none)
    @Published private(set) var settings: SyncSettings {
        willSet {
            let source = LibraryConversionPreflight.librarySource(for: newValue)
            if !LampExactID.same(source, unreachableSource) { unreachableSource = nil }
            let changed = moveSource.withLock { current in
                defer { current = source }
                return !LampExactID.same(current, source)
            }
            if changed, !database.isSyncClaimed {
                setMove(.due, source: nil)
                libraryMoveAsked = false
            }
        }
    }

    // MARK: - Storage Provider

    /// The active storage provider (iCloud Documents or WebDAV)
    private var storage: ModuleStorage?
    private var backendRecoveryError: Error?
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
    private var checkedLegacyJournal = false
    private(set) var launchTask: Task<Void, Never>?

    // MARK: - Initialization

    init(database: ModuleDatabase, userDatabase: UserDatabase, defaults: UserDefaults = .standard) {
        checkDefaults = defaults
        missingModules = Self.storedMissingModules(defaults)
        missingModuleIDs = defaults.dictionary(forKey: Self.missingModuleIDsKey) as? [String: [String: String]] ?? [:]
        failedChecks = defaults.dictionary(forKey: Self.uncheckedLibrariesKey) as? [String: String] ?? [:]
        if database.isSyncClaimed {
            defaults.removeObject(forKey: Self.pendingMovesKey)
        } else {
            pendingMoves = Set(defaults.stringArray(forKey: Self.pendingMovesKey) ?? [])
        }
        self.database = database
        self.userDatabase = userDatabase
        settings = .default
        setMove(database.isSyncClaimed ? nil : .due, source: nil)
        launchTask = Task { await loadProvider() }
    }

    private func loadProvider() async {
        let storedSettings: SyncSettings?
        do {
            if let restored = try await restoreIfNeeded() {
                storedSettings = restored
            } else {
                storedSettings = await Task.detached { [userDatabase] in userDatabase.getSyncSettings() }.value
            }
        } catch {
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

    /// Configure storage provider based on current settings
    func configureStorage() {
        guard backendRecoveryError == nil && !backendTransitionInProgress else {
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
                    password: KeychainHelper.getWebDAVPassword()
                )
            } else {
                storage = nil
            }

        case .none:
            storage = nil
        }
    }

    /// The writings' documents, set aside while a switch that discards them
    /// commits: put back if it didn't, removed once it did. Never gathered
    /// by a pass, so none goes up to the new endpoint meanwhile.
    private static func setAsideDocumentsURL(_ roots: PhoneRoots) -> URL {
        roots.documentStore.rootURL.deletingLastPathComponent()
            .appendingPathComponent("WritingWorkspaces-discarding", isDirectory: true)
    }

    /// Settles documents a switch set aside: back in place when the switch
    /// is being undone, gone when it committed. Throws where they can't all
    /// be put back, leaving them set aside, so the switch's record, which
    /// says to put them back, is kept until they are.
    private static func settleSetAsideDocuments(_ database: ModuleDatabase, restoring: Bool) throws {
        let fileManager = FileManager.default
        // A pending provider transition blocks the claim until recovery
        // finishes. No editor retains these paths.
        let selected = database.readRoots
        let setAside = setAsideDocumentsURL(selected)
        guard fileManager.fileExists(atPath: setAside.path) else { return }
        guard restoring else {
            try? fileManager.removeItem(at: setAside)
            return
        }
        let documents = selected.documentStore.rootURL
        guard fileManager.fileExists(atPath: documents.path) else {
            try fileManager.moveItem(at: setAside, to: documents)
            return
        }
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
        try fileManager.removeItem(at: setAside)
    }

    /// The new row wins if a kill left both. Keep the decoded choice
    /// available for display even if the carry fails. Retire the old row
    /// before restoring so it can never trigger a second recovery.
    private func restoreIfNeeded() async throws -> SyncSettings? {
        var pending: SyncSettings?
        do {
            pending = try await Task.detached { [userDatabase] in try userDatabase.pendingBackendTransition() }.value
            if !checkedLegacyJournal {
                if pending == nil {
                    pending = try await Task.detached { [database] in try database.legacyBackendTransition() }.value
                    if let pending {
                        try await Task.detached { [userDatabase] in
                            try userDatabase.prepareBackendTransition(previousSettings: pending)
                        }.value
                    }
                }
                if pending != nil {
                    try await Task.detached { [database] in try database.clearLegacyBackendTransition() }.value
                }
            }
            checkedLegacyJournal = true
            try Self.settleSetAsideDocuments(database, restoring: pending != nil)
            if pending != nil {
                try await Task.detached { [userDatabase] in
                    try userDatabase.clearPendingBackendTransition(restoring: true)
                }.value
            }
            return pending
        } catch {
            // A persisted target is never usable until recovery succeeds
            // (`pendingMarkerSuspendsNewBackend`).
            if let pending { settings = pending }
            backendRecoveryError = error
            storage = nil
            throw error
        }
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
        if let previous = try await restoreIfNeeded() {
            settings = previous
        } else if let backendRecoveryError {
            let saved = await Task.detached { [userDatabase] in userDatabase.getSyncSettings() }.value
            guard let saved else { throw backendRecoveryError }
            settings = saved
        } else { return }
        backendRecoveryError = nil
        configureStorage()
    }

    static func wipePersonalData(
        in database: ModuleDatabase, manager: ModuleSyncManager,
        schedule: () -> Void, hook: (ModuleDatabase.WipeStep) async throws -> Void = { _ in }
    ) async throws {
        try await LibrarySyncPass.withPassGate(manager, waiting: true, schedule: schedule) {
            // The pass gate excludes the move for the whole wipe, including rollback.
            let selected = database.readRoots
            let fileManager = FileManager.default
            let documents = selected.documentStore.rootURL
            let setAside = Self.setAsideDocumentsURL(selected)
            if fileManager.fileExists(atPath: setAside.path) { try fileManager.removeItem(at: setAside) }
            if fileManager.fileExists(atPath: documents.path) {
                try fileManager.moveItem(at: documents, to: setAside)
            }
            do {
                try await database.wipeAllSyncableData(hook: hook)
            } catch {
                try? Self.settleSetAsideDocuments(database, restoring: true)
                throw error
            }
            try? Self.settleSetAsideDocuments(database, restoring: false)
        }
    }

    /// Switch to a new sync backend with option to migrate or wipe data.
    /// - Parameters:
    ///   - backend: The new backend to switch to
    ///   - migrateData: If true, migrate existing data to new backend. If false, wipe local data.
    /// - Note: The UI should confirm with the user before calling with migrateData=false
    func switchBackend(to backend: SyncBackend, migrateData: Bool) async throws {
        await launchTask?.value
        guard !backendTransitionInProgress && !syncOperationInProgress else {
            throw SyncError.backendTransitionInProgress
        }
        backendTransitionInProgress = true
        defer {
            backendTransitionInProgress = false
            configureStorage()
        }

        try await withRecoveredProvider()
        guard settings.backend != backend else { return }

        do {
            // Nothing is copied between providers: this device holds its
            // library, and the first pass at the new endpoint publishes it
            // there, claiming an empty library or merging into the one there.
            // Copying files without their bundle left a library that read as
            // an earlier one waiting to move.
            try await LampSyncBackendTransition.run(
                wipeLocalAfterPublish: !migrateData,
                pullAndMerge: {},
                // Before anything here is wiped: the new endpoint must exist
                // and answer, or the switch stops with this device's data
                // untouched.
                publish: {
                    guard backend.usesRemoteStorage else { return }
                    guard let target = try self.createStorage(for: backend) else {
                        throw SyncError.notConfigured
                    }
                    guard await target.isAvailable() else { throw SyncError.notAvailable }
                },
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
                    let manager = ModuleSyncManager.forPass(in: self.database)
                    try await Self.wipePersonalData(in: self.database, manager: manager, schedule: {
                        Task { await manager.scheduleLibraryPass() }
                    })
                    try await manager.reloadPendingModuleConflicts()
                },
                rollbackBackend: { selection in
                    // Documents set aside go back before the switch's record
                    // goes; where they can't, it stays, and recovery tries again.
                    if self.database.isAppDatabase || self.database.isSyncClaimed {
                        try Self.settleSetAsideDocuments(self.database, restoring: true)
                    }
                    try await Task.detached { [userDatabase = self.userDatabase] in
                        if try userDatabase.pendingBackendTransition() != nil {
                            try userDatabase.clearPendingBackendTransition(restoring: true)
                        } else {
                            // Refreshing conflicts can fail after the wipe committed.
                            try userDatabase.saveSyncSettings(selection.previous)
                        }
                    }.value
                },
                activateBackend: { selection in
                    self.settings = selection.selected
                    self.configureStorage()
                }
            )
        } catch {
            // A remaining record means the wipe never committed, or it
            // committed and clearing the marker failed. The rollback covers
            // both. A failed rollback must not expose the newly persisted
            // provider to sync.
            do {
                let pending = try await Task.detached { [userDatabase] in try userDatabase.pendingBackendTransition() }.value
                if let previous = pending {
                    settings = previous
                    backendRecoveryError = error
                    storage = nil
                }
            } catch {
                backendRecoveryError = error
                storage = nil
            }
            throw error
        }
        // The library goes to the new endpoint by the first pass there.
        guard backend.usesRemoteStorage else { return }
        backendTransitionInProgress = false
        configureStorage()
        try await syncAll()
    }

    /// A storage instance for a backend, before it is the active one.
    private func createStorage(for backend: SyncBackend) throws -> ModuleStorage? {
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
                password: KeychainHelper.getWebDAVPassword()
            )
        case .none:
            return nil
        }
    }

    /// Update WebDAV settings
    func setWebDAVSettings(url: String?, username: String?) async throws {
        await launchTask?.value
        guard !backendTransitionInProgress else { throw SyncError.backendTransitionInProgress }
        try await withRecoveredProvider {
            var updated = self.settings
            updated.webdavURL = url
            updated.webdavUsername = username
            try self.userDatabase.saveSyncSettings(updated)
            self.settings = updated
            if updated.backend == .webdav { self.configureStorage() }
        }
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
        guard !database.isSyncClaimed else { return }
        database.conversionGate.clearRests()
        switch moveProgress {
        case .resting(let until, let pause, let name, _, let retry):
            setMove(.resting(until: until, pause: pause, name: name, streak: 0, retry: retry), source: nil)
        case .needsRelaunch: setMove(.needsRelaunch(streak: 0), source: nil)
        case .due, .awaitingServer, nil: break
        }
    }

    func syncNow() async throws {
        try await withSyncOperation { try await runPass(begin: retryMove) }
    }

    func syncAll() async throws {
        try await withSyncOperation { try await runPass(begin: {}) }
    }

    func withSyncOperation(_ pass: () async throws -> Void) async throws {
        await launchTask?.value
        while syncOperationInProgress && !database.isSyncClaimed {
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
                Task { if self.moveDue() { try? await self.syncAll() } }
            }
        }
        try await withRecoveredProvider()
        try await pass()
    }

    func runPass(begin: () -> Void) async throws {
        guard settings.backend != .none else { return }
        guard let session = activeSession else {
            await libraryUnreachable(storage: nil, begin: begin)
            throw SyncError.notConfigured
        }
        let activeStorage = session.storage

        syncState = .syncing(progress: nil)

        // The library syncs only through its settings bundle. One still in
        // the earlier shape waits for the Mac to move it, or, kept only by
        // this device, is offered the move here.
        guard let endpoint = libraryEndpoint(for: activeStorage) else {
            syncState = .idle
            await libraryUnreachable(storage: activeStorage, begin: begin)
            throw SyncError.notConfigured
        }
        do {
            let outcome = try await LibrarySyncPass.runIfMigrated(storage: endpoint, waiting: !database.isSyncClaimed,
                                                                  begin: begin)
            if database.isSyncClaimed {
                switch outcome {
                case .phoneLibrary: showEarlierLibrary(phone: true)
                case .notMigrated: showEarlierLibrary(phone: false)
                case .moving, .synced:
                    libraryMovable = false
                    libraryAwaitingMove = false
                }
            }
            if case .synced = outcome {
                var updatedSettings = settings
                updatedSettings.lastSyncDate = Date()
                try userDatabase.saveSyncSettings(updatedSettings)
                settings = updatedSettings
            }
            syncState = .idle
        } catch {
            syncState = .error(error as? SyncError ?? .unknown(error))
            throw error
        }
    }

    /// A pass for a pull to refresh, waited for so the list read after it
    /// has what other devices changed: one started now, or, while one runs
    /// (a poll's, every 30 seconds), the one after it, since the one running
    /// may have read the library before their change. Its own pass is waited
    /// for as any sync asked for is; one queued after another, at most
    /// `limit`, after which it still runs, and brings its changes in through
    /// the sync notices. A pass that fails is not waited out again. With no
    /// sync, `syncAll` returns at once, after trying a backend switch left
    /// unfinished.
    func syncForRefresh(waitingAtMost limit: Duration = .seconds(45)) async {
        await Self.passForRefresh(
            run: { try await self.syncAll() },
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
        Task { if moveDue() { try? await syncAll() } }
    }

    /// The person agreed to move a library only this device kept.
    func movePhoneLibraryToNewSync() async throws {
        guard let endpoint = libraryEndpoint(for: activeStorage) else { throw SyncError.notConfigured }
        syncState = .syncing(progress: nil)
        do {
            try await LibrarySyncPass.movePhoneLibrary(storage: endpoint)
            libraryMovable = false
            libraryMoveOffered = false
            syncState = .idle
        } catch {
            // Moved, though its first sync failed: Sync Now is what's left.
            if error is LibrarySyncPass.MovedButNotSynced {
                libraryMovable = false
                libraryMoveOffered = false
            }
            syncState = .error(error as? SyncError ?? .unknown(error))
            throw error
        }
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

    private static let pendingMovesKey = "LibrarySync.pendingMoves.v1"

    // One claim moves every source. A successful old pass proves nothing
    // about that claim, even if it checks all the same files.
    func recordsMoveDeferred(source: String) {
        pendingMoves.insert(source)
        checkDefaults.set(Array(pendingMoves), forKey: Self.pendingMovesKey)
    }

    func recordsMoveCommitted(handedOver source: String? = nil) async {
        if let source { checkDefaults.set(true, forKey: LibraryRecordsMove.handOverKey(source)) }
        pendingMoves.removeAll()
        checkDefaults.removeObject(forKey: Self.pendingMovesKey)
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
        if LampExactID.same(source, unreachableSource) { unreachableSource = nil }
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
    func libraryUnreachable(storage: ModuleStorage?, begin: () -> Void = {}) async {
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
        await libraryUnreachable(source: source, reason: reason, conversion: nil, begin: begin)
    }

    func libraryUnreachable(
        source: String, reason: String, conversion: LibraryConversion?, manager: ModuleSyncManager? = nil, begin: () -> Void = {}
    ) async {
        guard !Task.isCancelled else { return }
        unreachableSource = source
        checkedThisPass.remove(source)
        libraryCheckFailed(source: source, reason: reason)
        guard !database.isSyncClaimed,
              conversion?.finalMode ?? (database.isAppDatabase && LibraryConversion.finalEnabled) else { return }
        let job = conversion ?? .live
        let modules = manager ?? ModuleSyncManager.shared
        do {
            try await LibrarySyncPass.withPassGate(modules, waiting: true, schedule: {
                if let storage = libraryEndpoint(for: modules.getStorage()) {
                    LibrarySyncPass.schedule(on: storage, after: 0)
                }
            }) {
                guard LampExactID.same(source, unreachableSource), !Task.isCancelled else { return }
                begin()
                try await job.moveIfUnreachable(self)
            }
        } catch {
            job.logDeferred(.init(publicText: "Offline conversion deferred: \(PhoneLibrary.errorCase(error))"))
        }
    }

    /// What a pass found missing at `source`, in place of what the last one
    /// there found. Whichever pass it was, a scheduled one too, it checked
    /// that library's files.
    func recordMissingModules(
        _ missing: [String: MissingModule.Cause], source: String, moduleIDs: [String: String] = [:], checked: Bool = true
    ) {
        // A refusal still reports missing files, but the incomplete pass
        // must be able to flag this library without starting a second check.
        if checked { checkedThisPass.insert(source) }
        if checked, failedChecks.removeValue(forKey: source) != nil {
            checkDefaults.set(failedChecks, forKey: Self.uncheckedLibrariesKey)
        }
        if missingModuleIDs[source] ?? [:] != moduleIDs {
            missingModuleIDs[source] = moduleIDs.isEmpty ? nil : moduleIDs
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

    var activeSession: SyncSession? {
        guard let activeStorage else { return nil }
        return SyncSession(storage: activeStorage, backend: settings.backend)
    }

    // MARK: - WebDAV Testing

    /// Test WebDAV connection with given credentials
    /// - Parameters:
    ///   - url: WebDAV server URL
    ///   - username: Username for authentication
    ///   - password: Password for authentication
    /// - Returns: True if connection is successful
    func testWebDAVConnection(url: String, username: String?, password: String?) async throws -> Bool {
        guard let baseURL = URL(string: url) else {
            throw SyncError.notConfigured
        }

        let testStorage = WebDAVModuleStorage(
            baseURL: baseURL,
            username: username,
            password: password
        )

        return await testStorage.isAvailable()
    }

    /// Save WebDAV password to Keychain
    func saveWebDAVPassword(_ password: String) throws {
        try KeychainHelper.saveWebDAVPassword(password)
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

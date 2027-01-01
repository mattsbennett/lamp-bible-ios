//
//  UserSettingsSyncManager.swift
//  Lamp Bible
//
//  Created by Claude on 2025-02-22.
//

import Foundation
import GRDB
import LampCore
import LampModuleKit

/// Name a conflict in the log without changing what is thrown.
///
/// Nineteen places in this file raise `conflictDetected`, and the console
/// showed only the symbol: enough to know a poll failed, not which check
/// failed it. The difference decides what to do about it. A token or a
/// revision that moved under the poll means something else wrote while this
/// was working, and the next poll carries on; a concurrent reading
/// divergence repeats until it is merged.
private nonisolated func settingsSyncConflict(
    _ reason: String,
    function: StaticString = #function,
    line: UInt = #line
) -> SyncError {
    print("[UserSettingsSync] conflict: \(reason) (\(function):\(line))")
    return .conflictDetected
}

/// Manages user-settings sync with debounced export, periodic polling, and merge-based conflict resolution.
@MainActor
class UserSettingsSyncManager {
    static let shared = UserSettingsSyncManager()

    // MARK: - Configuration

    private let debounceInterval: TimeInterval = 3.0
    private let pollInterval: TimeInterval = 30.0
    private let userSettingsPath = LampSyncLayout.userSettingsPath

    // MARK: - State

    private var debounceTask: Task<Void, Never>?
    private var pollTimer: Task<Void, Never>?
    private var changeObserver: NSObjectProtocol?
    private var isRunning = false
    private var syncInProgress = false
    /// When the listed folders were last compared with this device's records.
    private var listingProbedAt = Date.distantPast
    #if DEBUG
    func resetListingForTesting() { listingProbedAt = .distantPast }
    #endif
    /// The listing a probe last started a pass for. A file this device does
    /// not take, or a record a pass leaves as it was, would otherwise read as
    /// work on every probe, and start a pass every two minutes for ever.
    private var listingActedOn: [String: String]?

    nonisolated fileprivate static let readingsBaseKey = "UserSettingsSync.readingsBase.v1"

    nonisolated private static let bundlePrefix = "bundle:"

    /// The server this device last finished a sync with, as a pass names it,
    /// or nil where there never was one. Settings go last, so the base is
    /// kept only once a pass got that far.
    nonisolated static func lastSyncedSource(in defaults: UserDefaults) -> String? {
        struct Base: Decodable { let source: String }
        guard let data = defaults.data(forKey: readingsBaseKey),
              let base = try? JSONDecoder().decode(Base.self, from: data) else { return nil }
        // One without the prefix is from before the library was synced by file.
        return LampPath.removingPrefix(bundlePrefix, from: base.source)
    }

    struct SettingsSyncBase: Codable {
        let source: String
        let token: String?
        // Same JSON array as the old Set<String>, without losing IDs
        // that differ only in Unicode form when decoding the next base.
        let readingIDs: [String]
        let settings: UserSettings
        let legacyRevision: String?

        init(
            source: String,
            token: String?,
            readingIDs: [String],
            settings: UserSettings,
            legacyRevision: String? = nil
        ) {
            self.source = source
            self.token = token
            self.readingIDs = readingIDs
            self.settings = settings
            self.legacyRevision = legacyRevision
        }
    }

    private func syncSource(for storage: ModuleStorage) -> String {
        if let endpoint = storage as? any LibraryEndpoint {
            return endpoint.librarySource
        }
        if let webDAV = storage as? WebDAVModuleStorage {
            return webDAV.syncSourceIdentifier
        }
        if storage is ICloudModuleStorage { return "icloud-documents" }
        return String(reflecting: type(of: storage))
    }

    private init() {}

    /// A new installation's settings, the base of a merge with no shared
    /// history. Nil only if the migrations fail, as they would at launch.
    private nonisolated static let factorySettings: UserSettings? = {
        do { return try UserDatabase.factorySettings() } catch {
            print("[UserSettingsSync] No factory settings: \(error)")
            return nil
        }
    }()

    // MARK: - Lifecycle

    /// Start the debounce observer and poll timer. Call when the app becomes active.
    func startSync() {
        guard !isRunning else { return }
        isRunning = true

        // Observe local database changes for debounced export
        changeObserver = NotificationCenter.default.addObserver(
            forName: .userDatabaseDidChange,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor in
                self?.scheduleDebouncedExport()
            }
        }

        // Start polling for remote changes
        pollTimer = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(nanoseconds: UInt64(30 * 1_000_000_000))
                guard !Task.isCancelled else { break }
                await self?.pollForRemoteChanges(checks: .shared)
            }
        }

        print("[UserSettingsSync] Started (debounce=\(debounceInterval)s, poll=\(pollInterval)s)")
    }

    /// Stop the debounce observer and poll timer. Call when the app goes to background.
    func stopSync() {
        guard isRunning else { return }
        isRunning = false

        if let observer = changeObserver {
            NotificationCenter.default.removeObserver(observer)
            changeObserver = nil
        }

        debounceTask?.cancel()
        debounceTask = nil

        pollTimer?.cancel()
        pollTimer = nil

        print("[UserSettingsSync] Stopped")
    }

    // MARK: - Debounced Export

    private func scheduleDebouncedExport() {
        print("[UserSettingsSync] Debounce scheduled")
        debounceTask?.cancel()
        debounceTask = Task { [weak self] in
            try? await Task.sleep(nanoseconds: UInt64(3 * 1_000_000_000))
            guard !Task.isCancelled else {
                print("[UserSettingsSync] Debounce cancelled (superseded)")
                return
            }

            guard SyncCoordinator.shared.moveDue() else { return }
            guard UserDatabase.shared.hasUnsyncedChanges else {
                print("[UserSettingsSync] Debounce fired but no unsynced changes")
                return
            }

            guard let storage = await self?.getStorage() else {
                print("[UserSettingsSync] Debounce fired but no storage available")
                return
            }
            if let endpoint = libraryEndpoint(for: storage) {
                LibrarySyncPass.schedule(on: endpoint, after: 0)
            }
        }
    }

    // MARK: - Polling

    func pollForRemoteChanges(checks: SyncCoordinator) async {
        // Asked for while a pass runs, another follows it at once, even where
        // that one ends beside copies the poll is to wait for. What there is
        // to do is there for the next poll. A pass that starts while this
        // one asks the server can still be followed so.
        guard !ModuleSyncManager.shared.isSyncing else { return }
        guard checks.moveDue(), !checks.waitsBesideCopies(at: .now), let storage = checks.activeStorage else { return }
        let source = checks.moveSource.withLock { $0 }
        let available = await storage.isAvailable()
        guard !Task.isCancelled, LampExactID.same(source, checks.moveSource.withLock { $0 }), checks.moveDue() else { return }
        guard available else {
            checks.libraryUnreachable(storage: storage)
            return
        }
        guard let endpoint = libraryEndpoint(for: storage), isActiveLibraryEndpoint(endpoint),
              await pollDue(at: endpoint, database: .shared, checks: checks),
              !Task.isCancelled, isActiveLibraryEndpoint(endpoint) else { return }
        do {
            try await LibrarySyncPass.runIfMigrated(storage: endpoint)
        } catch {
            print("[UserSettingsSync] Poll: library pass failed: \(error)")
        }
    }

    func pollDue(at endpoint: any LibraryEndpoint, database: ModuleDatabase, checks: SyncCoordinator,
                 now: ContinuousClock.Instant = .now,
                 hasLocalWork: (any LibraryEndpoint) async -> Bool = LibrarySyncPass.hasLocalWork) async -> Bool {
        if !database.isSyncClaimed { return checks.moveDue(at: now) }
        guard checks.copyDue(at: now), !checks.waitsBesideCopies(at: now) else { return false }
        if checks.claimPassBesideCopies(at: now) { return true }
        guard let revision = LibrarySyncPass.bundleRevision(for: endpoint.librarySource, defaults: checks.checkDefaults)
        else { return checks.shouldTryFirstPass }
        let localWork = await hasLocalWork(endpoint)
        guard !Task.isCancelled, isActiveLibraryEndpoint(endpoint, checks: checks) else { return false }
        if localWork || PresentationDeckSync.claimRetry() || checks.claimAnotherPass(at: now) { return true }
        let changed = (try? await LampSyncSettingsStore.hasChanged(since: revision, in: endpoint)) ?? true
        // The probe can outlast a change of server.
        guard !Task.isCancelled, isActiveLibraryEndpoint(endpoint, checks: checks) else { return false }
        if changed { return true }
        // The bundle has not moved, but a module file can still have.
        return await listedFoldersHaveWork(at: endpoint, database: database, checks: checks)
    }

    /// Whether the module and deck folders hold anything this device has not
    /// taken: a file replaced or dropped in by hand on the server, or taken
    /// away, which touches no bundle and so no bundle probe sees. One Depth:1
    /// listing a folder and no file read, every two minutes, as the Mac does.
    private func listedFoldersHaveWork(
        at endpoint: any LibraryEndpoint, database: ModuleDatabase, checks: SyncCoordinator
    ) async -> Bool {
        guard Date().timeIntervalSince(listingProbedAt) >= 120 else { return false }
        listingProbedAt = Date()
        let source = endpoint.librarySource
        let recorded: [String: String]
        do {
            recorded = try await Task.detached {
                try database.libraryRecords(source: source).listedRevisions(in: source)
            }.value
        } catch {
            if database.isSyncClaimed {
                checks.libraryCheckStarted(source: source)
                checks.libraryCheckFailed(source: source, reason: error.localizedDescription)
            }
            return false
        }
        guard !Task.isCancelled, isActiveLibraryEndpoint(endpoint, checks: checks) else { return false }
        let listing: [String: String]
        do {
            listing = try await LampSyncFilePlan.listing(in: endpoint, recorded: recorded)
        } catch {
            // The files couldn't be checked: the missing-module marks are
            // unconfirmed until a pass gets through.
            checks.libraryCheckStarted(source: source)
            checks.libraryCheckFailed(source: source, reason: error.localizedDescription)
            return false
        }
        // A module the last pass didn't find, back as it was, or a library
        // reachable again after a failed check: no revision moved, but the
        // marks are settled only by a pass, so neither waits on a change.
        // A folder that couldn't be listed is tried again by a pass each
        // time: an empty one listed again looks no different here.
        let missing = checks.missingModules[source] ?? [:]
        let reappeared = missing.contains { path, cause in
            switch cause {
            case .notOnServer: listing[path] != nil
            case .folderNotListed: true
            case .unrecordedTombstone: false
            }
        }
        if reappeared || checks.uncheckedLibraries[source] != nil {
            listingActedOn = listing
            return true
        }
        guard !LampSyncFilePlan.remoteChanges(listing: listing, recorded: recorded).isEmpty,
              listing != listingActedOn else { return false }
        listingActedOn = listing
        print("[UserSettingsSync] Poll: listed folders changed outside a pass; syncing")
        return true
    }

    struct MergeResult {
        let remoteSettings: UserSettings
        let needsPublish: Bool
        let readingIDs: [String]
    }

    /// The settings devices share, without the row's time or the two about
    /// where a plan's readings open (`planInAppBible`, `planExternalBible`),
    /// so a difference in those is never an edit to settle.
    private nonisolated func comparableSettings(_ settings: UserSettings) -> UserSettings {
        let standard = UserSettings()
        var value = settings
        value.updatedAt = .distantPast
        value.planInAppBible = standard.planInAppBible
        value.planExternalBible = standard.planExternalBible
        return value
    }

    /// A local edit can run after the merge but before the portable copy.
    /// Only remember that copy as agreed if it matches the file or we send it.
    nonisolated func shouldPublish(_ settings: UserSettings, readingIDs: [String], after merge: MergeResult?) -> Bool {
        guard let merge else { return true }
        return merge.needsPublish || comparableSettings(settings) != comparableSettings(merge.remoteSettings)
            || Set(readingIDs.map(LampExactID.init)) != Set(merge.readingIDs.map(LampExactID.init))
    }

    struct SettingsMergePlan {
        /// The settings this device takes: the other device's, or both
        /// devices' edits merged. Nil when its own stand. The two
        /// about where a plan's readings open are never taken.
        let settings: UserSettings?
        let joining: Bool
        let readings: [CompletedReading]
        var readingIDs: [String] { readings.map(\.id) }
        let needsPublish: Bool
    }

    /// Each setting from the device that changed it since `base`. One both
    /// changed goes to the later edit, judged by the row's time since no
    /// setting keeps its own, and to the remote's on a tie, as this device
    /// is the one arriving. The two about where a plan's readings open have
    /// no part in it.
    nonisolated static func mergingFields(
        base: UserSettings, local: UserSettings, remote: UserSettings
    ) -> UserSettings {
        let localIsLater = local.updatedAt > remote.updatedAt
        var merged = remote
        func take<Value: Equatable>(_ field: WritableKeyPath<UserSettings, Value>) {
            let changedHere = local[keyPath: field] != base[keyPath: field]
            let changedThere = remote[keyPath: field] != base[keyPath: field]
            if changedHere && (!changedThere || localIsLater) {
                merged[keyPath: field] = local[keyPath: field]
            }
        }
        // Keep remote order. Only a plan held at the base can have been
        // dropped here, and only a new choice here can extend the list.
        for id in base.planIds where !local.isPlanSelected(id) { merged.removePlan(id) }
        for id in local.planIds where !base.isPlanSelected(id) { merged.addPlan(id) }
        take(\.planWpm)
        take(\.planNotification)
        take(\.planNotificationHour)
        take(\.planNotificationMinute)
        take(\.readerTranslationId)
        take(\.readerCrossReferenceSort)
        take(\.readerFontSize)
        take(\.devotionalFontSize)
        take(\.devotionalPresentFontMultiplier)
        take(\.devotionalLineSpacingBonus)
        take(\.hiddenTranslations)
        take(\.greekLexiconOrder)
        take(\.hebrewLexiconOrder)
        take(\.hiddenGreekLexicons)
        take(\.hiddenHebrewLexicons)
        take(\.showStrongsHints)
        take(\.customHighlightColors)
        take(\.highlightColorOrder)
        take(\.defaultQuizAgeGroup)
        take(\.planReaderCount)
        take(\.aiEnabled)
        take(\.defaultCommentarySeries)
        take(\.reviewMarksEnabled)
        if local.continueKeeps != nil { take(\.continueKeeps) }
        // Only a choice travels: a device that never chose, or a build that
        // doesn't know the setting and wrote the row without it, has no say.
        if merged.aiEnabled == nil { merged.aiEnabled = local.aiEnabled }
        if merged.defaultCommentarySeries == nil { merged.defaultCommentarySeries = local.defaultCommentarySeries }
        if merged.reviewMarksEnabled == nil { merged.reviewMarksEnabled = local.reviewMarksEnabled }
        if merged.continueKeeps == nil { merged.continueKeeps = local.continueKeeps }
        merged.updatedAt = max(local.updatedAt, remote.updatedAt)
        return merged
    }

    nonisolated func planSettingsMerge(
        localSettings: UserSettings,
        localReadings: [CompletedReading],
        remoteSettings: UserSettings,
        remoteReadings: [CompletedReading],
        base: SettingsSyncBase?
    ) throws -> SettingsMergePlan {
        // Settings changed on both devices since they last agreed are merged
        // setting by setting. Refused, as they were, they failed the whole
        // library pass, and every pass after, as nothing moved the base. The
        // merge is then this device's edit to the row the remote holds.
        var merged: UserSettings?
        // With no shared history, this device is joining a library. A
        // setting it holds as installed is nobody's choice, so it never
        // stands against one the library holds: taking the newer row whole
        // let a fresh install, its row stamped at install, reset every
        // other device's settings. Each setting is merged against the
        // installed value instead, and one both changed goes to the later.
        if base == nil, let factorySettings = Self.factorySettings {
            merged = Self.mergingFields(
                base: factorySettings, local: localSettings, remote: remoteSettings
            )
        }
        // An older build can drop the column even when only its row
        // changed. Restore the choice and publish it back in that case too.
        let missingKeeps = (localSettings.continueKeeps == nil) != (remoteSettings.continueKeeps == nil)
        if let base, missingKeeps || LampSyncThreeWayValue.decide(
            base: comparableSettings(base.settings),
            local: comparableSettings(localSettings),
            remote: comparableSettings(remoteSettings)
        ) == .conflict {
            merged = Self.mergingFields(
                base: base.settings, local: localSettings, remote: remoteSettings
            )
        }
        let remoteRows = CompletedReading.indexed(remoteReadings)
        let localRows = CompletedReading.indexed(localReadings)
        let corePlan: LampSyncSettingsPlanner.Plan<LampExactID, CompletedReading>
        do {
            if let base {
                corePlan = try LampSyncSettingsPlanner.plan(
                    baseSettings: comparableSettings(merged == nil ? base.settings : remoteSettings),
                    baseReadingIDs: Set(base.readingIDs.map(LampExactID.init)),
                    localSettings: comparableSettings(merged ?? localSettings),
                    localReadings: localRows,
                    remoteSettings: comparableSettings(remoteSettings),
                    remoteReadings: remoteRows,
                    revision: \.completedAt
                )
            } else {
                // Settings are already merged above; the planner joins the
                // readings, so it sees the settings as agreeing.
                let settingsForReadings = merged == nil ? localSettings : remoteSettings
                corePlan = try LampSyncSettingsPlanner.planWithoutBase(
                    localSettings: comparableSettings(settingsForReadings),
                    localRevision: localSettings.updatedAt,
                    localReadings: localRows,
                    remoteSettings: comparableSettings(remoteSettings),
                    remoteRevision: remoteSettings.updatedAt,
                    remoteReadings: remoteRows,
                    revision: \.completedAt
                )
            }
        } catch LampSyncSettingsPlanner.MergeError.concurrentSettings {
            throw settingsSyncConflict("settings were edited on another device at the same time")
        } catch LampSyncSettingsPlanner.MergeError.concurrentReading {
            throw settingsSyncConflict("a reading position moved on another device at the same time")
        }
        if base == nil {
            // Without a base, only the plan ledger can establish a removal.
            // This also covers the planner's fallback if factory settings failed.
            var joined = merged ?? (corePlan.settingsDecision == .remote ? remoteSettings : localSettings)
            joined.selectedPlanIds = remoteSettings.selectedPlanIds
            for id in localSettings.planIds { joined.addPlan(id) }
            merged = joined
        }
        let settings: UserSettings?
        if let merged {
            settings = comparableSettings(merged) == comparableSettings(localSettings) ? nil : merged
        } else {
            settings = corePlan.settingsDecision == .remote ? remoteSettings : nil
        }
        // A merge with no base publishes whatever it keeps of this device's.
        let keepsLocalSettings = base == nil && merged.map {
            comparableSettings($0) != comparableSettings(remoteSettings)
        } ?? false
        return SettingsMergePlan(
            settings: settings,
            joining: base == nil,
            readings: corePlan.readingIDs.sorted().compactMap { corePlan.readings[$0] },
            needsPublish: corePlan.needsPublish || keepsLocalSettings
        )
    }

    /// The saved base identifies deletions. Without it, reading rows must
    /// already agree after a guarded first upload or fresh installation.
    private nonisolated func mergeRemoteData(
        _ remoteData: Data, planLedger: LampSyncPlanProgress?, leaving: @Sendable (UserSettings) -> Set<String>,
        base: SettingsSyncBase?, into database: UserDatabase
    ) throws -> MergeResult {
        let remote = try libraryRows(in: remoteData)
        return try mergeRemoteRows(
            remote.settings, readings: remote.readings, planLedger: planLedger, leaving: leaving,
            base: base, into: database
        )
    }

    /// The settings and completed readings in a bundle's settings database.
    private nonisolated func libraryRows(
        in data: Data
    ) throws -> (settings: UserSettings, readings: [CompletedReading]) {
        let tempURL = FileManager.default.temporaryDirectory
            .appendingPathComponent(UUID().uuidString)
            .appendingPathExtension("db")
        defer { try? FileManager.default.removeItem(at: tempURL) }

        try data.write(to: tempURL)

        var config = Configuration()
        config.readonly = true
        let remoteDb = try DatabaseQueue(path: tempURL.path, configuration: config)

        // Read remote completed readings
        let remoteReadings: [CompletedReading] = try remoteDb.read { db in
            try CompletedReading.fetchAll(db)
        }

        // Read remote settings
        let remoteSettings = try remoteDb.read { db in
            try UserSettings.fetchOne(db, key: 1)
        }
        guard let remoteSettings else { throw ModuleStorageError.invalidData }
        return (remoteSettings, remoteReadings)
    }

    /// The shared preferences that `leaving` names, given this device's
    /// settings, stay as they are here, whatever the rows say.
    nonisolated func mergeRemoteRows(
        _ remoteSettings: UserSettings, readings remoteReadings: [CompletedReading],
        planLedger: LampSyncPlanProgress? = nil, leaving: @Sendable (UserSettings) -> Set<String> = { _ in [] },
        base: SettingsSyncBase?, into database: UserDatabase
    ) throws -> MergeResult {
        let plan = try database.mergeSettings(planLedger: planLedger) { local, readings in
            var remote = remoteSettings
            SharedPreferenceArchiveSync.copy(leaving(local), from: local, to: &remote)
            return try self.planSettingsMerge(
                localSettings: local, localReadings: readings,
                remoteSettings: remote, remoteReadings: remoteReadings, base: base
            )
        }
        return MergeResult(
            remoteSettings: remoteSettings,
            needsPublish: plan.needsPublish,
            readingIDs: plan.readingIDs
        )
    }

    private struct PortableSettingsSnapshot {
        let data: Data
        let settings: UserSettings
        let readingIDs: [String]
    }

    /// This device's settings database as the library is to hold it.
    /// `library` is the row it replaces there, nil where there is none.
    /// `adjust` changes the settings in the copy alone.
    private nonisolated func portableSettingsData(
        from localURL: URL, replacing library: UserSettings?, adjust: (inout UserSettings) throws -> Void = { _ in }
    ) throws -> PortableSettingsSnapshot {
        // Where a plan's readings open is for each device. An older build
        // still takes what the row says, so it says what it did, or what a
        // new installation's does.
        let opening = library ?? UserSettings()
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("lamp-settings-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let copyURL = directory.appendingPathComponent("user.db")
        try FileManager.default.copyItem(at: localURL, to: copyURL)
        let snapshot: (UserSettings, [String]) = try {
            let queue = try DatabaseQueue(path: copyURL.path)
            _ = try queue.writeWithoutTransaction { db in
                try db.execute(
                    sql: """
                        UPDATE user_settings
                        SET sync_settings_json = NULL, plan_in_app_bible = ?, plan_external_bible = ? WHERE id = 1
                        """,
                    arguments: [opening.planInAppBible, opening.planExternalBible]
                )
                // A switch and the provider it can restore belong to this device.
                try db.execute(sql: "DROP TABLE IF EXISTS sync_backend_transition")
                try db.execute(sql: "DROP TABLE IF EXISTS local_flags")
                // So does the date of its last wipe. Its table stays: a wipe
                // couldn't finish without it.
                try db.execute(sql: "DELETE FROM last_wipe")
                // The plan ledger travels in the bundle's own part.
                try db.execute(sql: "DROP TABLE IF EXISTS plan_progress")
                if let settings = try UserSettings.fetchOne(db, key: 1) {
                    var adjusted = settings
                    try adjust(&adjusted)
                    if adjusted != settings { try adjusted.update(db) }
                }
                try db.checkpoint(.truncate)
            }
            return try queue.read { db in
                guard let settings = try UserSettings.fetchOne(db, key: 1) else {
                    throw ModuleStorageError.invalidData
                }
                let ids = try String.fetchAll(db, sql: "SELECT id FROM completed_readings")
                return (settings, ids)
            }
        }()
        let data = try Data(contentsOf: copyURL)
        return PortableSettingsSnapshot(
            data: data,
            settings: snapshot.0,
            readingIDs: snapshot.1
        )
    }

    // MARK: - Helpers

    private func getStorage() async -> ModuleStorage? {
        let storage = await SyncCoordinator.shared.activeStorage
        guard let storage, await storage.isAvailable() else { return nil }
        return storage
    }
}

/// Projects only preferences with the same meaning on iOS and Mac. The local
/// database remains the iOS source of truth; the archive ledger carries the
/// shared fields and their last-applied versions between platforms.
enum SharedPreferenceArchiveSync {
    fileprivate static let baseKey = "SharedPreferenceArchiveSync.bases.v1"

    /// Whether this device holds a preference edit the server has not seen.
    ///
    /// Local state only — no request, no archive. It lets a caller that has
    /// already established the archive has not moved conclude there is
    /// nothing for a preference merge to do. Asked through the real merge
    /// rather than by comparing shapes: with the remote standing still,
    /// anything the merge would change is a local edit waiting to go up. No
    /// cached base means no idea, which counts as changed.
    static func hasLocalChanges(
        source: String,
        settings: UserSettings? = nil,
        defaults: UserDefaults = .standard
    ) -> Bool {
        guard let previous = LampSyncPreferenceState.cached(
            for: source, in: defaults, key: baseKey
        ) else {
            // Nothing recorded for this server yet, so there is no telling.
            // Expected on the first pass that gets this far, and the reason
            // it is worth saying out loud rather than inferring from a later
            // archive read.
            print("[SharedPreferences] pending: nothing recorded for this source yet")
            return true
        }
        let local = projectedValues(from: settings ?? UserDatabase.shared.getSettings(), base: previous)
        guard let merged = try? LampSharedPreferenceLedger.merge(
            local: local, base: previous, remote: previous
        ) else {
            print("[SharedPreferences] pending: the recorded ledger would not merge")
            return true
        }
        guard merged.publishable != previous else { return false }
        // Name the fields rather than just the verdict: a field that never
        // settles would otherwise look exactly like a field someone edited,
        // and only one of those is worth chasing.
        let moved = Set(merged.publishable.fields.keys).union(previous.fields.keys)
            .filter { merged.publishable.fields[$0]?.value != previous.fields[$0]?.value }
            .sorted()
        print("[SharedPreferences] pending: \(moved.joined(separator: ", "))")
        return true
    }

    fileprivate static func projectedValues(
        from settings: UserSettings,
        base: LampSharedPreferenceLedger?
    ) -> [String: LampSharedPreferenceLedger.Value] {
        let standard = UserSettings()
        var values: [String: LampSharedPreferenceLedger.Value] = [:]
        func shouldInclude(_ key: String, differsFromDefault: Bool) -> Bool {
            differsFromDefault || base?.fields[key]?.value != nil
        }
        if shouldInclude("reader.fontSize", differsFromDefault: settings.readerFontSize != standard.readerFontSize) {
            values["reader.fontSize"] = .number(rounded(settings.readerFontSize))
        }
        if !settings.readerTranslationId.isEmpty,
           shouldInclude(
               "reader.defaultTranslationID",
               differsFromDefault: settings.readerTranslationId != standard.readerTranslationId
           ) {
            values["reader.defaultTranslationID"] = .string(settings.readerTranslationId)
        }
        if shouldInclude(
            "reader.showStrongsHints",
            differsFromDefault: settings.showStrongsHints != standard.showStrongsHints
        ) {
            values["reader.showStrongsHints"] = .boolean(settings.showStrongsHints)
        }
        if shouldInclude("devotional.fontSize", differsFromDefault: settings.devotionalFontSize != standard.devotionalFontSize) {
            values["devotional.fontSize"] = .number(rounded(settings.devotionalFontSize))
        }
        if shouldInclude("plans.reminder.enabled", differsFromDefault: settings.planNotification != standard.planNotification) {
            values["plans.reminder.enabled"] = .boolean(settings.planNotification)
        }
        if shouldInclude("plans.reminder.hour", differsFromDefault: settings.planNotificationHour != standard.planNotificationHour) {
            values["plans.reminder.hour"] = .integer(settings.planNotificationHour)
        }
        if shouldInclude("plans.reminder.minute", differsFromDefault: settings.planNotificationMinute != standard.planNotificationMinute) {
            values["plans.reminder.minute"] = .integer(settings.planNotificationMinute)
        }
        // Only a choice travels, never the default: a device that was never
        // asked keeps what the ledger holds rather than clearing it.
        if let enabled = settings.aiEnabled {
            values[LampPreferenceDefaults.aiFeaturesKey] = .boolean(enabled)
        } else if let held = base?.fields[LampPreferenceDefaults.aiFeaturesKey]?.value {
            values[LampPreferenceDefaults.aiFeaturesKey] = held
        }
        if let marks = settings.reviewMarksEnabled {
            values[LampPreferenceDefaults.writingReviewMarksKey] = .boolean(marks)
        } else if let held = base?.fields[LampPreferenceDefaults.writingReviewMarksKey]?.value {
            values[LampPreferenceDefaults.writingReviewMarksKey] = held
        }
        return values
    }

    /// Puts the preferences named by `keys` in `other` as `settings` has them.
    fileprivate static func copy(_ keys: Set<String>, from settings: UserSettings, to other: inout UserSettings) {
        func take<Value>(_ key: String, _ field: WritableKeyPath<UserSettings, Value>) {
            if keys.contains(key) { other[keyPath: field] = settings[keyPath: field] }
        }
        take("reader.fontSize", \.readerFontSize)
        take("reader.defaultTranslationID", \.readerTranslationId)
        take("reader.showStrongsHints", \.showStrongsHints)
        take("devotional.fontSize", \.devotionalFontSize)
        take("plans.reminder.enabled", \.planNotification)
        take("plans.reminder.hour", \.planNotificationHour)
        take("plans.reminder.minute", \.planNotificationMinute)
        take(LampPreferenceDefaults.aiFeaturesKey, \.aiEnabled)
        take(LampPreferenceDefaults.writingReviewMarksKey, \.reviewMarksEnabled)
    }

    private static func rounded(_ value: Float) -> Double {
        (Double(value) * 1000).rounded() / 1000
    }

    fileprivate static func apply(_ ledger: LampSharedPreferenceLedger, to database: UserDatabase = .shared) throws {
        let current = database.getSettings()
        var updated = current
        overwrite(&updated, with: ledger)
        guard current.readerFontSize != updated.readerFontSize
            || current.readerTranslationId != updated.readerTranslationId
            || current.showStrongsHints != updated.showStrongsHints
            || current.devotionalFontSize != updated.devotionalFontSize
            || current.planNotification != updated.planNotification
            || current.planNotificationHour != updated.planNotificationHour
            || current.planNotificationMinute != updated.planNotificationMinute
            || current.aiEnabled != updated.aiEnabled
            || current.reviewMarksEnabled != updated.reviewMarksEnabled else { return }
        try database.updateSettings { settings in
            overwrite(&settings, with: ledger)
        }
    }

    fileprivate static func overwrite(
        _ settings: inout UserSettings,
        with ledger: LampSharedPreferenceLedger
    ) {
        let standard = UserSettings()
        for (key, field) in ledger.fields {
            switch key {
            case "reader.fontSize":
                if case .some(.number(let value)) = field.value {
                    settings.readerFontSize = Float(value)
                } else if field.value == nil {
                    settings.readerFontSize = standard.readerFontSize
                }
            case "reader.defaultTranslationID":
                if case .some(.string(let value)) = field.value {
                    settings.readerTranslationId = value
                } else if field.value == nil {
                    settings.readerTranslationId = standard.readerTranslationId
                }
            case "reader.showStrongsHints":
                if case .some(.boolean(let value)) = field.value {
                    settings.showStrongsHints = value
                } else if field.value == nil {
                    settings.showStrongsHints = standard.showStrongsHints
                }
            case "devotional.fontSize":
                if case .some(.number(let value)) = field.value {
                    settings.devotionalFontSize = Float(value)
                } else if field.value == nil {
                    settings.devotionalFontSize = standard.devotionalFontSize
                }
            case "plans.reminder.enabled":
                if case .some(.boolean(let value)) = field.value {
                    settings.planNotification = value
                } else if field.value == nil {
                    settings.planNotification = standard.planNotification
                }
            case "plans.reminder.hour":
                if case .some(.integer(let value)) = field.value {
                    settings.planNotificationHour = value
                } else if field.value == nil {
                    settings.planNotificationHour = standard.planNotificationHour
                }
            case "plans.reminder.minute":
                if case .some(.integer(let value)) = field.value {
                    settings.planNotificationMinute = value
                } else if field.value == nil {
                    settings.planNotificationMinute = standard.planNotificationMinute
                }
            case LampPreferenceDefaults.aiFeaturesKey:
                // A choice, never a clearing: none leaves this device's own.
                if case .some(.boolean(let value)) = field.value {
                    settings.aiEnabled = value
                }
            case LampPreferenceDefaults.writingReviewMarksKey:
                if case .some(.boolean(let value)) = field.value {
                    settings.reviewMarksEnabled = value
                }
            default:
                break
            }
        }
    }
}

/// Whether `endpoint` is still the server this device syncs with: a check
/// that waited may have outlasted a switch of server, or sync turned off.
@MainActor
func isActiveLibraryEndpoint(_ endpoint: any LibraryEndpoint, checks: SyncCoordinator = .shared) -> Bool {
    LampExactID.same(librarySource(for: checks.activeStorage), endpoint.librarySource)
}

// MARK: - Design B: settings in the bundle

extension UserSettingsSyncManager {
    /// The settings and preference bases for the bundle, kept apart from the
    /// archive's: the revisions they were taken at are the bundle's own.
    func bundleSource(for storage: ModuleStorage) -> String {
        Self.bundlePrefix + syncSource(for: storage)
    }

    /// The bundle's settings and completed readings merged into this device
    /// now, and what the pass's one bundle write should carry back.
    ///
    /// The merge is a SQLite file merge that applies as it goes, so it runs
    /// here, before the write, rather than in `change`, which must only
    /// compute. `change` then checks the bundle still holds what was merged.
    ///
    /// The shared preferences that `leaving` names are left to the
    /// preferences' own merge.
    fileprivate nonisolated func prepareSettings(
        for bundle: LampSyncSettingsBundle, leaving: @Sendable (UserSettings) -> Set<String>,
        base: SettingsSyncBase?, database: UserDatabase
    ) throws -> BundleSettingsParticipant {
        let ledger = LampSyncBundleLedgers.planProgress(in: bundle)
        let merged = try bundle.userSettings.map {
            try mergeRemoteData($0, planLedger: ledger, leaving: leaving, base: base, into: database)
        }
        // Plan progress after the settings database, which carries what
        // phones without it changed, and before that database is copied to
        // publish, so phones without it see what the ledger changed.
        let planChanged = try database.applyPlanProgress(joining: ledger.map { [$0] } ?? [])
        try database.checkpointForSync()
        let portable = try portableSettingsData(from: database.databaseURL, replacing: merged?.remoteSettings)
        let publishes = shouldPublish(portable.settings, readingIDs: portable.readingIDs, after: merged) || planChanged
        return BundleSettingsParticipant(
            mergedAgainst: bundle.userSettings,
            publish: publishes ? portable.data : nil,
            settings: portable.settings,
            readingIDs: publishes ? portable.readingIDs : (merged?.readingIDs ?? portable.readingIDs)
        )
    }

    /// The settings of a bundle and of the copies iCloud kept beside it, put
    /// together from those alone: nothing of this device's goes in, and
    /// nothing here is changed. The pass that follows merges the result as it
    /// does any bundle, against what this device last agreed. So a copy that
    /// is taken back before the write leaves nothing behind, and one that is
    /// this device's own lost write isn't held against what the others say.
    ///
    /// The copies share no agreement, so they are merged without one, in a
    /// scratch database that starts as the oldest row has them: readings as a
    /// union, and each setting from the latest row where it isn't a new
    /// installation's. Oldest first, because a row says only when any of it
    /// last changed: an old value joined with a later row would pass for that
    /// one's, and hold off a row dated between them. Rows of one date go by
    /// their bytes, so that whichever copy is the current one, every device
    /// comes to the same. Were the installed values not to be read, the latest
    /// row would stand whole, and two of one date throw.
    ///
    /// The shared preferences are `joined`, by the time each was set, and the
    /// settings say what they say. A row can say otherwise because its phone
    /// has chosen since, or because it has yet to take what the preferences
    /// say, and nothing here tells the two apart. Nil where no copy has
    /// settings.
    fileprivate nonisolated func combineSettings(
        of copies: [LampSyncSettingsBundle], joined: LampSharedPreferenceLedger
    ) throws -> (data: Data, progress: LampSyncPlanProgress?)? {
        let rows = try copies.compactMap { copy in
            try copy.userSettings.map {
                (data: $0, rows: try libraryRows(in: $0), ledger: LampSyncBundleLedgers.planProgress(in: copy))
            }
        }.sorted {
            let (one, other) = ($0.rows.settings.updatedAt, $1.rows.settings.updatedAt)
            return one == other ? $0.data.lexicographicallyPrecedes($1.data) : one < other
        }
        guard let first = rows.first?.rows, let latest = rows.last?.rows.settings else { return nil }
        // Named as `TemporaryFileSweeper` knows, in case the app is stopped.
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("lamp-settings-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let scratch = UserDatabase(directory: directory, notifies: false)
        defer { scratch.closeDatabase() }
        try scratch.replaceSettings(with: first.settings, readings: first.readings)
        for (_, copy, ledger) in rows.dropFirst() {
            try Task.checkCancellation()
            _ = try mergeRemoteRows(
                copy.settings, readings: copy.readings, planLedger: ledger, base: nil, into: scratch
            )
            // Taking a reading dates the settings now.
            try scratch.dateSettings(copy.settings.updatedAt)
        }
        try scratch.applyPlanProgress(joining: copies.compactMap(LampSyncBundleLedgers.planProgress(in:)))
        try scratch.dateSettings(latest.updatedAt)
        try scratch.checkpointForSync()
        let portable = try portableSettingsData(from: scratch.databaseURL, replacing: latest) {
            SharedPreferenceArchiveSync.overwrite(&$0, with: joined)
        }
        return (portable.data, try scratch.planProgress())
    }
}

fileprivate struct BundleSettingsParticipant {
    let mergedAgainst: Data?
    let publish: Data?
    let settings: UserSettings
    let readingIDs: [String]

    nonisolated func change(_ bundle: inout LampSyncSettingsBundle) throws {
        guard bundle.userSettings == mergedAgainst else { throw LibrarySyncPass.BundleMoved() }
        if let publish { bundle.userSettings = publish }
    }
}

/// One preparation per snapshot. Core calls contribute synchronously on
/// the store's executor, possibly more than once, before committing on main.
final class PhoneSettingsPart: LampSyncLibraryPass.SettingsPart {
    private struct Prepared {
        let settings: BundleSettingsParticipant
        let preferences: LampSharedPreferenceLedger.Merge
        let progress: LampSyncPlanProgress?
    }

    /// What a run that puts copies together writes, and it keeps nothing here:
    /// this device's settings are left to the pass that follows.
    private struct Combined {
        let mergedAgainst: Data?
        let publish: Data?
        let preferences: LampSharedPreferenceLedger
        let progress: LampSyncPlanProgress?
    }

    private let source: String
    private let defaults: UserDefaults
    private let database: UserDatabase
    private let reading: LampBookReadingStateStore
    /// Whether this phone has just put copies of the bundle together.
    private let followsCopies: Bool
    private var prepared: Prepared?
    private var combined: Combined?
    @MainActor private var saving: Task<[String: String], Error>?

    // An edit during the write has no new agreement. Keep only the revision
    // seen on the server, so the next merge can distinguish our own write
    // from another device changing that field again.
    private var pendingKey: String { "PhoneSettingsPart.pendingRevisions.v1." + source }

    init(source: String, defaults: UserDefaults, database: UserDatabase, reading: LampBookReadingStateStore,
         followsCopies: Bool = false) {
        self.source = source
        self.defaults = defaults
        self.database = database
        self.reading = reading
        self.followsCopies = followsCopies
    }

    // Only the opening snapshot feeds the file plan. A write retry
    // prepares settings again after the file actions have finished.
    @MainActor var beforeGather: ((LampSyncLibraryManifest) async throws -> Void)?
    @MainActor private(set) var opened: LampSyncSettingsStore.Snapshot?

    @MainActor func receive(_ snapshot: LampSyncSettingsStore.Snapshot) async throws {
        opened = opened ?? snapshot
        combined = nil
        guard snapshot.versions.isEmpty else {
            // No safety copy: this run deletes nothing, and the next makes
            // one by the manifest it will go by.
            #if DEBUG
            try await LibrarySyncPass.afterSafetyCheck?()
            #endif
            combined = try await combine(snapshot, manager: .shared)
            return
        }
        try await beforeGather?(snapshot.bundle.manifest)
        beforeGather = nil
        let previous = LampSyncPreferenceState.cached(for: source, in: defaults, key: SharedPreferenceArchiveSync.baseKey)
        let base = defaults.data(forKey: UserSettingsSyncManager.readingsBaseKey).flatMap {
            try? JSONDecoder().decode(UserSettingsSyncManager.SettingsSyncBase.self, from: $0)
        }
        prepared = try await prepare(snapshot, base: LampExactID.same(base?.source, source) ? base : nil,
                                     previous: previous, manager: .shared)
    }

    @concurrent private func combine(
        _ snapshot: LampSyncSettingsStore.Snapshot, manager: UserSettingsSyncManager
    ) async throws -> Combined {
        let copies = [snapshot.bundle] + snapshot.versions.map(\.bundle)
        let joined = copies.dropFirst().reduce(snapshot.bundle.preferences) { $0.joined(with: $1.preferences) }
        let settings = try manager.combineSettings(of: copies, joined: joined)
        return Combined(mergedAgainst: snapshot.bundle.userSettings, publish: settings?.data,
                        preferences: joined, progress: settings?.progress)
    }

    @concurrent private func prepare(
        _ snapshot: LampSyncSettingsStore.Snapshot, base: UserSettingsSyncManager.SettingsSyncBase?,
        previous: LampSharedPreferenceLedger?, manager: UserSettingsSyncManager
    ) async throws -> Prepared {
        #if DEBUG
        LibrarySyncPass.readingRecords?()
        #endif
        let remote = snapshot.bundle.preferences
        var comparison = previous
        if let pending = defaults.dictionary(forKey: pendingKey) as? [String: String] {
            var fields = previous?.fields ?? [:]
            for (key, revision) in pending where remote.fields[key]?.revision == revision {
                fields[key] = remote.fields[key]
            }
            comparison = .init(fields: fields)
        }
        // The row that copies were put together in says what their preferences
        // say, which would undo a choice this device has in its own row, or
        // has made since. So one that isn't as agreed stays here, for the
        // preferences' merge below to settle.
        let agreed = followsCopies ? comparison : nil
        let settings = try manager.prepareSettings(for: snapshot.bundle, leaving: { own in
            guard let agreed else { return [] }
            let now = SharedPreferenceArchiveSync.projectedValues(from: own, base: agreed)
            return Set(remote.fields.keys.filter { now[$0] != agreed.fields[$0]?.value })
        }, base: base, database: database)
        let preferences = try LampSharedPreferenceLedger.merge(
            local: SharedPreferenceArchiveSync.projectedValues(from: settings.settings, base: comparison),
            base: comparison, remote: remote
        )
        return Prepared(settings: settings, preferences: preferences, progress: try database.planProgress())
    }

    func contribute(_ bundle: inout LampSyncSettingsBundle) throws {
        if let combined {
            guard bundle.userSettings == combined.mergedAgainst else { throw LibrarySyncPass.BundleMoved() }
            if let publish = combined.publish { bundle.userSettings = publish }
            bundle.preferences = combined.preferences
            if let progress = combined.progress {
                try LampSyncBundleLedgers.Contribution(personal: .init(), planProgress: progress).apply(to: &bundle)
            }
            return
        }
        guard let prepared else { throw LampSyncBundlePass.PrepareAgain() }
        try prepared.settings.change(&bundle)
        bundle.preferences = prepared.preferences.publishable
        if let progress = prepared.progress {
            try LampSyncBundleLedgers.Contribution(personal: .init(), planProgress: progress).apply(to: &bundle)
        }
    }

    @MainActor func committed(_ written: LampSyncSettingsStore.Snapshot) throws {
        guard combined == nil else { return }
        guard let prepared else { throw LibrarySyncPass.BundleMoved() }
        let settings = prepared.settings
        let base = UserSettingsSyncManager.SettingsSyncBase(
            source: source, token: LampSyncConditionalWrite.token(for: written.revision),
            readingIDs: settings.readingIDs, settings: settings.settings
        )
        defaults.set(try JSONEncoder().encode(base), forKey: UserSettingsSyncManager.readingsBaseKey)
        database.clearUnsyncedChanges(through: settings.settings.updatedAt, defaults: defaults)
        if let book = LampSyncBundleLedgers.bookReading(in: written.bundle), reading.merge(book) {
            NotificationCenter.default.post(name: .bookReadingDidChange, object: nil)
        }
        // The protocol has no async commit. The controller joins this
        // work even when saving the file records subsequently fails.
        saving = Task.detached { [database] in
            let original = SharedPreferenceArchiveSync.projectedValues(from: settings.settings, base: nil)
            var pending: [String: String] = [:]
            try database.updateSettingsIfChanged { current in
                let now = SharedPreferenceArchiveSync.projectedValues(from: current, base: nil)
                let applicable = prepared.preferences.applicable.fields.filter { key, field in
                    guard now[key] != original[key] else { return true }
                    pending[key] = field.revision
                    return false
                }
                SharedPreferenceArchiveSync.overwrite(&current, with: .init(fields: applicable))
            }
            if let progress = LampSyncBundleLedgers.planProgress(in: written.bundle) {
                try database.applyPlanProgress(joining: [progress])
            }
            return pending
        }
    }

    @MainActor func finish() async throws {
        guard let saving, let prepared else { return }
        let pending = try await saving.value
        let agreed = prepared.preferences.baseline.fields.filter { pending[$0.key] == nil }
        try LampSyncPreferenceState.remember(.init(fields: agreed), for: source, in: defaults,
                                             key: SharedPreferenceArchiveSync.baseKey)
        defaults.set(pending.isEmpty ? nil : pending, forKey: pendingKey)
    }
}

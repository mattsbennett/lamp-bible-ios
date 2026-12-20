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
    /// The listing a probe last started a pass for. A file this device does
    /// not take, or a record a pass leaves as it was, would otherwise read as
    /// work on every probe, and start a pass every two minutes for ever.
    private var listingActedOn: [String: String]?

    private static let readingsBaseKey = "UserSettingsSync.readingsBase.v1"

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

    private func cachedReadingsBase() -> SettingsSyncBase? {
        guard let data = UserDefaults.standard.data(forKey: Self.readingsBaseKey),
              let base = try? JSONDecoder().decode(SettingsSyncBase.self, from: data) else {
            return nil
        }
        return base
    }

    /// The settings and readings this device last agreed on with the
    /// endpoint: the base a merge with its bundle is taken against.
    private func readingsBase(for source: String) -> SettingsSyncBase? {
        guard let base = cachedReadingsBase(), base.source == source else { return nil }
        return base
    }

    private func rememberReadingsBase(
        for source: String,
        token: String?,
        settings: UserSettings,
        readingIDs: [String],
        legacyRevision: String? = nil
    ) throws {
        let base = SettingsSyncBase(
            source: source,
            token: token,
            readingIDs: readingIDs,
            settings: settings,
            legacyRevision: legacyRevision
        )
        UserDefaults.standard.set(
            try JSONEncoder().encode(base),
            forKey: Self.readingsBaseKey
        )
    }

    private init() {}

    /// A new installation's settings, the base of a merge with no shared
    /// history. Nil only if the migrations fail, as they would at launch.
    private lazy var factorySettings: UserSettings? = {
        do { return try UserDatabase.shared.factorySettings() } catch {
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
                await self?.pollForRemoteChanges()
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

            guard UserDatabase.shared.hasUnsyncedChanges else {
                print("[UserSettingsSync] Debounce fired but no unsynced changes")
                return
            }

            guard let storage = await self?.getStorage() else {
                print("[UserSettingsSync] Debounce fired but no storage available")
                return
            }
            // A library still in the earlier shape syncs nothing until it moves.
            if let endpoint = libraryEndpoint(for: storage), LibrarySyncPass.isInUse(at: endpoint) {
                LibrarySyncPass.schedule(on: endpoint, after: 0)
            }
        }
    }

    // MARK: - Polling

    private func pollForRemoteChanges() async {
        guard let storage = SyncCoordinator.shared.activeStorage else { return }
        guard await storage.isAvailable() else {
            // What the last check found missing is unconfirmed while the
            // library can't be reached.
            SyncCoordinator.shared.libraryUnreachable(storage: storage)
            return
        }
        await pollForRemoteChanges(storage: storage)
    }

    func pollForRemoteChanges(storage: ModuleStorage) async {
        // The settings bundle: one HEAD says whether anyone else wrote, and
        // a pass runs only then or with something of this device's to send.
        if let endpoint = libraryEndpoint(for: storage),
           let revision = LibrarySyncPass.bundleRevision(for: endpoint.librarySource) {
            // Or deck files a pull couldn't fetch, on their own delays.
            var due = await LibrarySyncPass.hasLocalWork(at: endpoint)
            // Not once polling stopped, as the app left the foreground (its
            // own flush sends what's waiting), nor for a server no longer
            // synced with: either can happen while a check here waits.
            guard !Task.isCancelled, isActiveLibraryEndpoint(endpoint) else { return }
            due = due || PresentationDeckSync.claimRetry()
            if !due {
                due = (try? await LampSyncSettingsStore.hasChanged(since: revision, in: endpoint)) ?? true
            }
            if !due {
                // The bundle has not moved, but a module file can still have.
                due = await listedFoldersHaveWork(at: endpoint)
            }
            guard due, !Task.isCancelled, isActiveLibraryEndpoint(endpoint) else { return }
            do {
                try await LibrarySyncPass.runIfMigrated(storage: endpoint)
            } catch {
                print("[UserSettingsSync] Poll: library pass failed: \(error)")
            }
            return
        }
    }

    /// Whether the module and deck folders hold anything this device has not
    /// taken: a file replaced or dropped in by hand on the server, or taken
    /// away, which touches no bundle and so no bundle probe sees. One Depth:1
    /// listing a folder and no file read, every two minutes, as the Mac does.
    private func listedFoldersHaveWork(at endpoint: any LibraryEndpoint) async -> Bool {
        guard Date().timeIntervalSince(listingProbedAt) >= 120 else { return false }
        listingProbedAt = Date()
        let source = endpoint.librarySource
        guard let recorded = try? ModuleDatabase.shared.libraryRecords(source: source)
                .listedRevisions(in: source) else { return false }
        let listing: [String: String]
        do {
            listing = try await LampSyncFilePlan.listing(in: endpoint, recorded: recorded)
        } catch {
            // The files couldn't be checked: the missing-module marks are
            // unconfirmed until a pass gets through.
            SyncCoordinator.shared.libraryCheckStarted(source: source)
            SyncCoordinator.shared.libraryCheckFailed(source: source, reason: error.localizedDescription)
            return false
        }
        // A module the last pass didn't find, back as it was, or a library
        // reachable again after a failed check: no revision moved, but the
        // marks are settled only by a pass, so neither waits on a change.
        // A folder that couldn't be listed is tried again by a pass each
        // time: an empty one listed again looks no different here.
        let missing = SyncCoordinator.shared.missingModules[source] ?? [:]
        let reappeared = missing.contains { path, cause in
            switch cause {
            case .notOnServer: listing[path] != nil
            case .folderNotListed: true
            case .unrecordedTombstone: false
            }
        }
        if reappeared || SyncCoordinator.shared.uncheckedLibraries[source] != nil {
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
        let needsPublish: Bool
        let readingIDs: [String]
    }

    private func comparableSettings(_ settings: UserSettings) -> UserSettings {
        var value = settings
        value.updatedAt = .distantPast
        return value
    }

    struct SettingsMergePlan {
        /// The settings this device takes: the other device's, or both
        /// devices' edits merged. Nil when its own stand.
        let settings: UserSettings?
        let settlesKeepsSeed: Bool
        let readings: [CompletedReading]
        var readingIDs: [String] { readings.map(\.id) }
        let needsPublish: Bool
    }

    /// Each setting from the device that changed it since `base`. One both
    /// changed goes to the later edit, judged by the row's time since no
    /// setting keeps its own, and to the remote's on a tie, as this device
    /// is the one arriving.
    static func mergingFields(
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
        take(\.selectedPlanIds)
        take(\.planInAppBible)
        take(\.planExternalBible)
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

    func planSettingsMerge(
        localSettings: UserSettings,
        localReadings: [CompletedReading],
        remoteSettings: UserSettings,
        remoteReadings: [CompletedReading],
        base: SettingsSyncBase?,
        keepsAreSeeded: Bool = false
    ) throws -> SettingsMergePlan {
        // Settings changed on both devices since they last agreed are merged
        // setting by setting. Refused, as they were, they failed the whole
        // library pass, and every pass after, as nothing moved the base. The
        // merge is then this device's edit to the row the remote holds.
        var merged: UserSettings?
        // A pre-upgrade base has no keeps. The upgrade's three places
        // would look like a later edit even if only a font changed here.
        let settlesKeepsSeed = keepsAreSeeded && remoteSettings.continueKeeps != nil
        var local = localSettings
        if settlesKeepsSeed { local.continueKeeps = nil }
        // With no shared history, this device is joining a library. A
        // setting it holds as installed is nobody's choice, so it never
        // stands against one the library holds: taking the newer row whole
        // let a fresh install, its row stamped at install, reset every
        // other device's settings. Each setting is merged against the
        // installed value instead, and one both changed goes to the later.
        if base == nil, let factorySettings {
            merged = Self.mergingFields(
                base: factorySettings, local: local, remote: remoteSettings
            )
        }
        // An older build can drop the column even when only its row
        // changed. Restore the choice and publish it back in that case too.
        let missingKeeps = (local.continueKeeps == nil) != (remoteSettings.continueKeeps == nil)
        if let base, missingKeeps || LampSyncThreeWayValue.decide(
            base: comparableSettings(base.settings),
            local: comparableSettings(localSettings),
            remote: comparableSettings(remoteSettings)
        ) == .conflict {
            merged = Self.mergingFields(
                base: base.settings, local: local, remote: remoteSettings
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
            settlesKeepsSeed: settlesKeepsSeed,
            readings: corePlan.readingIDs.sorted().compactMap { corePlan.readings[$0] },
            needsPublish: corePlan.needsPublish || keepsLocalSettings
        )
    }

    /// The saved base identifies deletions. Without it, reading rows must
    /// already agree after a guarded first upload or fresh installation.
    private func mergeRemoteData(
        _ remoteData: Data,
        base: SettingsSyncBase?
    ) throws -> MergeResult {
        let tempURL = FileManager.default.temporaryDirectory
            .appendingPathComponent(UUID().uuidString)
            .appendingPathExtension("db")
        defer { try? FileManager.default.removeItem(at: tempURL) }

        try remoteData.write(to: tempURL)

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
        return try mergeRemoteRows(remoteSettings, readings: remoteReadings, base: base, into: .shared)
    }

    func mergeRemoteRows(
        _ remoteSettings: UserSettings, readings remoteReadings: [CompletedReading],
        base: SettingsSyncBase?, into database: UserDatabase
    ) throws -> MergeResult {
        let local = try database.syncSnapshot()
        let plan = try planSettingsMerge(
            localSettings: local.settings,
            localReadings: local.readings,
            remoteSettings: remoteSettings,
            remoteReadings: remoteReadings,
            base: base,
            keepsAreSeeded: local.keepsAreSeeded
        )

        // Merge settings FIRST — before readings sync, which bumps updated_at
        // and would make the local always look newer than remote.
        let settingsUpdated: Bool
        if plan.settings != nil || plan.settlesKeepsSeed {
            // The plan has already chosen field by field; a merge keeps the
            // later row's time, which need not be newer than this device's.
            settingsUpdated = try database.mergeSettings(
                from: plan.settings, force: true, settlingKeepsSeed: plan.settlesKeepsSeed
            )
        } else {
            settingsUpdated = false
        }

        let readingsChanged = try database.syncCompletedReadings(
            with: plan.readings
        )

        if readingsChanged || settingsUpdated {
            print("[UserSettingsSync] Merged: readings \(readingsChanged ? "changed" : "unchanged"), settings \(settingsUpdated ? "updated" : "unchanged")")
            database.notifySyncChange()
        }

        return MergeResult(
            needsPublish: plan.needsPublish,
            readingIDs: plan.readingIDs
        )
    }

    private struct PortableSettingsSnapshot {
        let data: Data
        let settings: UserSettings
        let readingIDs: [String]
    }

    private func portableSettingsData(from localURL: URL) throws -> PortableSettingsSnapshot {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("lamp-settings-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let copyURL = directory.appendingPathComponent("user.db")
        try FileManager.default.copyItem(at: localURL, to: copyURL)
        let snapshot: (UserSettings, [String]) = try {
            let queue = try DatabaseQueue(path: copyURL.path)
            _ = try queue.writeWithoutTransaction { db in
                try db.execute(sql: "UPDATE user_settings SET sync_settings_json = NULL WHERE id = 1")
                // A switch and the provider it can restore belong to this device.
                try db.execute(sql: "DROP TABLE IF EXISTS sync_backend_transition")
                try db.execute(sql: "DROP TABLE IF EXISTS local_flags")
                // The plan ledger travels in the bundle's own part.
                try db.execute(sql: "DROP TABLE IF EXISTS plan_progress")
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
    private static let baseKey = "SharedPreferenceArchiveSync.bases.v1"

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
        let local = projectedValues(from: UserDatabase.shared.getSettings(), base: previous)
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

    private static func projectedValues(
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

    private static func rounded(_ value: Float) -> Double {
        (Double(value) * 1000).rounded() / 1000
    }

    private static func apply(_ ledger: LampSharedPreferenceLedger) throws {
        let current = UserDatabase.shared.getSettings()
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
        try UserDatabase.shared.updateSettings { settings in
            overwrite(&settings, with: ledger)
        }
    }

    private static func overwrite(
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
func isActiveLibraryEndpoint(_ endpoint: any LibraryEndpoint) -> Bool {
    libraryEndpoint(for: SyncCoordinator.shared.activeStorage)?.librarySource == endpoint.librarySource
}

// MARK: - Design B: settings in the bundle

extension UserSettingsSyncManager {
    /// The settings and preference bases for the bundle, kept apart from the
    /// archive's: the revisions they were taken at are the bundle's own.
    func bundleSource(for storage: ModuleStorage) -> String {
        "bundle:" + syncSource(for: storage)
    }

    /// The bundle's settings and completed readings merged into this device
    /// now, and what the pass's one bundle write should carry back.
    ///
    /// The merge is a SQLite file merge that applies as it goes, so it runs
    /// here, before the write, rather than in `change`, which must only
    /// compute. `change` then checks the bundle still holds what was merged.
    ///
    /// `versions` are copies another device wrote that iCloud kept beside
    /// the current one rather than refusing. One of them may be this
    /// device's own lost write, recorded as its base when it returned; a
    /// three-way merge against that base would read the current copy's
    /// older values as edits and undo it. So with versions present the base
    /// is set aside: each version, then the current copy, is merged without
    /// one (readings as a union, settings field by field by time), and the
    /// result is published, which resolves them.
    func bundleParticipants(
        for bundle: LampSyncSettingsBundle?,
        versions: [LampSyncSettingsBundle] = [],
        storage: ModuleStorage
    ) throws -> [any SettingsBundleParticipant] {
        let source = bundleSource(for: storage)
        let remote = bundle?.userSettings
        var merged: MergeResult?
        if versions.isEmpty {
            if let remote {
                merged = try mergeRemoteData(remote, base: readingsBase(for: source))
            }
        } else {
            for version in versions {
                if let data = version.userSettings { _ = try mergeRemoteData(data, base: nil) }
            }
            if let remote { merged = try mergeRemoteData(remote, base: nil) }
        }
        // Plan progress after the settings database, which carries what
        // phones without it changed, and before that database is copied to
        // publish, so phones without it see what the ledger changed.
        let planChanged = try UserDatabase.shared.applyPlanProgress(
            joining: ([bundle] + versions).compactMap {
                $0.flatMap(LampSyncBundleLedgers.planProgress(in:))
            }
        )
        try UserDatabase.shared.checkpointForSync()
        let portable = try portableSettingsData(from: UserDatabase.shared.databaseURL)
        let publishes = remote == nil || merged?.needsPublish == true || !versions.isEmpty
            || planChanged
        let settings = BundleSettingsParticipant(
            source: source,
            mergedAgainst: remote,
            publish: publishes ? portable.data : nil,
            settings: portable.settings,
            readingIDs: publishes ? portable.readingIDs : (merged?.readingIDs ?? portable.readingIDs)
        )
        var participants: [any SettingsBundleParticipant] = [
            settings, SharedPreferenceArchiveSync.BundleParticipant(source: source)
        ]
        if let progress = try UserDatabase.shared.planProgress() {
            participants.append(PlanProgressParticipant(contribution: progress))
        }
        let reading = BookReadingState.store()
        let readingChanged = ([bundle] + versions)
            .compactMap { $0.flatMap(LampSyncBundleLedgers.bookReading(in:)) }
            .reduce(false) { reading.merge($1) || $0 }
        if readingChanged { BookReadingParticipant.announce() }
        participants.append(BookReadingParticipant(contribution: reading.ledger()))
        return participants
    }

    fileprivate func rememberBundleSettings(
        source: String, revision: String, settings: UserSettings, readingIDs: [String]
    ) throws {
        try rememberReadingsBase(
            for: source, token: LampSyncConditionalWrite.token(for: revision),
            settings: settings, readingIDs: readingIDs
        )
        UserDatabase.shared.clearUnsyncedChanges(through: settings.updatedAt)
    }
}

@MainActor
private struct BundleSettingsParticipant: SettingsBundleParticipant {
    let source: String
    let mergedAgainst: Data?
    let publish: Data?
    let settings: UserSettings
    let readingIDs: [String]

    func change(_ bundle: inout LampSyncSettingsBundle, now: Int64) throws {
        guard bundle.userSettings == mergedAgainst else { throw LibrarySyncPass.BundleMoved() }
        if let publish { bundle.userSettings = publish }
    }

    func committed(_ written: LampSyncSettingsStore.Snapshot) throws {
        try UserSettingsSyncManager.shared.rememberBundleSettings(
            source: source, revision: written.revision, settings: settings, readingIDs: readingIDs
        )
    }
}

/// Plan progress: this device's whole ledger joined into the bundle's on
/// every pass, which is what puts the part back when an app from before it
/// wrote the bundle without it.
@MainActor
private struct PlanProgressParticipant: SettingsBundleParticipant {
    let contribution: LampSyncPlanProgress

    func change(_ bundle: inout LampSyncSettingsBundle, now: Int64) throws {
        try LampSyncBundleLedgers.Contribution(
            personal: LampPersonalDeletionLedger(), planProgress: contribution
        ).apply(to: &bundle)
    }

    /// Marks another device wrote while this pass was retrying its write
    /// were never applied here. Applied now, the next pass sends them on to
    /// phones without plan progress.
    func committed(_ written: LampSyncSettingsStore.Snapshot) throws {
        guard let progress = LampSyncBundleLedgers.planProgress(in: written.bundle) else { return }
        try UserDatabase.shared.applyPlanProgress(joining: [progress])
    }
}

/// Where each book was left and what is bookmarked in it: this device's whole
/// record joined into the bundle's on every pass, as plan progress is.
@MainActor
private struct BookReadingParticipant: SettingsBundleParticipant {
    let contribution: LampSyncBookReading

    func change(_ bundle: inout LampSyncSettingsBundle, now: Int64) throws {
        try LampSyncBundleLedgers.Contribution(
            personal: LampPersonalDeletionLedger(), bookReading: contribution
        ).apply(to: &bundle)
    }

    /// What another device wrote while this pass retried its write.
    func committed(_ written: LampSyncSettingsStore.Snapshot) throws {
        guard let reading = LampSyncBundleLedgers.bookReading(in: written.bundle),
              BookReadingState.store().merge(reading) else { return }
        Self.announce()
    }

    static func announce() {
        NotificationCenter.default.post(name: .bookReadingDidChange, object: nil)
    }
}

extension SharedPreferenceArchiveSync {
    /// The preference ledger, which the merge settles without touching this
    /// device, so it runs in `change`; what the written bundle settled is
    /// applied after.
    @MainActor
    final class BundleParticipant: SettingsBundleParticipant {
        let source: String
        let defaults: UserDefaults
        private var settled: LampSharedPreferenceLedger.Merge?

        init(source: String, defaults: UserDefaults = .standard) {
            self.source = source
            self.defaults = defaults
        }

        func change(_ bundle: inout LampSyncSettingsBundle, now: Int64) throws {
            let previous = LampSyncPreferenceState.cached(for: source, in: defaults, key: baseKey)
            let local = projectedValues(from: UserDatabase.shared.getSettings(), base: previous)
            let merged = try LampSharedPreferenceLedger.merge(
                local: local, base: previous, remote: bundle.preferences
            )
            if merged.publishable != bundle.preferences && !merged.publishable.fields.isEmpty {
                bundle.preferences = merged.publishable
            }
            settled = merged
        }

        func committed(_ written: LampSyncSettingsStore.Snapshot) throws {
            guard let settled else { return }
            try apply(settled.applicable)
            try LampSyncPreferenceState.remember(settled.baseline, for: source, in: defaults, key: baseKey)
        }
    }
}

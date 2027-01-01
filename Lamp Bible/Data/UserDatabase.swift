//
//  UserDatabase.swift
//  Lamp Bible
//
//  Created by Matthew Bennett on 2025-01-12.
//

import Foundation
import GRDB
import LampCore
import LampModuleKit

/// Notification posted when UserDatabase detects remote changes (from any sync provider)
extension Notification.Name {
    static let userDatabaseDidChange = Notification.Name("userDatabaseDidChange")
}

/// Manages user settings and completed readings with sync support
class UserDatabase {
    private static let appDirectory = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
        .appendingPathComponent("UserData")
    #if DEBUG && targetEnvironment(simulator)
    static let shared = UserDatabase(directory: StudyUITestLibrary.current?.root.appendingPathComponent("UserData"))
    #else
    static let shared = UserDatabase()
    #endif

    private var dbQueue: DatabaseQueue?
    private let localURL: URL
    let databaseExistedAtLaunch: Bool
    /// False for a scratch copy, whose changes are nobody's to hear of.
    private let notifies: Bool
    private var fileMonitorSource: DispatchSourceFileSystemObject?
    private var fileDescriptor: Int32 = -1
    private var debounceWorkItem: DispatchWorkItem?

    /// Settings are read from dozens of call sites, several of them inside
    /// SwiftUI view bodies, so the singleton row is memoised and invalidated on
    /// every write path.
    private var cachedSettings: UserSettings?
    private let cacheLock = NSLock()

    /// Memoised as well: a picture is saved where nothing can wait for a read.
    private var cachedLastWipe: Result<Int64?, Error> = .failure(DatabaseError(message: "Database not initialized"))

    /// Timestamp of the most recent write we made ourselves. The file monitor
    /// sees those writes too and would otherwise re-post a notification we have
    /// already sent directly — doubling every downstream refresh.
    private var lastLocalWriteAt: Date = .distantPast
    private let localWriteLock = NSLock()
    private let localWriteSuppressionWindow: TimeInterval = 1.0

    private static let lastExportedAtKey = "UserDatabase.lastExportedAt"
    static let libraryNoteKey = "library.showUpgradeNote"

    /// True when local changes have been made that haven't been exported yet
    var hasUnsyncedChanges: Bool {
        Self.hasUnsyncedChanges(in: getSettings())
    }

    static func hasUnsyncedChanges(in settings: UserSettings, defaults: UserDefaults = .standard) -> Bool {
        let lastExported = defaults.object(forKey: lastExportedAtKey) as? Date ?? .distantPast
        return settings.updatedAt > lastExported
    }

    init(directory: URL? = nil, notifies: Bool = true) {
        self.notifies = notifies
        // Always use local storage - sync happens via ModuleSyncManager
        localURL = directory ?? Self.appDirectory
        databaseExistedAtLaunch = FileManager.default.fileExists(
            atPath: localURL.appendingPathComponent("user.db").path
        )

        setupDatabase(announceUpgrade: directory == nil)
        if directory == nil { startFileMonitoring() }
    }

    deinit {
        stopFileMonitoring()
    }

    // MARK: - Database Setup

    private func setupDatabase(announceUpgrade: Bool = false) {
        let dbURL = localURL.appendingPathComponent("user.db")

        // Create directory if needed
        try? FileManager.default.createDirectory(
            at: localURL,
            withIntermediateDirectories: true
        )

        // Configure GRDB
        let config = Configuration()

        do {
            let queue = try DatabaseQueue(path: dbURL.path, configuration: config)
            // v1 inserts the singleton even on a fresh install. Check before
            // running any migrations, while the two cases are still distinct.
            let upgrading = try queue.read { db in
                guard try db.tableExists("user_settings"),
                      try !db.columns(in: "user_settings").contains(where: { $0.name == "continue_keeps" })
                else { return false }
                return try Bool.fetchOne(db, sql: "SELECT EXISTS(SELECT 1 FROM user_settings WHERE id = 1)") == true
            }
            try Self.migrator(upgrading: upgrading).migrate(queue)
            dbQueue = queue
            cachedLastWipe = Result {
                try queue.read { try Int64.fetchOne($0, sql: "SELECT at FROM last_wipe WHERE id = 1") }
            }
            if upgrading && announceUpgrade {
                UserDefaults.standard.set(true, forKey: Self.libraryNoteKey)
            }
            print("[UserDB] Database initialized at: \(dbURL.path)")
        } catch {
            print("[UserDB] Failed to initialize: \(error)")
        }
    }

    /// Get the database file URL (for sync export/import)
    var databaseURL: URL {
        localURL.appendingPathComponent("user.db")
    }

    // MARK: - File Change Monitoring

    private func startFileMonitoring() {
        let dbURL = databaseURL

        fileDescriptor = open(dbURL.path, O_EVTONLY)
        guard fileDescriptor >= 0 else {
            print("[UserDB] Could not open file for monitoring: \(dbURL.path)")
            return
        }

        let source = DispatchSource.makeFileSystemObjectSource(
            fileDescriptor: fileDescriptor,
            eventMask: [.write, .extend, .rename, .delete],
            queue: .main
        )

        source.setEventHandler { [weak self] in
            self?.handleFileChange()
        }

        source.setCancelHandler { [weak self] in
            if let fd = self?.fileDescriptor, fd >= 0 {
                close(fd)
                self?.fileDescriptor = -1
            }
        }

        source.resume()
        fileMonitorSource = source
        print("[UserDB] File monitoring active")
    }

    private func handleFileChange() {
        // Debounce rapid changes
        debounceWorkItem?.cancel()
        let workItem = DispatchWorkItem { [weak self] in
            guard let self else { return }
            // Writes we made ourselves already posted a notification directly;
            // don't post a second one for the same change.
            guard !self.isRecentLocalWrite else { return }
            self.invalidateSettingsCache()
            self.notifyDatabaseChange()
        }
        debounceWorkItem = workItem
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.5, execute: workItem)
    }

    /// Record that we just wrote to the database ourselves.
    private func markLocalWrite() {
        localWriteLock.lock()
        lastLocalWriteAt = Date()
        localWriteLock.unlock()
    }

    private var isRecentLocalWrite: Bool {
        localWriteLock.lock()
        defer { localWriteLock.unlock() }
        return Date().timeIntervalSince(lastLocalWriteAt) < localWriteSuppressionWindow
    }

    private func invalidateSettingsCache() {
        cacheLock.lock()
        cachedSettings = nil
        cacheLock.unlock()
    }

    private func notifyDatabaseChange() {
        guard notifies else { return }
        DispatchQueue.main.async {
            NotificationCenter.default.post(name: .userDatabaseDidChange, object: nil)
        }
    }

    private func stopFileMonitoring() {
        fileMonitorSource?.cancel()
        fileMonitorSource = nil
    }

    /// Notify that database was updated from sync (call after importing)
    func notifyExternalChange() {
        // Imported data doesn't need re-exporting — mark as synced
        UserDefaults.standard.set(Date(), forKey: Self.lastExportedAtKey)
        invalidateSettingsCache()
        notifyDatabaseChange()
    }

    /// Refresh readers after a merged pull without claiming that its pending
    /// publish has already succeeded.
    func notifySyncChange() {
        invalidateSettingsCache()
        notifyDatabaseChange()
    }

    /// Mark that local changes have been exported
    func clearUnsyncedChanges(through exportedAt: Date = Date(), defaults: UserDefaults = .standard) {
        defaults.set(exportedAt, forKey: Self.lastExportedAtKey)
    }

    /// Close the database connection and stop file monitoring.
    /// Call before replacing the database file on disk.
    func closeDatabase() {
        stopFileMonitoring()
        invalidateSettingsCache()
        dbQueue = nil
    }

    /// Close and reopen the database from the file on disk.
    /// Call after replacing the database file to pick up new data.
    func reopenDatabase() {
        stopFileMonitoring()
        invalidateSettingsCache()
        dbQueue = nil
        setupDatabase()
        startFileMonitoring()
        // While the database was shut, every `getSettings()` handed out
        // defaults. Readers that built something from those need to know it is
        // readable again — the caller's own notification only covers the path
        // where the replacement succeeded.
        notifyDatabaseChange()
    }

    // MARK: - Migrations

    static var migrator: DatabaseMigrator {
        migrator(upgrading: false)
    }

    private static func migrator(upgrading: Bool) -> DatabaseMigrator {
        var migrator = DatabaseMigrator()

        #if DEBUG
        // Speed up development by nuking the database when schema changes
        // migrator.eraseDatabaseOnSchemaChange = true
        #endif

        migrator.registerMigration("v1_initial") { db in
            // user_settings table (singleton)
            try db.create(table: "user_settings") { t in
                t.column("id", .integer).primaryKey().defaults(to: 1)
                t.column("selected_plan_ids", .text).notNull().defaults(to: "")
                t.column("plan_in_app_bible", .integer).notNull().defaults(to: 1)
                t.column("plan_external_bible", .text)
                t.column("plan_wpm", .double).notNull().defaults(to: 183.0)
                t.column("plan_notification", .integer).notNull().defaults(to: 0)
                t.column("plan_notification_hour", .integer).notNull().defaults(to: 18)
                t.column("plan_notification_minute", .integer).notNull().defaults(to: 30)
                t.column("reader_translation_id", .text).notNull().defaults(to: "BSBs")
                t.column("reader_cross_reference_sort", .text).notNull().defaults(to: "r")
                t.column("reader_font_size", .double).notNull().defaults(to: 18.0)
                t.column("updated_at", .datetime).notNull()
            }

            // Add check constraint for singleton
            try db.execute(sql: """
                CREATE TRIGGER user_settings_singleton_insert
                BEFORE INSERT ON user_settings
                WHEN (SELECT COUNT(*) FROM user_settings) >= 1
                BEGIN
                    SELECT RAISE(ABORT, 'Only one user_settings row allowed');
                END
            """)

            // completed_readings table
            try db.create(table: "completed_readings") { t in
                t.column("id", .text).primaryKey()
                t.column("plan_id", .text).notNull()
                t.column("year", .integer).notNull()
                t.column("completed_at", .datetime).notNull()
            }

            try db.create(index: "idx_completed_readings_plan", on: "completed_readings", columns: ["plan_id"])
            try db.create(index: "idx_completed_readings_year", on: "completed_readings", columns: ["year"])

            // Insert default user settings
            try db.execute(sql: """
                INSERT INTO user_settings (id, updated_at) VALUES (1, datetime('now'))
            """)
        }

        migrator.registerMigration("v2_devotional_settings") { db in
            // Add devotional-related settings columns
            try db.alter(table: "user_settings") { t in
                t.add(column: "devotional_font_size", .double).notNull().defaults(to: 18.0)
                t.add(column: "devotional_present_font_multiplier", .double).notNull().defaults(to: 3.0)
                t.add(column: "devotional_line_spacing_bonus", .double).notNull().defaults(to: 1.0)
            }
        }

        migrator.registerMigration("v3_sync_settings") { db in
            // Add sync settings column (stored as JSON)
            try db.alter(table: "user_settings") { t in
                t.add(column: "sync_settings_json", .text)
            }
        }

        migrator.registerMigration("v4_module_settings") { db in
            // Add module-related settings columns
            try db.alter(table: "user_settings") { t in
                t.add(column: "hidden_translations", .text).notNull().defaults(to: "")
                // Changing the v4 default affects only new installs. Keep
                // LexiconLookup.earlierDefaultGreekOrder so existing installs
                // with "strongs,dodson" still resolve to the current default.
                t.add(column: "greek_lexicon_order", .text).notNull().defaults(to: "strongs,tbesg")
                t.add(column: "hebrew_lexicon_order", .text).notNull().defaults(to: "strongs,bdb")
                t.add(column: "hidden_greek_lexicons", .text).notNull().defaults(to: "")
                t.add(column: "hidden_hebrew_lexicons", .text).notNull().defaults(to: "")
                t.add(column: "show_strongs_hints", .integer).notNull().defaults(to: 0)
            }
        }

        migrator.registerMigration("v5_highlight_colors") { db in
            try db.alter(table: "user_settings") { t in
                t.add(column: "custom_highlight_colors", .text).notNull().defaults(to: "")
            }
        }

        migrator.registerMigration("v6_highlight_color_order") { db in
            try db.alter(table: "user_settings") { t in
                t.add(column: "highlight_color_order", .text).notNull().defaults(to: "")
            }
        }

        migrator.registerMigration("v7_quiz_age_group") { db in
            try db.alter(table: "user_settings") { t in
                t.add(column: "default_quiz_age_group", .text).notNull().defaults(to: "adult")
            }
        }

        migrator.registerMigration("v8_plan_reader_count") { db in
            try db.alter(table: "user_settings") { t in
                t.add(column: "plan_reader_count", .integer).notNull().defaults(to: 1)
            }
        }

        // This device's record of plans chosen and readings finished, and of
        // each undone, with when: what syncs as the settings bundle's plan
        // progress. One row, the ledger as core encodes it.
        migrator.registerMigration("v9_plan_progress") { db in
            try db.create(table: "plan_progress") { t in
                t.column("id", .integer).primaryKey()
                t.column("ledger", .blob).notNull()
            }
        }

        // Whether the AI features show, once someone has chosen: NULL until
        // then, which is not the same as off (`AIFeatures`).
        migrator.registerMigration("v10_ai_enabled") { db in
            try db.alter(table: "user_settings") { t in
                t.add(column: "ai_enabled", .boolean)
            }
        }

        // The commentary the panel opens on when none is open here: NULL
        // until someone chooses one.
        migrator.registerMigration("v11_default_commentary") { db in
            try db.alter(table: "user_settings") { t in
                t.add(column: "default_commentary_series", .text)
            }
        }

        // Whether the writing assistant's changes are marked for review,
        // once someone has chosen: NULL until then.
        migrator.registerMigration("v12_review_marks") { db in
            try db.alter(table: "user_settings") { t in
                t.add(column: "review_marks_enabled", .boolean)
            }
        }

        migrator.registerMigration("v13_backend_transition") { db in
            try db.create(table: "sync_backend_transition") { t in
                t.column("id", .integer).primaryKey()
                t.column("previous_settings_json", .text).notNull()
            }
        }

        migrator.registerMigration("v14_continue_keeps") { db in
            try db.alter(table: "user_settings") { t in
                t.add(column: "continue_keeps", .text)
            }
            try db.execute(sql: "CREATE TABLE local_flags (name TEXT PRIMARY KEY NOT NULL)")
            if upgrading {
                try db.execute(sql: "INSERT INTO local_flags VALUES ('continue_upgraded')")
            }
        }

        // How far a switch's wipe has gone (`BackendTransition.Phase`): NULL,
        // as an earlier build leaves it, before anything is erased.
        migrator.registerMigration("v15_backend_transition_phase") { db in
            // A database restored from a portable copy has no journal.
            guard try db.tableExists("sync_backend_transition") else {
                return try db.create(table: "sync_backend_transition") { t in
                    t.column("id", .integer).primaryKey()
                    t.column("previous_settings_json", .text).notNull()
                    t.column("phase", .text)
                }
            }
            try db.alter(table: "sync_backend_transition") { t in
                t.add(column: "phase", .text)
            }
        }

        // When this device was last wiped (`lastWipe`): one row, or none.
        migrator.registerMigration("v16_last_wipe") { db in
            try db.create(table: "last_wipe") { t in
                t.column("id", .integer).primaryKey()
                t.column("at", .integer).notNull()
            }
        }

        return migrator
    }

    // MARK: - User Settings Access

    private static func hasContinueUpgrade(in db: Database) throws -> Bool {
        // A database restored from a portable copy has no local flags.
        guard try db.tableExists("local_flags") else { return false }
        return try Bool.fetchOne(db, sql: """
            SELECT EXISTS(SELECT 1 FROM local_flags WHERE name = 'continue_upgraded')
            """) == true
    }

    private static func clearContinueUpgrade(in db: Database) throws {
        if try db.tableExists("local_flags") {
            try db.execute(sql: "DELETE FROM local_flags WHERE name = 'continue_upgraded'")
        }
    }

    /// Get current user settings (creates default if none exist).
    /// Served from an in-memory cache; every write path invalidates it.
    func getSettings() -> UserSettings {
        cacheLock.lock()
        if let cached = cachedSettings {
            cacheLock.unlock()
            return cached
        }
        cacheLock.unlock()

        guard let dbQueue = dbQueue else {
            return UserSettings()
        }

        do {
            let settings = try dbQueue.read { db in
                try UserSettings.fetchOne(db, key: 1) ?? UserSettings()
            }
            cacheLock.lock()
            cachedSettings = settings
            cacheLock.unlock()
            return settings
        } catch {
            print("[UserDB] Failed to fetch settings: \(error)")
            return UserSettings()
        }
    }

    /// Reconcile optimistic settings edits with the committed row, bypassing the cache.
    func storedSettings() throws -> UserSettings {
        guard let dbQueue else { throw DatabaseError(message: "Database not initialized") }
        return try dbQueue.read { db in try UserSettings.fetchOne(db, key: 1) ?? UserSettings() }
    }

    /// Read the choice and this device's fallback together. The fallback
    /// never enters a settings row, even temporarily during an export.
    func settingsForToday() -> (settings: UserSettings, keptIDs: [String]) {
        do {
            if let dbQueue {
                return try dbQueue.read { db in
                    let settings = try UserSettings.fetchOne(db, key: 1) ?? UserSettings()
                    return (settings, try Self.keptIDs(for: settings, in: db))
                }
            }
        } catch {
            print("[UserDB] Failed to fetch Today settings: \(error)")
        }
        return (UserSettings(), [])
    }

    private static func keptIDs(for settings: UserSettings, in db: Database) throws -> [String] {
        if let choice = settings.continueKeeps {
            return choice.split(separator: ",").map(String.init)
        }
        return try hasContinueUpgrade(in: db) ? ["books", "writing", "decks"] : []
    }

    func setKept(_ kept: Bool, id: String) throws {
        try updateSettings { settings, db in
            var ids = try Self.keptIDs(for: settings, in: db)
            if kept {
                if !ids.contains(id) { ids.append(id) }
            } else {
                ids.removeAll { $0 == id }
            }
            settings.continueKeeps = ids.joined(separator: ",")
        }
    }

    /// Update user settings with a closure
    func updateSettings(_ update: (inout UserSettings) -> Void) throws {
        try updateSettings { settings, _ in update(&settings) }
    }

    /// A preference commit checks for intervening edits inside the write.
    /// A quiet pass must not advance updatedAt or schedule another sync.
    func updateSettingsIfChanged(_ update: (inout UserSettings) -> Void) throws {
        try updateSettings(onlyIfChanged: true) { settings, _ in update(&settings) }
    }

    private func updateSettings(
        onlyIfChanged: Bool = false, recordChoices: Bool = true,
        _ update: (inout UserSettings, Database) throws -> Void
    ) throws {
        guard let dbQueue = dbQueue else {
            throw DatabaseError(message: "Database not initialized")
        }

        let updated = try dbQueue.write { db -> UserSettings? in
            var settings = try UserSettings.fetchOne(db, key: 1) ?? UserSettings()
            let original = settings
            let chosen = settings.planIds
            let previousKeeps = settings.continueKeeps
            try update(&settings, db)
            if onlyIfChanged, settings == original { return nil }
            if settings.continueKeeps != previousKeeps { try Self.clearContinueUpgrade(in: db) }
            settings.updatedAt = Date()
            try settings.save(db)
            if recordChoices {
                try Self.recordPlanChoices(from: chosen, to: settings.planIds, in: db)
            }
            return settings
        }

        guard let updated else { return }
        cacheLock.lock()
        cachedSettings = updated
        cacheLock.unlock()
        markLocalWrite()

        // Post directly — the file monitor may miss WAL-mode writes
        notifyDatabaseChange()
    }

    // MARK: - Completed Readings Access

    /// The whole plan ID. The stored one is only the first word of an ID with
    /// underscores, so it serves only when the reading's ID can't be taken apart.
    private static func planID(of reading: CompletedReading) -> String {
        // An older Mac wrote an "r" before the index.
        let plain = reading.id.replacingOccurrences(of: #"_r([0-9]+_[0-9]+)$"#, with: "_$1", options: .regularExpression)
        return LampSyncPlanProgress.readingParts(of: plain)?.planID ?? reading.planId
    }

    /// Get all completed readings, optionally filtered by plan and/or year
    func getCompletedReadings(forPlan planId: String? = nil, year: Int? = nil) -> [CompletedReading] {
        guard let dbQueue = dbQueue else {
            return []
        }

        do {
            return try dbQueue.read { db in
                var query = CompletedReading.all()
                if let year = year {
                    query = query.filter(Column("year") == year)
                }
                let readings = try query.fetchAll(db)
                guard let planId else { return readings }
                return readings.filter { LampExactID.same(Self.planID(of: $0), planId) }
            }
        } catch {
            print("[UserDB] Failed to fetch completed readings: \(error)")
            return []
        }
    }

    /// Get all completed reading IDs (for quick lookup)
    func getCompletedReadingIds() -> Set<String> {
        guard let dbQueue = dbQueue else {
            return []
        }

        do {
            return try dbQueue.read { db in
                let ids = try String.fetchAll(db, sql: "SELECT id FROM completed_readings")
                return Set(ids)
            }
        } catch {
            print("[UserDB] Failed to fetch completed reading IDs: \(error)")
            return []
        }
    }

    /// Check if a specific reading is completed
    func isReadingCompleted(_ id: String) -> Bool {
        guard let dbQueue = dbQueue else {
            return false
        }

        do {
            return try dbQueue.read { db in
                try CompletedReading.fetchOne(db, key: id) != nil
            }
        } catch {
            print("[UserDB] Failed to check completed reading: \(error)")
            return false
        }
    }

    /// Use the settings transaction so the cache and observers see only the committed import.
    func importRealm(plans: [String], readings: [String], update: (inout UserSettings) -> Void) throws {
        try updateSettings(recordChoices: false) { settings, db in
            update(&settings)
            var progress = try Self.planProgress(in: db)
            // A retry must respect removals made since the failed launch.
            var imported: [String: Int64] = [:]
            for id in plans where !settings.isPlanSelected(id) {
                if let mark = progress?.selections[id], !LampSyncPlanProgress.isSet(mark) { continue }
                settings.addPlan(id)
                imported[id] = 0
            }
            // Realm never dated a selection. Importing it isn't a new choice.
            progress?.recordHeld(completed: [:], selected: imported)
            for id in readings {
                guard try CompletedReading.fetchOne(db, key: id) == nil else { continue }
                if let mark = progress?.readings[id], !LampSyncPlanProgress.isSet(mark) { continue }
                try Self.insertCompletion(id, progress: &progress, in: db)
            }
            if let progress { try Self.save(progress, in: db) }
        }
    }

    private static func insertCompletion(
        _ id: String, progress: inout LampSyncPlanProgress?, in db: Database
    ) throws {
        let now = milliseconds(Date())
        progress?.recordCompletion(id, at: now)
        // The ledger can advance the tick past a previous untick.
        let at = progress?.readings[id]?.presentSince ?? now
        let reading = CompletedReading(id: id, completedAt: date(milliseconds: at))
        try reading.insert(db)
    }

    /// Add a completed reading
    func addCompletedReading(_ id: String) throws {
        guard let dbQueue = dbQueue else {
            throw DatabaseError(message: "Database not initialized")
        }

        try dbQueue.write { db in
            var progress = try Self.planProgress(in: db)
            try Self.insertCompletion(id, progress: &progress, in: db)
            if let progress { try Self.save(progress, in: db) }
            // Bump updated_at so sync detects the change
            try db.execute(sql: "UPDATE user_settings SET updated_at = ? WHERE id = 1", arguments: [Date()])
        }

        // updated_at moved, so the memoised settings are stale
        invalidateSettingsCache()
        markLocalWrite()
        notifyDatabaseChange()
    }

    /// Remove a completed reading
    func removeCompletedReading(_ id: String) throws {
        guard let dbQueue = dbQueue else {
            throw DatabaseError(message: "Database not initialized")
        }

        try dbQueue.write { db in
            _ = try CompletedReading.deleteOne(db, key: id)
            if var progress = try Self.planProgress(in: db) {
                progress.recordUncompletion(id, at: Self.milliseconds(Date()))
                try Self.save(progress, in: db)
            }
            // Bump updated_at so sync detects the change
            try db.execute(sql: "UPDATE user_settings SET updated_at = ? WHERE id = 1", arguments: [Date()])
        }

        // updated_at moved, so the memoised settings are stale
        invalidateSettingsCache()
        markLocalWrite()
        notifyDatabaseChange()
    }

    // MARK: - Sync Support

    /// The settings row a new installation starts with, as the migrations
    /// write it: what a device holds before anyone changes a setting on it.
    func factorySettings() throws -> UserSettings { try Self.factorySettings() }

    static func factorySettings() throws -> UserSettings {
        let queue = try DatabaseQueue()
        try Self.migrator.migrate(queue)
        guard let settings = try queue.read({ try UserSettings.fetchOne($0, key: 1) }) else {
            throw DatabaseError(message: "Migrations wrote no settings row")
        }
        return settings
    }

    func syncSnapshot() throws -> (settings: UserSettings, readings: [CompletedReading]) {
        guard let dbQueue else { throw DatabaseError(message: "Database not initialized") }
        return try dbQueue.read { db in
            guard let settings = try UserSettings.fetchOne(db, key: 1) else {
                throw DatabaseError(message: "User settings are missing")
            }
            return (settings, try CompletedReading.fetchAll(db))
        }
    }

    /// Force a WAL checkpoint to ensure all changes are written to the main database file
    /// Call this before syncing to ensure all data is written
    func checkpointForSync() throws {
        guard let dbQueue = dbQueue else {
            throw DatabaseError(message: "Database not initialized")
        }

        _ = try dbQueue.writeWithoutTransaction { db in
            try db.checkpoint(.truncate)
        }
    }

    // MARK: - Merge Support

    /// Apply the reading rows selected by the three-way sync planner, including
    /// deletions and changed completion dates.
    /// Returns true if anything changed. A failed database write must abort sync.
    @discardableResult
    func syncCompletedReadings(with remoteReadings: [CompletedReading]) throws -> Bool {
        guard let dbQueue else { throw DatabaseError(message: "Database not initialized") }

        // The write below bumps updated_at when anything changes
        defer { invalidateSettingsCache() }

        return try dbQueue.write { db in
            try Self.syncCompletedReadings(with: remoteReadings, in: db)
        }
    }

    /// Apply the rows and update the plan ledger in the same transaction.
    /// `ledger` is the plan ledger that came with the rows, if any.
    static func syncCompletedReadings(
        with remoteReadings: [CompletedReading], unlessIn ledger: LampSyncPlanProgress? = nil, in db: Database
    ) throws -> Bool {
        let localRows = CompletedReading.indexed(try CompletedReading.fetchAll(db))
        let remoteRows = CompletedReading.indexed(remoteReadings)
        let localIds = Set(localRows.keys)
        let remoteIds = Set(remoteRows.keys)

        guard localRows != remoteRows else { return false }

        for (id, reading) in remoteRows {
            if let current = localRows[id] {
                guard current != reading else { continue }
                try db.execute(sql: """
                    UPDATE completed_readings
                    SET plan_id = ?, year = ?, completed_at = ?
                    WHERE id = ?
                    """, arguments: [
                        reading.planId, reading.year, reading.completedAt, reading.id
                    ])
            } else {
                try db.execute(sql: """
                    INSERT INTO completed_readings (id, plan_id, year, completed_at)
                    VALUES (?, ?, ?, ?)
                    """, arguments: [
                        reading.id, reading.planId, reading.year, reading.completedAt
                    ])
            }
        }

        // Remove readings present locally but not in remote (propagate deletions)
        let toRemove = localIds.subtracting(remoteIds)
        if !toRemove.isEmpty {
            let placeholders = Array(repeating: "?", count: toRemove.count).joined(separator: ",")
            try db.execute(
                sql: "DELETE FROM completed_readings WHERE id IN (\(placeholders))",
                arguments: StatementArguments(toRemove.map(\.string))
            )
        }

        // The rows can come without a ledger, as from a migrated archive,
        // so this device's learns of them here: a tick at its own time, an
        // untick when it arrived, the only time known for it. An untick of a
        // reading `ledger` dates is left to the ledgers' join.
        if var progress = try Self.planProgress(in: db) {
            // Core's ledger has one mark per String. Keep the
            // latest completion and never clear a spelling that
            // still has a completed counterpart.
            let changed = remoteRows.filter { localRows[$0.key] != $0.value }
            progress.recordHeld(completed: Self.completionTimes(changed.values), selected: [:])
            let now = Self.milliseconds(Date())
            let held = Set(remoteIds.map(\.string))
            for id in toRemove.sorted() where !held.contains(id.string) && !isDated(ledger?.readings[id.string]) {
                progress.recordUncompletion(id.string, at: now)
            }
            try Self.save(progress, in: db)
        }

        // Bump updated_at so observers know data changed
        try db.execute(sql: "UPDATE user_settings SET updated_at = ? WHERE id = 1", arguments: [Date()])
        return true
    }

    /// A keep can change on a background task. Plan and apply under one
    /// write so a later edit can't land between the snapshot and the merge.
    /// `planLedger` is the plan ledger that came with the other row, if any.
    /// Gives back the plan, and the settings as that write left them.
    func mergeSettings(
        planLedger: LampSyncPlanProgress? = nil,
        _ makePlan: @Sendable (UserSettings, [CompletedReading]) throws -> UserSettingsSyncManager.SettingsMergePlan
    ) throws -> (plan: UserSettingsSyncManager.SettingsMergePlan, settings: UserSettings) {
        guard let dbQueue else { throw DatabaseError(message: "Database not initialized") }

        let (plan, settings, readingsChanged) = try dbQueue.write { db in
            guard let local = try UserSettings.fetchOne(db, key: 1) else {
                throw DatabaseError(message: "User settings are missing")
            }
            let plan = try makePlan(local, CompletedReading.fetchAll(db))
            if let remote = plan.settings {
                // Every field except id and this device's own: the sync
                // settings, and the two about where a plan's readings open.
                try db.execute(sql: """
                    UPDATE user_settings SET
                        selected_plan_ids = ?,
                        plan_wpm = ?,
                        plan_notification = ?,
                        plan_notification_hour = ?,
                        plan_notification_minute = ?,
                        reader_translation_id = ?,
                        reader_cross_reference_sort = ?,
                        reader_font_size = ?,
                        devotional_font_size = ?,
                        devotional_present_font_multiplier = ?,
                        devotional_line_spacing_bonus = ?,
                        hidden_translations = ?,
                        greek_lexicon_order = ?,
                        hebrew_lexicon_order = ?,
                        hidden_greek_lexicons = ?,
                        hidden_hebrew_lexicons = ?,
                        show_strongs_hints = ?,
                        custom_highlight_colors = ?,
                        highlight_color_order = ?,
                        default_quiz_age_group = ?,
                        plan_reader_count = ?,
                        ai_enabled = COALESCE(?, ai_enabled),
                        default_commentary_series = COALESCE(?, default_commentary_series),
                        review_marks_enabled = COALESCE(?, review_marks_enabled),
                        continue_keeps = COALESCE(?, continue_keeps),
                        updated_at = ?
                    WHERE id = 1
                    """, arguments: [
                        remote.selectedPlanIds,
                        remote.planWpm,
                        remote.planNotification,
                        remote.planNotificationHour,
                        remote.planNotificationMinute,
                        remote.readerTranslationId,
                        remote.readerCrossReferenceSort,
                        remote.readerFontSize,
                        remote.devotionalFontSize,
                        remote.devotionalPresentFontMultiplier,
                        remote.devotionalLineSpacingBonus,
                        remote.hiddenTranslations,
                        remote.greekLexiconOrder,
                        remote.hebrewLexiconOrder,
                        remote.hiddenGreekLexicons,
                        remote.hiddenHebrewLexicons,
                        remote.showStrongsHints,
                        remote.customHighlightColors,
                        remote.highlightColorOrder,
                        remote.defaultQuizAgeGroup,
                        remote.planReaderCount,
                        // A device that never chose, or a build that doesn't
                        // know the setting, has no say in it.
                        remote.aiEnabled,
                        remote.defaultCommentarySeries,
                        remote.reviewMarksEnabled,
                        remote.continueKeeps,
                        remote.updatedAt
                    ])
                if remote.continueKeeps != nil { try Self.clearContinueUpgrade(in: db) }
                // With a base, choices in a row that came without a ledger,
                // as from a migrated archive, reach the ledger here.
                // On first join, applyPlanProgress seeds undated plans at zero.
                if !plan.joining {
                    try Self.recordPlanChoices(from: local.planIds, to: remote.planIds, unlessIn: planLedger, in: db)
                }
            }
            // Apply readings last, since a change bumps the settings time.
            let readingsChanged = try Self.syncCompletedReadings(with: plan.readings, unlessIn: planLedger, in: db)
            return (plan, try UserSettings.fetchOne(db, key: 1) ?? local, readingsChanged)
        }
        if readingsChanged || plan.settings != nil { notifySyncChange() }
        return (plan, settings)
    }

    /// Makes a scratch copy hold what one copy of the library's settings does.
    func replaceSettings(with settings: UserSettings, readings: [CompletedReading]) throws {
        guard let dbQueue else { throw DatabaseError(message: "Database not initialized") }
        defer { invalidateSettingsCache() }
        try dbQueue.write { db in
            try settings.update(db)
            _ = try Self.syncCompletedReadings(with: readings, in: db)
            try Self.dateSettings(settings.updatedAt, in: db)
        }
    }

    /// Says when a scratch copy's settings were last changed, for a merge
    /// that goes by that time.
    func dateSettings(_ date: Date) throws {
        guard let dbQueue else { throw DatabaseError(message: "Database not initialized") }
        defer { invalidateSettingsCache() }
        try dbQueue.write { try Self.dateSettings(date, in: $0) }
    }

    private static func dateSettings(_ date: Date, in db: Database) throws {
        try db.execute(sql: "UPDATE user_settings SET updated_at = ? WHERE id = 1", arguments: [date])
    }

    /// What a pass took from the library, put in place at once: the settings
    /// `change` makes, and the plan progress joined. Neither is kept if the
    /// other can't be saved, since what was taken is then agreed as one.
    func applyTaken(_ change: (inout UserSettings) -> Void, joining progress: LampSyncPlanProgress?) throws {
        guard let dbQueue else { throw DatabaseError(message: "Database not initialized") }
        defer { invalidateSettingsCache() }
        let changed = try dbQueue.write { db -> Bool in
            guard let original = try UserSettings.fetchOne(db, key: 1) else {
                throw DatabaseError(message: "User settings are missing")
            }
            var settings = original
            change(&settings)
            let changed = settings != original
            if changed {
                settings.updatedAt = Date()
                try settings.update(db)
            }
            guard let progress else { return changed }
            return try Self.applyPlanProgress(joining: [progress], in: db) || changed
        }
        guard changed else { return }
        markLocalWrite()
        notifyDatabaseChange()
    }

    // MARK: - Plan Progress

    /// The plan ledger's time: milliseconds since 1970, as GRDB stores a date
    /// to the millisecond, so a time read back from a row is the one written.
    static func milliseconds(_ date: Date) -> Int64 {
        Int64((date.timeIntervalSince1970 * 1000).rounded())
    }

    static func date(milliseconds: Int64) -> Date {
        Date(timeIntervalSince1970: Double(milliseconds) / 1000)
    }

    /// This device's plan ledger: empty before anything is recorded, nil when
    /// it was written by a later version. One that can't be read is left as
    /// it is rather than rewritten without what it holds.
    static func planProgress(in db: Database) throws -> LampSyncPlanProgress? {
        guard let data = try Data.fetchOne(db, sql: "SELECT ledger FROM plan_progress WHERE id = 1") else {
            return LampSyncPlanProgress()
        }
        guard let progress = try? LampSyncPlanProgress.decode(data) else {
            print("[UserDB] The plan ledger is from a later version; not recording into it")
            return nil
        }
        return progress
    }

    private static func save(_ progress: LampSyncPlanProgress, in db: Database) throws {
        try db.execute(
            sql: "INSERT OR REPLACE INTO plan_progress (id, ledger) VALUES (1, ?)",
            arguments: [progress.encoded()]
        )
    }

    /// Whether a mark says when it was last set or cleared. Time zero is one
    /// held since nobody knows when.
    private static func isDated(_ mark: LampSyncPlanProgress.Mark?) -> Bool {
        max(mark?.presentSince ?? 0, mark?.deletedAt ?? 0) > 0
    }

    /// Plans that joined or left the chosen ones, recorded now. A plan with a
    /// dated choice in `ledger`, either way, is left to the ledgers' join: the
    /// row beside it can be older, since the Mac writes the ledger alone.
    private static func recordPlanChoices(
        from before: [String], to after: [String], unlessIn ledger: LampSyncPlanProgress? = nil, in db: Database
    ) throws {
        let chosen = Set(after).subtracting(before).filter { !isDated(ledger?.selections[$0]) }
        let dropped = Set(before).subtracting(after).filter { !isDated(ledger?.selections[$0]) }
        guard !chosen.isEmpty || !dropped.isEmpty,
              var progress = try planProgress(in: db) else { return }
        let now = milliseconds(Date())
        for planId in chosen { progress.recordSelection(planId, at: now) }
        for planId in dropped { progress.recordDeselection(planId, at: now) }
        try save(progress, in: db)
    }

    /// This device's plan ledger, for the bundle; nil when it can't be read.
    func planProgress() throws -> LampSyncPlanProgress? {
        guard let dbQueue else { throw DatabaseError(message: "Database not initialized") }
        return try dbQueue.read { try Self.planProgress(in: $0) }
    }

    /// In the String-keyed ledger, use binary ID order for the spelling
    /// and the latest completion across all spellings.
    private static func completionTimes(_ readings: some Sequence<CompletedReading>) -> [String: Int64] {
        let ordered = readings.sorted { LampExactID($0.id) < LampExactID($1.id) }
        return Dictionary(ordered.map { ($0.id, milliseconds($0.completedAt)) }, uniquingKeysWith: max)
    }

    /// Joins other devices' plan progress into this device's, and changes
    /// the chosen plans and finished readings to what the join says, in one
    /// transaction. True when they changed.
    ///
    /// What this device holds goes into its ledger first, every time: a
    /// finished reading at its own time, a chosen plan at 0, since no time
    /// was kept for it. That seeds the first ledger, and only ever sets, so
    /// a plan or reading cleared since stays cleared.
    @discardableResult
    func applyPlanProgress(joining others: [LampSyncPlanProgress]) throws -> Bool {
        guard let dbQueue else { throw DatabaseError(message: "Database not initialized") }

        defer { invalidateSettingsCache() }

        let changed = try dbQueue.write { try Self.applyPlanProgress(joining: others, in: $0) }
        if changed { notifyDatabaseChange() }
        return changed
    }

    private static func applyPlanProgress(joining others: [LampSyncPlanProgress], in db: Database) throws -> Bool {
        guard var progress = try planProgress(in: db),
              var settings = try UserSettings.fetchOne(db, key: 1) else { return false }
        let completed = try CompletedReading.fetchAll(db).reduce(into: [String: Int64]()) {
            $0[$1.id] = milliseconds($1.completedAt)
        }
        let selected = settings.planIds.reduce(into: [String: Int64]()) { $0[$1] = 0 }
        progress.recordHeld(completed: completed, selected: selected)
        for other in others { progress.merge(other) }
        try save(progress, in: db)

        let changes = progress.changes(toApplyTo: completed, selected: selected)
        guard !changes.isEmpty else { return false }
        // Built as every phone builds a row, so one made here matches
        // a copy an older phone made of the same tick.
        for (id, at) in changes.complete {
            try CompletedReading(id: id, completedAt: date(milliseconds: at)).save(db)
        }
        if !changes.uncomplete.isEmpty {
            _ = try CompletedReading.deleteAll(db, keys: Array(changes.uncomplete))
        }
        if !changes.select.isEmpty || !changes.deselect.isEmpty {
            var ids = settings.planIds.filter { !changes.deselect.contains($0) }
            ids += changes.select.subtracting(ids).sorted()
            settings.selectedPlanIds = ids.joined(separator: ",")
        }
        settings.updatedAt = Date()
        try settings.save(db)
        return true
    }

    // MARK: - Local provider switch

    /// A nil `phase` carries the record of an earlier build, which kept none.
    func prepareBackendTransition(
        previousSettings: SyncSettings, phase: BackendTransition.Phase? = .asked
    ) throws {
        guard let dbQueue else { throw DatabaseError(message: "Database not initialized") }
        let value = String(decoding: try JSONEncoder().encode(previousSettings), as: UTF8.self)
        try dbQueue.write { db in
            try db.execute(sql: "INSERT INTO sync_backend_transition (id, previous_settings_json, phase) VALUES (1, ?, ?)",
                           arguments: [value, phase?.rawValue])
        }
        markLocalWrite()
    }

    /// Conversion checks the local journal without creating or migrating
    /// user.db. An older settings store may not have a journal yet.
    static func hasPendingBackendTransition(in documents: URL) throws -> Bool {
        let directory = documents.appendingPathComponent("UserData")
        // Use the already open queue in the app. A second reader can
        // make a simultaneous settings commit fail with SQLITE_BUSY.
        if directory.standardizedFileURL.path == appDirectory.standardizedFileURL.path {
            return try shared.pendingBackendTransition() != nil
        }
        let file = directory.appendingPathComponent("user.db")
        guard FileManager.default.fileExists(atPath: file.path) else { return false }
        var config = Configuration()
        config.readonly = true
        config.busyMode = .timeout(5)
        let user = try DatabaseQueue(path: file.path, configuration: config)
        return try user.read { db in
            try db.tableExists("sync_backend_transition")
                && Bool.fetchOne(db, sql: "SELECT EXISTS (SELECT 1 FROM sync_backend_transition)") == true
        }
    }

    /// A switch of provider that wipes this device, not finished yet.
    struct BackendTransition {
        /// Core's erase is the commit. Before it begins the switch can be
        /// undone, and from then on it only goes forward.
        enum Phase: String {
            /// Nothing is erased: put back what was set aside, and the provider.
            case asked
            /// The erase may have committed: erase again, whatever is here.
            /// Nothing can be saved until it has finished and this is gone.
            case erasing
        }

        let previous: SyncSettings
        var phase = Phase.asked
        /// Written by a build that kept no phase. It set the writings' files
        /// aside beside the folders in use, not in the library.
        var isFromEarlierBuild = false

        /// Written by a build that knows more phases than this one. There was
        /// a wipe, and how far it got can't be told.
        struct UnknownPhase: LocalizedError {
            var errorDescription: String? { "A newer version of Lamp Bible started it." }
        }
    }

    func backendTransition() throws -> BackendTransition? {
        guard let dbQueue else { throw DatabaseError(message: "Database not initialized") }
        return try dbQueue.read { db in
            guard let previous = try Self.pendingBackendTransition(in: db) else { return nil }
            guard let stored = try String.fetchOne(db, sql: "SELECT phase FROM sync_backend_transition WHERE id = 1")
            else { return BackendTransition(previous: previous, isFromEarlierBuild: true) }
            guard let phase = BackendTransition.Phase(rawValue: stored) else {
                throw BackendTransition.UnknownPhase()
            }
            return BackendTransition(previous: previous, phase: phase)
        }
    }

    /// Nothing is set aside or erased without a record to recover it by.
    func requireBackendTransition(_ phase: BackendTransition.Phase) throws {
        guard try backendTransition()?.phase == phase else { throw DatabaseError(message: "Missing provider switch") }
    }

    func moveBackendTransition(to phase: BackendTransition.Phase) throws {
        guard let dbQueue else { throw DatabaseError(message: "Database not initialized") }
        try dbQueue.write { db in
            try db.execute(sql: "UPDATE sync_backend_transition SET phase = ? WHERE id = 1", arguments: [phase.rawValue])
            guard db.changesCount == 1 else { throw DatabaseError(message: "Missing provider switch") }
        }
        markLocalWrite()
    }

    func pendingBackendTransition() throws -> SyncSettings? {
        guard let dbQueue else { throw DatabaseError(message: "Database not initialized") }
        return try dbQueue.read(Self.pendingBackendTransition(in:))
    }

    static func pendingBackendTransition(in db: Database) throws -> SyncSettings? {
        guard let value = try String.fetchOne(db, sql: "SELECT previous_settings_json FROM sync_backend_transition WHERE id = 1")
        else { return nil }
        return try JSONDecoder().decode(SyncSettings.self, from: Data(value.utf8))
    }

    /// When the last wipe finished here, in milliseconds, nil with none.
    /// Nothing of the person's from before it may go into the library or be
    /// told to a server, and the old store and folders can still hold some.
    func lastWipe() throws -> Int64? {
        cacheLock.lock()
        defer { cacheLock.unlock() }
        return try cachedLastWipe.get()
    }

    /// Restoration and retirement commit together. A launch interrupted
    /// during recovery can never replay an already committed restoration.
    /// Without one the wipe is finished, and leaves its date as it goes, no
    /// earlier than `since`: the clock may have been set back.
    func clearPendingBackendTransition(restoring: Bool = false, since: Int64? = nil) throws {
        guard let dbQueue else { throw DatabaseError(message: "Database not initialized") }
        let now = max(ModuleDatabase.nowMilliseconds(), since ?? 0)
        try dbQueue.write { db in
            if restoring {
                try db.execute(sql: """
                    UPDATE user_settings SET sync_settings_json = (
                        SELECT previous_settings_json FROM sync_backend_transition WHERE id = 1
                    ) WHERE id = 1 AND EXISTS (SELECT 1 FROM sync_backend_transition WHERE id = 1)
                    """)
                guard db.changesCount == 1 else { throw DatabaseError(message: "Missing provider switch or settings") }
            } else {
                try db.execute(sql: "INSERT OR REPLACE INTO last_wipe (id, at) VALUES (1, ?)", arguments: [now])
            }
            try db.execute(sql: "DELETE FROM sync_backend_transition WHERE id = 1")
        }
        if restoring {
            invalidateSettingsCache()
        } else {
            cacheLock.lock()
            cachedLastWipe = .success(now)
            cacheLock.unlock()
        }
        markLocalWrite()
    }

    // MARK: - Sync Settings

    /// The saved sync settings, or nil where there are none, or none this
    /// build understands: only a new choice can mend that. A database that
    /// can't be read says neither.
    func savedSyncSettings() throws -> SyncSettings? {
        guard let dbQueue else { throw DatabaseError(message: "Database not initialized") }
        let json = try dbQueue.read {
            try String.fetchOne($0, sql: "SELECT sync_settings_json FROM user_settings WHERE id = 1")
        }
        guard let json else { return nil }
        do { return try JSONDecoder().decode(SyncSettings.self, from: Data(json.utf8)) } catch {
            print("[UserDB] Failed to decode sync settings: \(error)")
            return nil
        }
    }

    /// Get sync settings from the database
    func getSyncSettings() -> SyncSettings? {
        guard dbQueue != nil else { return nil }
        do { return try savedSyncSettings() } catch {
            print("[UserDB] Failed to load sync settings: \(error)")
            return nil
        }
    }

    /// Restore the device's provider configuration after importing a portable
    /// remote database without changing the shared settings timestamp.
    func restoreLocalSyncSettings(_ settings: SyncSettings?) throws {
        guard let dbQueue else { throw DatabaseError(message: "Database not initialized") }
        let jsonString: String?
        if let settings {
            let data = try JSONEncoder().encode(settings)
            jsonString = String(data: data, encoding: .utf8)
            guard jsonString != nil else {
                throw DatabaseError(message: "Failed to encode sync settings")
            }
        } else {
            jsonString = nil
        }
        try dbQueue.write { db in
            try db.execute(
                sql: "UPDATE user_settings SET sync_settings_json = ? WHERE id = 1",
                arguments: [jsonString]
            )
        }
    }

    /// Save sync settings to the database
    func saveSyncSettings(_ settings: SyncSettings) throws {
        guard let dbQueue = dbQueue else {
            throw DatabaseError(message: "Database not initialized")
        }

        let jsonData = try JSONEncoder().encode(settings)
        guard let jsonString = String(data: jsonData, encoding: .utf8) else {
            throw DatabaseError(message: "Failed to encode sync settings")
        }

        try dbQueue.write { db in
            try db.execute(
                sql: "UPDATE user_settings SET sync_settings_json = ? WHERE id = 1",
                arguments: [jsonString]
            )
        }

        invalidateSettingsCache()
        markLocalWrite()
    }
}

// MARK: - Database Error

struct DatabaseError: Error {
    let message: String
}

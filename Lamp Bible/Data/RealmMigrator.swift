//
//  RealmMigrator.swift
//  Lamp Bible
//
//  Created by Matthew Bennett on 2025-01-12.
//
//  Handles one-time migration of user data from Realm to GRDB.
//  This file can be removed after all users have migrated.
//

import Foundation
import RealmSwift
import LampModuleKit

/// Values read out of a legacy Realm file, detached from Realm so they can be
/// inspected and asserted on without a live Realm or the shared UserDatabase.
struct LegacyRealmData: Equatable {
    var planIds: String
    var planInAppBible: Bool
    var planExternalBible: String?
    var planWpm: Double
    var planNotification: Bool
    var planNotificationHour: Int
    var planNotificationMinute: Int
    var readerTranslationId: String
    var readerCrossReferenceSort: String
    var readerFontSize: Float
    var completedReadingIds: [String]
}

/// Handles one-time migration from Realm to GRDB UserDatabase
class RealmMigrator {

    /// Default translation when the legacy user has no translation set
    static let fallbackTranslationId = "BSBs"

    /// Try the last schema used for each filename first. Early default.realm files used 0.
    private static let realmFiles: [(name: String, schemaVersion: UInt64)] = [
        ("v4.realm", 2),
        ("v3.realm", 2),
        ("v2.realm", 2),
        ("v1.realm", 2),
        ("default.realm", 1)
    ]

    private static let documents = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
    private static let planNames = [
        "1": "the_bible_companion",
        "2": "the_childrens_bible_companion_junior_7_9_yrs",
        "3": "the_childrens_bible_companion_intermediate_10_12_yrs"
    ]

    static var hasLegacyFile: Bool { hasLegacyFile(in: documents) }

    static func hasLegacyFile(in folder: URL) -> Bool {
        realmFiles.contains { FileManager.default.fileExists(atPath: folder.appendingPathComponent($0.name).path) }
    }

    private static func readingID(_ id: String) -> String {
        let parts = id.split(separator: "_", omittingEmptySubsequences: false)
        guard parts.count == 4, let plan = planNames[String(parts[0])],
              parts.dropFirst().allSatisfy({ !$0.isEmpty && $0.utf8.allSatisfy { (48...57).contains($0) } })
        else { return id }
        return plan + id.dropFirst(parts[0].count)
    }

    static func migrateIfNeeded(
        in folder: URL = documents, database: UserDatabase = .shared, translations: TranslationDatabase = .shared
    ) {
        for (name, version) in realmFiles {
            let url = folder.appendingPathComponent(name)
            guard FileManager.default.fileExists(atPath: url.path) else { continue }
            do {
                let data = try readLegacyData(at: url, schemaVersion: version)
                if let data {
                    let defaults = try database.factorySettings()
                    var imported = defaults
                    settingsUpdate(from: data, translations: translations)(&imported)
                    try database.importRealm(plans: imported.planIds, readings: data.completedReadingIds) { settings in
                        merge(imported, into: &settings, defaults: defaults)
                    }
                }
                try removeRealm(at: url)
            } catch {
                print("RealmMigrator: Keeping \(name) for retry: \(error)")
                return
            }
        }
    }

    // A retry can find preferences the reader changed since the failed launch.
    private static func merge(_ old: UserSettings, into current: inout UserSettings, defaults: UserSettings) {
        func restore<T: Equatable>(_ key: WritableKeyPath<UserSettings, T>) {
            if current[keyPath: key] == defaults[keyPath: key] {
                current[keyPath: key] = old[keyPath: key]
            }
        }
        restore(\.planInAppBible)
        restore(\.planExternalBible)
        restore(\.planWpm)
        restore(\.planNotification)
        // The time picker edits one value, even when only the hour changed.
        if current.planNotificationHour == defaults.planNotificationHour,
           current.planNotificationMinute == defaults.planNotificationMinute {
            current.planNotificationHour = old.planNotificationHour
            current.planNotificationMinute = old.planNotificationMinute
        }
        restore(\.readerTranslationId)
        restore(\.readerCrossReferenceSort)
        restore(\.readerFontSize)
    }

    /// A failed lookup keeps the old spelling: the Realm goes after this, and
    /// the choice with it. A listed translation keeps its identity even while
    /// its text is unavailable.
    static func settingsUpdate(
        from legacy: LegacyRealmData, translations: TranslationDatabase
    ) -> (inout UserSettings) -> Void {
        let choice = (try? resolveMigratedTranslationId(legacy.readerTranslationId, in: translations))
            ?? legacy.readerTranslationId
        return { settings in
            settings.selectedPlanIds = legacy.planIds
            settings.planInAppBible = legacy.planInAppBible
            settings.planExternalBible = legacy.planExternalBible
            settings.planWpm = legacy.planWpm
            settings.planNotification = legacy.planNotification
            settings.planNotificationHour = legacy.planNotificationHour
            settings.planNotificationMinute = legacy.planNotificationMinute
            settings.readerTranslationId = choice
            settings.readerCrossReferenceSort = legacy.readerCrossReferenceSort
            // Leave the factory size in place for the old app's untouched default.
            if legacy.readerFontSize != 16 { settings.readerFontSize = legacy.readerFontSize }
        }
    }

    /// An empty catalog can't tell us that a translation was retired. One
    /// Lamp offers as a download wasn't, so it stays the reader's choice
    /// without a lookup, which can fail before the library is listed.
    static func resolveMigratedTranslationId(
        _ preferredId: String, in translations: TranslationDatabase
    ) throws -> String {
        if LampOfferedModule.named(preferredId) != nil { return preferredId }
        let resolved = Result {
            try translations.resolvedID(preferredId) ?? translations.resolvedID(fallbackTranslationId)
        }
        if case .success(let id?) = resolved { return id }
        // With a missing bundle even the identity lookup can throw.
        guard let first = try translations.getAllTranslations().map(\.id).min() else { return preferredId }
        return try resolved.get() ?? first
    }

    static func readLegacyData(at realmURL: URL, schemaVersion: UInt64 = 2) throws -> LegacyRealmData? {
        var config = Realm.Configuration(
            fileURL: realmURL,
            readOnly: true,
            schemaVersion: schemaVersion,
            objectTypes: [LegacyUser.self, LegacyTranslation.self, LegacyPlan.self, LegacyCompletedReading.self]
        )

        do {
            return try autoreleasepool { try readUser(in: Realm(configuration: config)) }
        } catch {
            // Format 23 needs a writable upgrade. Only the disposable copy may
            // lose columns or gain the empty completedReadings list missing in schema 0.
            let files = FileManager.default
            let folder = files.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
            try files.createDirectory(at: folder, withIntermediateDirectories: false)
            defer { try? files.removeItem(at: folder) }
            let copy = folder.appendingPathComponent("upgrade.realm")
            try files.copyItem(at: realmURL, to: copy)
            // A writable open would create a new Realm for an empty file.
            let values = try copy.resourceValues(forKeys: [.isRegularFileKey, .fileSizeKey])
            guard values.isRegularFile == true, let size = values.fileSize, size > 0 else {
                throw CocoaError(.fileReadCorruptFile)
            }
            config.fileURL = copy
            config.readOnly = false
            config.schemaVersion = 3
            return try autoreleasepool { try readUser(in: Realm(configuration: config)) }
        }
    }

    private static func readUser(in oldRealm: Realm) -> LegacyRealmData? {
        guard let oldUser = oldRealm.objects(LegacyUser.self).first else { return nil }

        return LegacyRealmData(
            // Plans become a comma-separated string of IDs
            planIds: oldUser.plans.compactMap { planNames[String($0.id)] }.joined(separator: ","),
            planInAppBible: oldUser.planInAppBible,
            planExternalBible: oldUser.planExternalBible,
            planWpm: oldUser.planWpm,
            planNotification: oldUser.planNotification,
            planNotificationHour: Calendar.current.component(.hour, from: oldUser.planNotificationDate),
            planNotificationMinute: Calendar.current.component(.minute, from: oldUser.planNotificationDate),
            // Use the translation abbreviation if set, otherwise the default
            readerTranslationId: oldUser.readerTranslation?.abbreviation ?? fallbackTranslationId,
            readerCrossReferenceSort: oldUser.readerCrossReferenceSort,
            readerFontSize: oldUser.readerFontSize,
            completedReadingIds: oldUser.completedReadings.map { readingID($0.id) }
        )
    }

    private static func removeRealm(at url: URL) throws {
        let files = FileManager.default
        try files.removeItem(at: url)
        for suffix in ["lock", "note", "management"] {
            let sidecar = url.appendingPathExtension(suffix)
            if files.fileExists(atPath: sidecar.path) {
                try? files.removeItem(at: sidecar)
            }
        }
    }
}

// MARK: - Legacy Realm Models (for migration only)

/// Legacy User model from old Realm schema
/// Properties match the old User class that was in DataModel.swift
class LegacyUser: RealmSwift.Object {
    override class func _realmObjectName() -> String? { "User" }

    @Persisted var planInAppBible = true
    @Persisted var planExternalBible: String? = nil
    @Persisted var planWpm: Double = 183.0
    @Persisted var planNotification = false
    @Persisted var planNotificationDate: Date = {
        var dateComponents = DateComponents()
        dateComponents.hour = 18
        dateComponents.minute = 30
        return Calendar.current.date(from: dateComponents) ?? Date()
    }()
    @Persisted var readerTranslation: LegacyTranslation?
    @Persisted var readerCrossReferenceSort = "r"
    @Persisted var readerFontSize: Float = 18
    @Persisted var plans = RealmSwift.List<LegacyPlan>()
    @Persisted var completedReadings = RealmSwift.List<LegacyCompletedReading>()
}

/// Legacy Translation model (only need id for migration)
class LegacyTranslation: RealmSwift.Object {
    override class func _realmObjectName() -> String? { "Translation" }

    @Persisted(primaryKey: true) var id: Int = 0
    @Persisted var abbreviation: String = ""
}

/// Legacy Plan model (only need id for migration)
class LegacyPlan: RealmSwift.Object {
    override class func _realmObjectName() -> String? { "Plan" }

    @Persisted(primaryKey: true) var id: Int = 0
}

/// Legacy CompletedReading model from Realm schema
class LegacyCompletedReading: RealmSwift.Object {
    override class func _realmObjectName() -> String? { "CompletedReading" }

    @Persisted(primaryKey: true) var id: String
}

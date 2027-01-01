//
//  UserModels.swift
//  Lamp Bible
//
//  Created by Matthew Bennett on 2025-01-12.
//

import Foundation
import GRDB
import LampModuleKit

// MARK: - UserSettings

struct UserSettings: Codable, Equatable, FetchableRecord, PersistableRecord, Identifiable {
    static let databaseTableName = "user_settings"

    var id: Int = 1
    var selectedPlanIds: String = ""
    /// Nothing goes by this: a plan's readings open in Lamp. It is read only
    /// to send the library's row back as it was, since iPhone 2.0.0 and
    /// earlier still use and share it.
    var planInAppBible: Bool = true
    /// The other Bible app a plan's readings offer, by this device's own
    /// choice: sync never takes the library's, and sends that back as it was.
    var planExternalBible: String?
    var planWpm: Double = Double(LampPreferenceDefaults.plansWordsPerMinute)
    var planNotification: Bool = false
    var planNotificationHour: Int = LampPreferenceDefaults.plansReminderHour
    var planNotificationMinute: Int = LampPreferenceDefaults.plansReminderMinute
    var readerTranslationId: String = "BSBs"
    var readerCrossReferenceSort: String = "r"
    var readerFontSize: Float = 18.0
    var devotionalFontSize: Float = 18.0
    var devotionalPresentFontMultiplier: Float = 3.0
    var devotionalLineSpacingBonus: Float = 1.0
    var hiddenTranslations: String = ""
    var greekLexiconOrder: String = LexiconLookup.defaultGreekOrder
    var hebrewLexiconOrder: String = "strongs,bdb"
    var hiddenGreekLexicons: String = ""
    var hiddenHebrewLexicons: String = ""
    var showStrongsHints: Bool = false
    var customHighlightColors: String = ""  // Deprecated - use highlightColorOrder
    var highlightColorOrder: String = ""    // Comma-separated hex values of ALL visible colors in order
    var defaultQuizAgeGroup: String = "adult"
    var planReaderCount: Int = 1
    /// Whether Lamp shows its AI features, as someone chose it: nil until
    /// someone does, which is not the same as off (`AIFeatures`). Only a
    /// choice travels to other devices.
    var aiEnabled: Bool? = nil
    /// The commentary the tool panel opens on when none is open on this
    /// device, as after a reinstall. Nil until someone chooses one, and only a
    /// choice travels, as `aiEnabled`'s does; "None" chosen is an empty name.
    var defaultCommentarySeries: String? = nil
    /// Whether the passages the writing assistant changes stay marked until
    /// the writer reads and clears them (`writing.reviewMarks`). Nil until
    /// someone chooses, and only a choice travels, as `aiEnabled`'s does.
    var reviewMarksEnabled: Bool? = nil
    /// Ordered Continue IDs. Nil means no choice, an empty string means
    /// the reader removed the last one.
    var continueKeeps: String?
    var updatedAt: Date = Date()

    // MARK: - CodingKeys for snake_case mapping

    enum CodingKeys: String, CodingKey {
        case id
        case selectedPlanIds = "selected_plan_ids"
        case planInAppBible = "plan_in_app_bible"
        case planExternalBible = "plan_external_bible"
        case planWpm = "plan_wpm"
        case planNotification = "plan_notification"
        case planNotificationHour = "plan_notification_hour"
        case planNotificationMinute = "plan_notification_minute"
        case readerTranslationId = "reader_translation_id"
        case readerCrossReferenceSort = "reader_cross_reference_sort"
        case readerFontSize = "reader_font_size"
        case devotionalFontSize = "devotional_font_size"
        case devotionalPresentFontMultiplier = "devotional_present_font_multiplier"
        case devotionalLineSpacingBonus = "devotional_line_spacing_bonus"
        case hiddenTranslations = "hidden_translations"
        case greekLexiconOrder = "greek_lexicon_order"
        case hebrewLexiconOrder = "hebrew_lexicon_order"
        case hiddenGreekLexicons = "hidden_greek_lexicons"
        case hiddenHebrewLexicons = "hidden_hebrew_lexicons"
        case showStrongsHints = "show_strongs_hints"
        case customHighlightColors = "custom_highlight_colors"
        case highlightColorOrder = "highlight_color_order"
        case defaultQuizAgeGroup = "default_quiz_age_group"
        case planReaderCount = "plan_reader_count"
        case aiEnabled = "ai_enabled"
        case defaultCommentarySeries = "default_commentary_series"
        case reviewMarksEnabled = "review_marks_enabled"
        case continueKeeps = "continue_keeps"
        case updatedAt = "updated_at"
    }

    // MARK: - Plan Selection Helpers

    /// Get array of selected plan IDs
    var planIds: [String] {
        guard !selectedPlanIds.isEmpty else { return [] }
        return selectedPlanIds.components(separatedBy: ",")
    }

    /// Check if a plan is selected
    func isPlanSelected(_ planId: String) -> Bool {
        planIds.contains { LampExactID.same($0, planId) }
    }

    /// Add a plan to selections
    mutating func addPlan(_ planId: String) {
        guard !isPlanSelected(planId) else { return }
        if selectedPlanIds.isEmpty {
            selectedPlanIds = planId
        } else {
            selectedPlanIds += ",\(planId)"
        }
    }

    /// Remove a plan from selections
    mutating func removePlan(_ planId: String) {
        var ids = planIds
        ids.removeAll { LampExactID.same($0, planId) }
        selectedPlanIds = ids.joined(separator: ",")
    }

    /// Get the notification date from hour/minute components
    var planNotificationDate: Date {
        get {
            var dateComponents = DateComponents()
            dateComponents.hour = planNotificationHour
            dateComponents.minute = planNotificationMinute
            return Calendar.current.date(from: dateComponents) ?? Date()
        }
        set {
            planNotificationHour = Calendar.current.component(.hour, from: newValue)
            planNotificationMinute = Calendar.current.component(.minute, from: newValue)
        }
    }

    /// Get selected plans from GRDB
    var selectedPlans: [Plan] {
        let ids = planIds
        guard !ids.isEmpty else { return [] }
        return ids.compactMap { ReadingPlanLibrary.plan(id: $0) }
    }
}

// MARK: - CompletedReading

struct CompletedReading: Codable, Equatable, FetchableRecord, PersistableRecord, Identifiable {
    static let databaseTableName = "completed_readings"

    /// Synced plan IDs are part of the reading's SQLite key. Keep their
    /// bytes distinct. If a snapshot repeats an exact key, take the latest
    /// completion, as the settings planner does.
    static func indexed(_ readings: [CompletedReading]) -> [LampExactID: CompletedReading] {
        Dictionary(readings.map { (LampExactID($0.id), $0) }, uniquingKeysWith: {
            $0.completedAt >= $1.completedAt ? $0 : $1
        })
    }

    var id: String  // Format: "{planId}_{dayIndex}_r{readingIndex}_{year}"
    var planId: String
    var year: Int
    var completedAt: Date

    enum CodingKeys: String, CodingKey {
        case id
        case planId = "plan_id"
        case year
        case completedAt = "completed_at"
    }

    init(id: String, completedAt: Date = Date()) {
        self.id = id
        self.completedAt = completedAt

        // Parse planId and year from id
        // Format: "{planId}_{dayIndex}_r{readingIndex}_{year}"
        let components = id.split(separator: "_")
        if components.count >= 1 {
            self.planId = String(components[0])
        } else {
            self.planId = ""
        }

        if let lastComponent = components.last,
           let parsedYear = Int(lastComponent) {
            self.year = parsedYear
        } else {
            self.year = Calendar.current.component(.year, from: Date())
        }
    }
}

extension UserSettings {
    /// The reader's translation as installed. The setting keeps the ID that
    /// was picked, and syncs as it is, so a device on an older build still
    /// reads it; read here, "BSBs" is "BSB" once the bundle says BSB (core's
    /// `LampTranslationID`, the rename of the IDs ending in "s"), and a
    /// translation that certainly isn't here is the app's own default.
    var readerTranslation: String {
        Self.readerTranslation(savedAs: readerTranslationId, in: .shared)
    }

    /// `readerTranslation` for a saved ID. One that can't be looked up yet
    /// is read as it is.
    static func readerTranslation(savedAs id: String, in database: TranslationDatabase) -> String {
        let translation = database.reading(id)
        do {
            return try database.resolvedID(translation) ?? database.reading(Self().readerTranslationId)
        } catch { return translation }
    }

    /// The installed translations the hidden list hides, read the same way.
    var hiddenTranslationIDs: Set<String> {
        TranslationDatabase.shared.hiddenTranslationIDs(in: hiddenTranslations)
    }
}

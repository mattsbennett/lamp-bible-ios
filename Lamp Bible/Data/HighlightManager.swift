//
//  HighlightManager.swift
//  Lamp Bible
//
//  Created by Claude on 2025-01-21.
//

import Foundation
import SwiftUI
import Combine
import LampModuleKit

/// Observable manager for Bible text highlighting
@MainActor
class HighlightManager: ObservableObject {
    static let shared = HighlightManager(database: .shared)
    private let database: ModuleDatabase

    // MARK: - Published State

    /// Whether highlights are hidden in the reader
    @Published var highlightsHidden: Bool = UserDefaults.standard.bool(forKey: "highlightsHidden") {
        didSet {
            UserDefaults.standard.set(highlightsHidden, forKey: "highlightsHidden")
        }
    }

    /// Whether highlight mode is active (user is selecting text to highlight)
    @Published var isHighlightModeActive: Bool = false

    /// The currently active highlight set ID
    @Published var activeSetId: String?

    /// The currently selected color for new highlights
    @Published var selectedColor: HighlightColor = .yellow

    /// The currently selected style for new highlights
    @Published var selectedStyle: HighlightStyle = .highlight

    /// Cached highlights by verse ref (for current chapter)
    @Published private(set) var highlightsByVerse: [Int: [HighlightEntry]] = [:]

    /// Current translation ID (to filter highlight sets)
    @Published var currentTranslationId: String?

    /// All highlight sets for current translation
    @Published private(set) var availableSets: [HighlightSet] = []

    /// Bumped when a theme is named, renamed or deleted, for what shows
    /// themes' names to read them again.
    @Published private(set) var themesRevision = 0

    func themesChanged() {
        themesRevision += 1
    }

    // MARK: - Private State

    /// The chapter `highlightsByVerse` holds, and the set it was read from.
    private var cachedChapters: [Chapter] = []
    private var cachedSetId: String?
    /// The chapters the reader shows (a plan reading can take several),
    /// read again when the set changes.
    private var shownChapters: [Chapter] = []
    /// Pending syncs, one per highlights module.
    private var syncWorkItems: [String: DispatchWorkItem] = [:]
    private let syncDebounceInterval: TimeInterval = 2.0  // Wait 2 seconds before syncing

    // MARK: - Initialization

    init(database: ModuleDatabase) {
        self.database = database
        if database.isAppDatabase { loadPreferences() }
    }

    // MARK: - Sync

    /// Schedule a debounced sync for a highlight set's module
    private func scheduleSync(setId: String?) {
        guard database.isAppDatabase, let setId else { return }

        // Get the module ID for the active set
        guard let set = try? database.getHighlightSet(id: setId) else { return }

        // Cancel any pending sync of the same module
        syncWorkItems[set.moduleId]?.cancel()

        // Schedule new sync
        let workItem = DispatchWorkItem { [weak self] in
            Task { @MainActor in
                self?.syncWorkItems[set.moduleId] = nil
                self?.performSync(moduleId: set.moduleId)
            }
        }
        syncWorkItems[set.moduleId] = workItem
        DispatchQueue.main.asyncAfter(deadline: .now() + syncDebounceInterval, execute: workItem)
    }

    /// Perform the actual sync
    private func performSync(moduleId: String) {
        Task {
            do {
                try await ModuleSyncManager.shared.exportModule(id: moduleId)
                print("[HighlightManager] Synced highlights module: \(moduleId)")
            } catch {
                print("[HighlightManager] Failed to sync highlights: \(error)")
            }
        }
    }

    // MARK: - Public API

    /// Load highlight sets for a translation
    func loadSetsForTranslation(_ translationId: String) {
        currentTranslationId = translationId
        let previousSetId = activeSetId
        defer {
            // Another set's highlights don't belong on this translation's
            // text: the chapter about to load reads the new set's.
            if activeSetId != previousSetId { clearCache() }
        }

        do {
            availableSets = try database.getHighlightSets(forTranslation: translationId)
            let key = Self.translationKey(translationId)
            // A sync can supply the first set or remove the one we remembered.
            let remembered = firstSetIDs[key]
            if !availableSets.contains(where: { LampExactID.same($0.id, remembered) }) {
                firstSetIDs[key] = availableSets.first?.id
            }

            // If no active set or active set doesn't belong to this translation, select first
            if let activeId = activeSetId {
                if !availableSets.contains(where: { $0.id == activeId }) {
                    activeSetId = availableSets.first?.id
                }
            } else {
                activeSetId = availableSets.first?.id
            }
        } catch {
            print("[HighlightManager] Error loading highlight sets: \(error)")
            availableSets = []
            activeSetId = nil
        }
    }

    // A menu can outlive both the first save and a switch of translation.
    private var firstSets: [LampExactID: Task<HighlightSet, Error>] = [:]
    private var firstSetIDs: [LampExactID: String] = [:]

    private static func translationKey(_ id: String) -> LampExactID {
        LampExactID(LampTranslationID.original(id))
    }

    /// A cold library may have to list its files before it can rule out
    /// a dictionary with this ID. Only publish the choice back on main.
    func createHighlightSet(
        name: String? = nil, description: String? = nil, translationId: String? = nil,
        forFirstHighlight: Bool = false
    ) async throws -> HighlightSet {
        guard let translationId = translationId ?? currentTranslationId else {
            throw HighlightError.noTranslationSelected
        }
        let previousSet = activeSetId
        let set = try await Self.makeSet(name: name, description: description, translationId: translationId, database: database)
        let key = Self.translationKey(translationId)
        if forFirstHighlight || firstSetIDs[key] == nil { firstSetIDs[key] = set.id }

        if currentTranslationId.map(Self.translationKey) == key {
            if !availableSets.contains(where: { $0.id == set.id }) {
                let index = availableSets.firstIndex { LampExactID(set.name) < LampExactID($0.name) }
                availableSets.insert(set, at: index ?? availableSets.endIndex)
            }
            // Keep a choice made while the sheet was saving. A first mark
            // must stay visible even if sync selected a set in the meantime.
            if forFirstHighlight || LampExactID.same(activeSetId, previousSet) {
                activeSetId = set.id
                highlightsByVerse = [:]
                cachedChapters = shownChapters
                cachedSetId = set.id
                savePreferences()
            }
        }

        guard database.isAppDatabase else { return set }
        Task {
            do {
                try await ModuleSyncManager.shared.exportModule(id: set.moduleId)
                print("[HighlightManager] Synced new highlights module: \(set.moduleId)")
            } catch {
                print("[HighlightManager] Failed to sync new highlights module: \(error)")
            }
        }
        return set
    }

    @concurrent nonisolated private static func makeSet(
        name: String?, description: String?, translationId: String, database: ModuleDatabase
    ) async throws -> HighlightSet {
        let translation = try? database.isAppDatabase
            ? TranslationDatabase.shared.getTranslation(id: translationId)
            : database.getTranslation(id: translationId)
        let abbreviation = translation?.abbreviation ?? translationId
        let setName = name ?? "My \(abbreviation.uppercased()) Highlights"
        let base = "\(abbreviation.lowercased())-highlights"
        while true {
            let moduleId = try await database.registry.availableID(base: base)
            let now = Int(Date().timeIntervalSince1970)
            let module = Module(
                id: moduleId, type: .highlights, name: setName, description: description,
                filePath: "\(moduleId).lamp", isEditable: true, createdAt: now, updatedAt: now
            )
            // Both devices record the translation's original ID.
            let set = HighlightSet(
                moduleId: moduleId, name: setName, description: description,
                translationId: LampTranslationID.original(translationId), created: now, lastModified: now
            )
            try Task.checkCancellation()
            if try database.createHighlightSet(set, module: module) { return set }
        }
    }

    /// Delete a highlight set
    func deleteHighlightSet(id: String) async throws {
        guard let set = try database.getHighlightSet(id: id) else {
            return
        }

        let moduleId = set.moduleId

        // Delete the module (cascade will delete set and highlights)
        try database.deleteModule(id: moduleId)
        let key = Self.translationKey(set.translationId)
        if LampExactID.same(firstSetIDs[key], id) { firstSetIDs[key] = nil }

        // Out of the library: a tombstone the next pass carries to every device.
        if database.isAppDatabase {
            await ModuleSyncManager.shared.removeFromLibrary(
                type: .highlights, moduleId: moduleId,
                storage: await ModuleSyncManager.shared.getStorage()
            )
        }

        // Refresh available sets
        if let translationId = currentTranslationId {
            loadSetsForTranslation(translationId)
        }

        // If deleted set was active, select another
        if activeSetId == id {
            activeSetId = availableSets.first?.id
            savePreferences()
        }
    }

    struct Chapter: Equatable {
        let book: Int
        let chapter: Int
    }

    /// Load highlights for a chapter
    func loadHighlightsForChapter(book: Int, chapter: Int) {
        loadHighlights(forChapters: [Chapter(book: book, chapter: chapter)])
    }

    /// Load highlights for the chapters the reader shows together
    func loadHighlights(forChapters chapters: [Chapter]) {
        shownChapters = chapters
        guard let setId = activeSetId else {
            highlightsByVerse = [:]
            cachedSetId = nil
            return
        }

        // Skip if already cached, from this set
        if cachedChapters == chapters && cachedSetId == setId {
            return
        }

        do {
            // Group by verse ref
            var grouped: [Int: [HighlightEntry]] = [:]
            for chapter in chapters {
                for highlight in try database.getHighlights(setId: setId, book: chapter.book, chapter: chapter.chapter) {
                    grouped[highlight.ref, default: []].append(highlight)
                }
            }

            highlightsByVerse = grouped
            cachedChapters = chapters
            cachedSetId = setId
        } catch {
            print("[HighlightManager] Error loading highlights: \(error)")
            // Nothing cached: the next visit reads the chapter again.
            clearCache()
        }
    }

    /// Highlights written elsewhere (a sync, an import) may be in the shown
    /// chapter, or in a set new to this translation: read both again.
    func reloadAfterExternalChange() {
        themesChanged()
        if let translationId = currentTranslationId {
            loadSetsForTranslation(translationId)
        }
        clearCache()
        if !shownChapters.isEmpty {
            loadHighlights(forChapters: shownChapters)
        }
    }

    /// Clear cached highlights (call when chapter changes)
    func clearCache() {
        highlightsByVerse = [:]
        cachedChapters = []
        cachedSetId = nil
    }

    /// Where a new highlight goes: the set and translation as they were
    /// when its words were chosen. Read later, a translation switched
    /// mid-save would take the offsets to another translation's text.
    struct Target {
        let setId: String?
        let translationId: String?
    }

    var target: Target { Target(setId: activeSetId, translationId: currentTranslationId) }

    /// The target with a set to save to, made for its translation if it
    /// has none: several highlights saved together go to one set.
    func resolved(_ target: Target) async throws -> Target {
        if target.setId != nil { return target }
        guard let translationId = target.translationId else { throw HighlightError.noTranslationSelected }
        let key = Self.translationKey(translationId)
        if currentTranslationId.map(Self.translationKey) == key, let activeSetId {
            return Target(setId: activeSetId, translationId: translationId)
        }
        if let first = firstSetIDs[key] {
            return Target(setId: first, translationId: translationId)
        }

        // Two marks made while the library loads belong to the same first set.
        let creation: Task<HighlightSet, Error>
        if let pending = firstSets[key] {
            creation = pending
        } else {
            creation = Task {
                defer { firstSets[key] = nil }
                return try await createHighlightSet(translationId: translationId, forFirstHighlight: true)
            }
            firstSets[key] = creation
        }
        let set = try await creation.value
        return Target(setId: set.id, translationId: translationId)
    }

    /// A split always stays in the original highlight's set. New marks
    /// resolve their target once before making any changes.
    @discardableResult
    func addHighlight(ref: Int, startChar: Int, endChar: Int, style: HighlightStyle, color: HighlightColor, to target: Target) throws -> HighlightEntry {
        guard let setId = target.setId else { throw HighlightError.noActiveSet }

        var highlight = HighlightEntry(
            setId: setId,
            ref: ref,
            sc: startChar,
            ec: endChar,
            style: style,
            color: color
        )

        // Save and get back the entry with assigned ID
        highlight = try database.saveHighlight(highlight)
        try database.updateHighlightSetModified(id: setId)

        // Update cache with the entry that has the ID, if it shows that set
        // (the active one, before any chapter of it has been read)
        if setId == (cachedSetId ?? activeSetId) {
            highlightsByVerse[ref, default: []].append(highlight)
        }

        // Schedule sync
        scheduleSync(setId: highlight.setId)
        return highlight
    }

    /// Marks each span in one style and colour, in the target's set. A
    /// highlight there lying wholly inside a span is replaced rather than
    /// drawn over; one that only overlaps it stays beneath (the Mac's rule).
    @discardableResult
    func mark(_ spans: [HighlightSpan], style: HighlightStyle, color: HighlightColor, to target: Target) throws -> [HighlightEntry] {
        guard let setId = target.setId else { throw HighlightError.noActiveSet }
        var made: [HighlightEntry] = []
        for span in spans {
            for covered in try highlights(setId: setId, ref: span.ref) where covered.sc >= span.sc && covered.ec <= span.ec {
                try removeHighlight(covered)
            }
            made.append(try addHighlight(ref: span.ref, startChar: span.sc, endChar: span.ec, style: style, color: color, to: target))
        }
        return made
    }

    /// A set's highlights at a verse: the shown chapter's from the cache.
    func highlights(setId: String, ref: Int) throws -> [HighlightEntry] {
        if setId == cachedSetId {
            return highlightsByVerse[ref] ?? []
        }
        return try database.getHighlights(setId: setId, ref: ref)
    }

    /// Highlight an entire verse (used by verse number menu action).
    /// `textLength` is the verse's length in Characters as the reader shows
    /// it; without it, the stored text's.
    func highlightEntireVerse(
        _ ref: Int, textLength shownLength: Int? = nil, to target: Target? = nil,
        onError: @escaping (Error) -> Void
    ) {
        let target = target ?? self.target
        let textLength: Int
        if let shownLength {
            textLength = shownLength
        } else {
            guard let translationId = target.translationId else {
                onError(HighlightError.noTranslationSelected)
                return
            }

            // Get the verse text to determine its length
            guard let verse = try? TranslationDatabase.shared.getVerse(translationId: translationId, ref: ref) else {
                onError(HighlightError.verseNotFound)
                return
            }
            textLength = verse.text.count
        }
        guard textLength > 0 else { return }

        let style = selectedStyle
        let color = selectedColor
        if target.setId != nil {
            do {
                try toggleVerse(ref, length: textLength, style: style, color: color, target: target)
            } catch {
                onError(error)
            }
        } else {
            Task {
                do {
                    let resolvedTarget = try await resolved(target)
                    try toggleVerse(ref, length: textLength, style: style, color: color, target: resolvedTarget)
                } catch {
                    onError(error)
                }
            }
        }
    }

    private func toggleVerse(_ ref: Int, length textLength: Int, style: HighlightStyle, color: HighlightColor, target resolvedTarget: Target) throws {
        // Check for existing highlights on this verse, in the target's
        // set: the cache may show another by now
        let existing: [HighlightEntry]
        if resolvedTarget.setId == cachedSetId {
            existing = highlightsByVerse[ref] ?? []
        } else {
            let (_, chapter, book) = splitVerseId(ref)
            existing = try database
                .getHighlights(setId: resolvedTarget.setId ?? "", book: book, chapter: chapter)
                .filter { $0.ref == ref }
        }
        if existing.contains(where: { $0.sc == 0 && $0.ec >= textLength - 1 }) {
            // Already fully highlighted - remove it (toggle behavior)
            for highlight in existing.filter({ $0.sc == 0 && $0.ec >= textLength - 1 }) {
                try removeHighlight(highlight)
            }
        } else {
            // Add highlight for entire verse
            try addHighlight(ref: ref, startChar: 0, endChar: textLength, style: style, color: color, to: resolvedTarget)
        }
    }

    /// Remove a highlight
    func removeHighlight(_ highlight: HighlightEntry) throws {
        guard let id = highlight.id else { return }

        try database.deleteHighlight(id: id)
        try database.updateHighlightSetModified(id: highlight.setId)

        // Update cache
        if var verseHighlights = highlightsByVerse[highlight.ref] {
            verseHighlights.removeAll { $0.id == id }
            highlightsByVerse[highlight.ref] = verseHighlights.isEmpty ? nil : verseHighlights
        }

        // Schedule sync
        scheduleSync(setId: highlight.setId)
    }

    /// Update a highlight's character range
    func updateHighlight(_ highlight: HighlightEntry, newSc: Int, newEc: Int) throws {
        guard let id = highlight.id else { return }

        try database.updateHighlight(id: id, sc: newSc, ec: newEc)
        try database.updateHighlightSetModified(id: highlight.setId)

        // Update cache
        if var verseHighlights = highlightsByVerse[highlight.ref] {
            if let idx = verseHighlights.firstIndex(where: { $0.id == id }) {
                var updated = verseHighlights[idx]
                updated.sc = newSc
                updated.ec = newEc
                verseHighlights[idx] = updated
                highlightsByVerse[highlight.ref] = verseHighlights
            }
        }

        // Schedule sync
        scheduleSync(setId: highlight.setId)
    }

    /// Remove all highlights for a verse
    func removeHighlightsForVerse(ref: Int) throws {
        guard let setId = activeSetId else { return }

        try database.deleteHighlights(setId: setId, ref: ref)
        try database.updateHighlightSetModified(id: setId)

        // Update cache
        highlightsByVerse[ref] = nil

        // Schedule sync
        scheduleSync(setId: setId)
    }

    /// Toggle highlight mode
    func toggleHighlightMode() {
        isHighlightModeActive.toggle()
    }

    /// Get highlights for a specific verse from cache
    func getHighlights(for ref: Int) -> [HighlightEntry] {
        return highlightsByVerse[ref] ?? []
    }

    /// Check if verse has any highlights
    func hasHighlights(for ref: Int) -> Bool {
        return highlightsByVerse[ref]?.isEmpty == false
    }

    /// Check if a new highlight would overlap any existing highlights in a verse
    /// Returns the overlapping highlights if any exist
    func getOverlappingHighlights(ref: Int, startChar: Int, endChar: Int) -> [HighlightEntry] {
        guard let existing = highlightsByVerse[ref] else { return [] }
        return existing.filter { highlight in
            // Check for overlap: ranges overlap if one starts before the other ends
            highlight.sc < endChar && highlight.ec > startChar
        }
    }

    /// Check if a new highlight would overlap any existing highlights
    func hasOverlappingHighlights(ref: Int, startChar: Int, endChar: Int) -> Bool {
        return !getOverlappingHighlights(ref: ref, startChar: startChar, endChar: endChar).isEmpty
    }

    // MARK: - Preferences

    private func savePreferences() {
        guard database.isAppDatabase else { return }
        UserDefaults.standard.set(activeSetId, forKey: "highlight_active_set_id")
        UserDefaults.standard.set(selectedColor.hex, forKey: "highlight_selected_color")
        UserDefaults.standard.set(selectedStyle.rawValue, forKey: "highlight_selected_style")
    }

    private func loadPreferences() {
        if let savedSetId = UserDefaults.standard.string(forKey: "highlight_active_set_id") {
            activeSetId = savedSetId
        }

        if let savedColorHex = UserDefaults.standard.string(forKey: "highlight_selected_color") {
            selectedColor = HighlightColor(hex: savedColorHex)
        }

        if let savedStyleRaw = UserDefaults.standard.object(forKey: "highlight_selected_style") as? Int,
           let savedStyle = HighlightStyle(rawValue: savedStyleRaw) {
            selectedStyle = savedStyle
        }
    }

    /// Select a color and save preference
    func selectColor(_ color: HighlightColor) {
        selectedColor = color
        savePreferences()
    }

    /// Select a style and save preference
    func selectStyle(_ style: HighlightStyle) {
        selectedStyle = style
        savePreferences()
    }

    /// Select active set and save preference
    func selectSet(_ setId: String?) {
        activeSetId = setId
        clearCache()
        savePreferences()
        // The reader doesn't load its chapter again for a set: read it here.
        if !shownChapters.isEmpty {
            loadHighlights(forChapters: shownChapters)
        }
    }
}

/// Words a highlight covers in one verse, as Characters into its text.
struct HighlightSpan: Equatable {
    let ref: Int
    let sc: Int
    let ec: Int
}

// MARK: - Errors

enum HighlightError: LocalizedError {
    case noActiveSet
    case noTranslationSelected
    case verseNotFound
    case highlightNotFound

    var errorDescription: String? {
        switch self {
        case .noActiveSet:
            return "No highlight set is active. Please create or select a highlight set."
        case .noTranslationSelected:
            return "No translation is selected."
        case .verseNotFound:
            return "The verse couldn’t be found in this translation."
        case .highlightNotFound:
            return "Highlight not found."
        }
    }
}

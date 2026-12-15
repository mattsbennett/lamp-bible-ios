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
    private let store: HighlightStore
    private let isAppDatabase: Bool

    // MARK: - Published State

    /// Whether highlights are hidden in the reader
    @Published var highlightsHidden: Bool = UserDefaults.standard.bool(forKey: "highlightsHidden") {
        didSet {
            UserDefaults.standard.set(highlightsHidden, forKey: "highlightsHidden")
            if oldValue && !highlightsHidden && loadFailed {
                Task { await reloadShownChapters() }
            }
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

    @Published var writeFailure: String?
    private(set) var writeTail: Task<Void, Never>?
    private var provisionalID: Int64 = 0
    private var passage = HighlightStore.Passage()
    private var shownChapters: [Chapter] = []
    private var loadGeneration = 0
    private var localGeneration = 0
    private var externalGeneration = 0
    private static let maxExternalRestarts = 2
    private var needsReload = true
    private(set) var loadFailed = false
    private var loading = false
    private(set) var pendingReload: Task<Void, Never>?

    /// Pending syncs, one per highlights module.
    private var syncWorkItems: [LampExactID: DispatchWorkItem] = [:]
    private let syncDebounceInterval: TimeInterval = 2.0  // Wait 2 seconds before syncing

    // MARK: - Initialization

    init(database: ModuleDatabase, afterRead: @escaping @Sendable () async -> Void = {}) {
        store = HighlightStore(database: database, afterRead: afterRead)
        isAppDatabase = database.isAppDatabase
        if isAppDatabase { loadPreferences() }
    }

    // MARK: - Sync

    /// Schedule a debounced sync for a highlight set's module
    private func scheduleSync(setId: String?) {
        guard isAppDatabase, let setId else { return }

        if store.claimed {
            Task { await ModuleSyncManager.shared.scheduleLibraryPass() }
            return
        }
        if let set = availableSets.first(where: { LampExactID.same($0.id, setId) }) {
            debounce(moduleId: set.moduleId)
        } else {
            Task {
                do {
                    if let set = try await store.set(id: setId) { debounce(moduleId: set.moduleId) }
                } catch { print("[HighlightManager] Could not find module: \(error)") }
            }
        }
    }

    private func debounce(moduleId: String) {
        syncWorkItems[LampExactID(moduleId)]?.cancel()
        let workItem = DispatchWorkItem { [weak self] in
            Task { @MainActor in
                self?.syncWorkItems[LampExactID(moduleId)] = nil
                self?.performSync(moduleId: moduleId)
            }
        }
        syncWorkItems[LampExactID(moduleId)] = workItem
        DispatchQueue.main.asyncAfter(deadline: .now() + syncDebounceInterval, execute: workItem)
    }

    /// Perform the actual sync
    private func performSync(moduleId: String) {
        Task {
            do {
                try await store.sync(moduleID: moduleId, using: .shared)
                print("[HighlightManager] Synced highlights module: \(moduleId)")
            } catch {
                print("[HighlightManager] Failed to sync highlights: \(error)")
            }
        }
    }

    // MARK: - Public API

    /// Retire the previous translation's menu and marks as soon as the
    /// reader starts moving. The first load still has a saved preference.
    func beginTranslation(_ id: String) {
        guard !LampExactID.same(currentTranslationId, id) else { return }
        loadGeneration &+= 1
        loading = false
        if let currentTranslationId, Self.translationKey(currentTranslationId) != Self.translationKey(id) {
            activeSetId = nil
        }
        loadFailed = false
        currentTranslationId = id
        availableSets = []
        passage = .init()
        highlightsByVerse = [:]
        shownChapters = []
        needsReload = true
    }

    /// Sync can finish a module on every read. Only imports can use up
    /// the two restarts. A snapshot predating a local edit is never safe.
    private func shouldRestart(local: Int, external: Int, remaining: inout Int) -> Bool {
        if local != localGeneration { return true }
        guard external != externalGeneration, remaining > 0 else { return false }
        remaining -= 1
        return true
    }

    func loadSetsForTranslation(_ translationId: String, chapters: [Chapter] = [],
                                isCurrent: () -> Bool = { true }) async {
        guard isCurrent() else { return }
        beginTranslation(translationId)
        loadGeneration &+= 1
        let generation = loadGeneration
        loading = true
        defer {
            if generation == loadGeneration { loading = false }
        }
        var remaining = Self.maxExternalRestarts
        var retried = false
        while true {
            let local = localGeneration
            let external = externalGeneration
            let result: Result<HighlightStore.Passage, Error>
            do {
                await writeTail?.value
                let start = DispatchTime.now().uptimeNanoseconds
                let loaded = try await store.passage(translation: translationId, chapters: chapters)
                let ms = Double(DispatchTime.now().uptimeNanoseconds - start) / 1_000_000
                print("[HighlightManager] \(loaded.storeName) passage read \(String(format: "%.2f", ms)) ms")
                result = .success(loaded)
            } catch {
                result = .failure(error)
            }
            guard generation == loadGeneration else { return }
            guard isCurrent() else {
                // Navigation can retire this read without starting another.
                if needsReload && !shownChapters.isEmpty { scheduleReload() }
                return
            }
            if shouldRestart(local: local, external: external, remaining: &remaining) { continue }

            switch result {
            case .failure(let error):
                if remaining > 0 && !retried {
                    retried = true
                    continue
                }
                loadFailed = true
                print("[HighlightManager] Error loading highlights: \(error)")
                needsReload = true
                if availableSets.isEmpty { activeSetId = nil }
                if chapters != shownChapters || activeSetId == nil {
                    shownChapters = chapters
                    passage = .init()
                    // A saved edit must draw even before the next successful read.
                    if !chapters.isEmpty {
                        for set in availableSets { passage.marks[LampExactID(set.id)] = [:] }
                    }
                    highlightsByVerse = [:]
                }
                // A fresh load has its own retry. A persistent read error
                // without further imports must not queue itself forever.
                if remaining == 0 { scheduleReload() }
            case .success(let loaded):
                shownChapters = chapters
                passage = loaded
                loadFailed = false
                needsReload = external != externalGeneration
                availableSets = loaded.sets
                let key = Self.translationKey(translationId)
                if !availableSets.contains(where: { LampExactID.same($0.id, firstSetIDs[key]) }) {
                    firstSetIDs[key] = availableSets.first?.id
                }
                if !availableSets.contains(where: { LampExactID.same($0.id, activeSetId) }) {
                    activeSetId = availableSets.first?.id
                }
                showActiveSet()
                themesChanged()
                if needsReload { scheduleReload() }
            }
            return
        }
    }

    private func showActiveSet() {
        highlightsByVerse = activeSetId.flatMap { passage.marks[LampExactID($0)] } ?? [:]
    }

    func themes(for setId: String) -> [HighlightTheme] {
        passage.themes[LampExactID(setId)] ?? []
    }

    func changeTheme(_ theme: HighlightTheme, removing: Bool = false) {
        do {
            try persist(.theme(theme, removing: removing))
        } catch {
            print("[HighlightManager] Could not change theme: \(error)")
            return
        }
        localGeneration &+= 1
        let key = LampExactID(theme.setId)
        var entries = passage.themes[key] ?? []
        entries.removeAll { LampExactID.same($0.id, theme.id) }
        if !removing { entries.append(theme) }
        passage.themes[key] = entries.sorted { ($0.style, $0.color) < ($1.style, $1.color) }
        themesChanged()
        guard isAppDatabase, !store.claimed else { return }
        Task {
            do {
                if let set = try await store.set(id: theme.setId) {
                    try await store.sync(moduleID: set.moduleId, using: .shared)
                }
            } catch { print("[HighlightManager] Could not sync theme: \(error)") }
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
        let set = try await store.makeSet(name: name, description: description, translationId: translationId)
        let key = Self.translationKey(translationId)
        localGeneration &+= 1
        if forFirstHighlight || firstSetIDs[key] == nil { firstSetIDs[key] = set.id }

        if currentTranslationId.map(Self.translationKey) == key {
            if !availableSets.contains(where: { LampExactID.same($0.id, set.id) }) {
                passage.marks[LampExactID(set.id)] = [:]
                let index = availableSets.firstIndex { LampExactID(set.name) < LampExactID($0.name) }
                availableSets.insert(set, at: index ?? availableSets.endIndex)
            }
            // Keep a choice made while the sheet was saving. A first mark
            // must stay visible even if sync selected a set in the meantime.
            if forFirstHighlight || LampExactID.same(activeSetId, previousSet) {
                activeSetId = set.id
                showActiveSet()
                savePreferences()
            }
        }

        guard isAppDatabase else { return set }
        Task {
            do {
                try await store.sync(moduleID: set.moduleId, using: .shared)
                print("[HighlightManager] Synced new highlights module: \(set.moduleId)")
            } catch {
                print("[HighlightManager] Failed to sync new highlights module: \(error)")
            }
        }
        return set
    }

    /// Delete a highlight set
    func deleteHighlightSet(id: String) async throws {
        await writeTail?.value
        guard let set = try await store.deleteSet(id: id) else { return }
        let moduleId = set.moduleId
        localGeneration &+= 1
        let key = Self.translationKey(set.translationId)
        if LampExactID.same(firstSetIDs[key], id) { firstSetIDs[key] = nil }
        availableSets.removeAll { LampExactID.same($0.id, id) }
        passage.marks[LampExactID(id)] = nil
        passage.themes[LampExactID(id)] = nil
        if LampExactID.same(activeSetId, id) { selectSet(availableSets.first?.id) }

        // Out of the library: a tombstone the next pass carries to every device.
        if isAppDatabase, !moduleId.isEmpty {
            await ModuleSyncManager.shared.removeFromLibrary(
                type: .highlights, moduleId: moduleId,
                storage: ModuleSyncManager.shared.getStorage()
            )
        }

        await reloadShownChapters()
    }

    struct Chapter: Equatable {
        let book: Int
        let chapter: Int
    }

    func loadHighlights(forChapters chapters: [Chapter], translation: String,
                        isCurrent: () -> Bool = { true }) async {
        if !needsReload, LampExactID.same(translation, currentTranslationId), shownChapters == chapters,
           !loading { return }
        await loadSetsForTranslation(translation, chapters: chapters, isCurrent: isCurrent)
    }

    /// A later navigation or reload takes responsibility for its own marks.
    private func scheduleReload() {
        let generation = loadGeneration
        pendingReload = Task { [weak self] in
            guard let self, generation == loadGeneration, needsReload,
                  let translation = currentTranslationId else { return }
            await loadSetsForTranslation(translation, chapters: shownChapters)
        }
    }

    func reloadAfterExternalChange() async {
        externalGeneration &+= 1
        await reloadShownChapters()
    }

    private func reloadShownChapters() async {
        needsReload = true
        // The in-flight reader will retry or schedule the refresh.
        guard !loading, let translation = currentTranslationId else { return }
        await loadSetsForTranslation(translation, chapters: shownChapters)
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
        // A failed read is not evidence that the first set is missing.
        if loadFailed, currentTranslationId.map(Self.translationKey) == key {
            guard !loading else { throw HighlightError.noActiveSet }
            await loadSetsForTranslation(translationId, chapters: shownChapters)
            guard !loadFailed else { throw HighlightError.noActiveSet }
            if currentTranslationId.map(Self.translationKey) == key, let activeSetId {
                return Target(setId: activeSetId, translationId: translationId)
            }
        }
        if let first = firstSetIDs[key] {
            return Target(setId: first, translationId: translationId)
        }

        // Two marks made while the library loads belong to the same first set.
        let creation: Task<HighlightSet, Error>
        let pending = firstSets[key]
        if let pending {
            creation = pending
        } else {
            creation = Task {
                defer { firstSets[key] = nil }
                return try await createHighlightSet(translationId: translationId, forFirstHighlight: true)
            }
            firstSets[key] = creation
        }
        do {
            let set = try await creation.value
            return Target(setId: set.id, translationId: translationId)
        } catch is CancellationError where pending != nil {
            try Task.checkCancellation()
            return try await resolved(target)
        }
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

        if let saved = try persist(.add(highlight))?.saved {
            highlight = saved
        } else {
            provisionalID -= 1
            highlight.id = provisionalID
            edit(setId: setId, ref: ref) { entries in
                if let key = highlight.libraryKey { entries.removeAll { $0.libraryKey == key } }
                entries.append(highlight)
            }
            return highlight
        }

        edit(setId: setId, ref: ref) { $0.append(highlight) }

        return highlight
    }

    /// A tap draws before this turn ends. A later read waits for all
    /// edits already submitted, even if the reader has since moved.
    @discardableResult
    private func persist(_ edit: HighlightStore.Edit) throws -> HighlightStore.Written? {
        if let written = try store.writeHere(edit) {
            if case .theme = edit { return written }
            scheduleSync(setId: edit.setID)
            return written
        }
        writeTail = Task { [writeTail] in
            await writeTail?.value
            do {
                try await store.writeLibrary(edit)
                scheduleSync(setId: edit.setID)
            } catch {
                let message = switch edit {
                case .add: "Couldn’t save the highlight."
                case .remove: "Couldn’t remove the highlight."
                case .move: "Couldn’t move the highlight."
                case .clear: "Couldn’t clear the highlights."
                case .theme: "Couldn’t change the theme."
                }
                writeFailure = "\(message) \(error.localizedDescription)"
                localGeneration &+= 1
                // A reload waits for the tail, so it must run outside this task.
                needsReload = true
                if !loading { scheduleReload() }
            }
        }
        return nil
    }

    private func edit(setId: String, ref: Int, _ change: (inout [HighlightEntry]) -> Void) {
        localGeneration &+= 1
        let key = LampExactID(setId)
        guard var rows = cachedMarks(for: Target(setId: setId, translationId: nil), refs: [ref]) else { return }
        var entries = rows[ref] ?? []
        change(&entries)
        rows[ref] = entries.isEmpty ? nil : entries
        passage.marks[key] = rows
        if LampExactID.same(setId, activeSetId) { highlightsByVerse = rows }
    }

    /// A menu can outlive a page. Only the shown chapters (or a newly
    /// created, empty set) can answer without going back to disk.
    func cachedMarks(for target: Target, refs: [Int]) -> [Int: [HighlightEntry]]? {
        guard let id = target.setId, let rows = passage.marks[LampExactID(id)] else { return nil }
        guard shownChapters.isEmpty || refs.allSatisfy({ ref in
            shownChapters.contains { $0.book == ref / 1_000_000 && $0.chapter == ref / 1000 % 1000 }
        }) else { return nil }
        return rows
    }

    private func marks(for target: Target, refs: [Int]) async throws -> [Int: [HighlightEntry]] {
        guard let setId = target.setId else { throw HighlightError.noActiveSet }
        var remaining = Self.maxExternalRestarts
        while true {
            if let rows = cachedMarks(for: target, refs: refs) { return rows }
            let local = localGeneration
            let external = externalGeneration
            await writeTail?.value
            let rows = try await store.marks(setId: setId, refs: Set(refs))
            if !shouldRestart(local: local, external: external, remaining: &remaining) { return rows }
        }
    }

    @discardableResult
    func mark(_ spans: [HighlightSpan], style: HighlightStyle, color: HighlightColor, to target: Target) async throws -> [HighlightEntry] {
        let rows = try await marks(for: target, refs: spans.map(\.ref))
        return try mark(spans, style: style, color: color, to: target, replacing: rows)
    }

    /// Replace only marks wholly inside the selection. Keep partial
    /// overlaps beneath it. Publish each assigned ID before returning.
    func mark(_ spans: [HighlightSpan], style: HighlightStyle, color: HighlightColor, to target: Target,
              replacing rows: [Int: [HighlightEntry]]) throws -> [HighlightEntry] {
        var made: [HighlightEntry] = []
        for span in spans {
            for covered in rows[span.ref] ?? [] where covered.sc >= span.sc && covered.ec <= span.ec {
                try removeHighlight(covered)
            }
            made.append(try addHighlight(ref: span.ref, startChar: span.sc, endChar: span.ec, style: style, color: color, to: target))
        }
        return made
    }

    func highlightEntireVerse(
        _ ref: Int, textLength shownLength: Int? = nil, to target: Target? = nil,
        onError: @escaping (Error) -> Void
    ) {
        let target = target ?? self.target
        let style = selectedStyle
        let color = selectedColor
        func toggle(_ target: Target, length: Int, rows: [Int: [HighlightEntry]]) throws {
            guard length > 0 else { return }
            let full = (rows[ref] ?? []).filter { $0.sc == 0 && $0.ec >= length - 1 }
            if full.isEmpty {
                try addHighlight(ref: ref, startChar: 0, endChar: length, style: style, color: color, to: target)
            } else {
                for entry in full { try removeHighlight(entry) }
            }
        }
        if let shownLength, let rows = cachedMarks(for: target, refs: [ref]) {
            do { try toggle(target, length: shownLength, rows: rows) } catch { onError(error) }
            return
        }
        Task {
            do {
                let length: Int
                if let shownLength {
                    length = shownLength
                } else {
                    guard let translation = target.translationId else { throw HighlightError.noTranslationSelected }
                    length = try await store.length(translation: translation, ref: ref)
                }
                guard length > 0 else { return }
                let destination = try await resolved(target)
                let rows = try await marks(for: destination, refs: [ref])
                try toggle(destination, length: length, rows: rows)
            } catch { onError(error) }
        }
    }

    func removeSearchHit(_ entry: HighlightEntry, setId: String) async throws -> Bool {
        guard LampExactID.same(entry.setId, setId) else { return false }
        let removal = Task { [writeTail] in
            await writeTail?.value
            guard try await store.removeSearchHit(entry) else { return false }
            edit(setId: entry.setId, ref: entry.ref) { entries in
                if let index = entries.firstIndex(where: { $0.key == entry.key }) { entries.remove(at: index) }
            }
            scheduleSync(setId: entry.setId)
            return true
        }
        writeTail = Task { _ = await removal.result }
        return try await removal.value
    }

    func removeHighlight(_ highlight: HighlightEntry) throws {
        guard let id = highlight.id else { return }
        let queued = try persist(.remove(highlight)) == nil
        edit(setId: highlight.setId, ref: highlight.ref) { entries in
            if let index = entries.firstIndex(where: { queued ? $0.key == highlight.key : $0.id == id }) {
                entries.remove(at: index)
            }
        }
    }

    func updateHighlight(_ highlight: HighlightEntry, newSc: Int, newEc: Int) throws {
        guard let id = highlight.id else { return }
        let queued = try persist(.move(highlight, newSc, newEc)) == nil
        edit(setId: highlight.setId, ref: highlight.ref) { entries in
            guard let index = entries.firstIndex(where: { queued ? $0.key == highlight.key : $0.id == id }) else { return }
            if queued {
                guard highlight.sc != newSc || highlight.ec != newEc else { return }
                var destination = highlight
                destination.sc = newSc
                destination.ec = newEc
                if let key = destination.libraryKey, entries.contains(where: { $0.libraryKey == key }) {
                    entries.remove(at: index)
                    return
                }
            }
            entries[index].sc = newSc
            entries[index].ec = newEc
        }
    }

    func removeHighlightsForVerse(ref: Int) throws {
        guard let setId = activeSetId else { return }
        try persist(.clear(setId, ref))
        edit(setId: setId, ref: ref) { $0.removeAll() }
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
        guard isAppDatabase else { return }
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
        guard !LampExactID.same(setId, activeSetId) else { return }
        localGeneration &+= 1
        activeSetId = setId
        showActiveSet()
        savePreferences()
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

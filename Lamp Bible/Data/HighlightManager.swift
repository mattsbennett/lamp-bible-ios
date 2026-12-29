//
//  HighlightManager.swift
//  Lamp Bible
//
//  Created by Claude on 2025-01-21.
//

import Foundation
import SwiftUI
import Combine
import LampCore
import LampModuleKit

/// One reader's highlights: the passage it shows, the sets of its
/// translation, and which of them it draws and marks go to. Nothing another
/// reader does changes these, except a change to the highlights themselves,
/// which `HighlightWrites` tells every reader of.
@MainActor
class HighlightManager: ObservableObject {
    let writes: HighlightWrites
    private var store: HighlightStore { writes.store }
    #if DEBUG
    var beforeLibraryWrite: (() async throws -> Void)? {
        get { writes.beforeLibraryWrite }
        set { writes.beforeLibraryWrite = newValue }
    }
    var afterMakingSet: (() async throws -> Void)? {
        get { writes.afterMakingSet }
        set { writes.afterMakingSet = newValue }
    }
    #endif

    // MARK: - The Same in Every Reader

    /// Whether highlights are hidden in the reader
    var highlightsHidden: Bool {
        get { writes.highlightsHidden }
        set { writes.highlightsHidden = newValue }
    }

    /// The color and style for new highlights
    var selectedColor: HighlightColor { writes.selectedColor }
    var selectedStyle: HighlightStyle { writes.selectedStyle }

    var writeFailure: String? {
        get { writes.writeFailure }
        set { writes.writeFailure = newValue }
    }

    var writeTail: Task<Void, Never>? { writes.writeTail }

    // MARK: - Published State

    /// The currently active highlight set ID
    @Published var activeSetId: String?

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

    /// Bumped as the passage shown gives way to another, for what was opened
    /// on its words to close. The same chapters read again don't count.
    @Published private(set) var retirements = 0

    // MARK: - Private State

    private var relay: AnyCancellable?
    private var passage = HighlightStore.Passage()
    private var shownChapters: [Chapter] = [] {
        didSet { if shownChapters != oldValue { retirements &+= 1 } }
    }
    private var loadGeneration = 0
    private static let maxExternalRestarts = 2
    /// What this device had ended before what's shown was read. What's
    /// asked of it gives this, so a wipe refuses it.
    private(set) var since: Int
    var needsReload = true
    private(set) var loadFailed = false
    private var loading = false
    private(set) var pendingReload: Task<Void, Never>?

    // MARK: - Initialization

    init(writes: HighlightWrites) {
        self.writes = writes
        since = writes.store.database.personalWrites.count
        activeSetId = writes.rememberedSetId
        relay = writes.objectWillChange.sink { [weak self] in self?.objectWillChange.send() }
        writes.join(self)
    }

    /// A reader with a line of its own.
    convenience init(
        database: ModuleDatabase, preferences: UserDefaults? = nil,
        beforeRead: @escaping @Sendable () async throws -> Void = {}, afterRead: @escaping @Sendable () async -> Void = {}
    ) {
        self.init(writes: HighlightWrites(
            database: database, preferences: preferences, beforeRead: beforeRead, afterRead: afterRead
        ))
    }

    func report(_ error: Error) { writes.report(error) }

    // MARK: - Changes

    /// A change made in any reader, or to all. Only what is of this
    /// passage is taken.
    func receive(_ change: HighlightWrites.Change) {
        switch change {
        case .marks(let setId, let ref, let edit):
            guard var marks = rows(of: setId, refs: [ref]) else { return }
            var entries = marks[ref] ?? []
            edit(&entries)
            marks[ref] = entries.isEmpty ? nil : entries
            passage.marks[LampExactID(setId)] = marks
            if LampExactID.same(setId, activeSetId) { highlightsByVerse = marks }
        case .themes(let setId, let edit):
            guard availableSets.contains(where: { LampExactID.same($0.id, setId) }) else { return }
            if var themes = passage.themes[LampExactID(setId)] {
                edit(&themes)
                passage.themes[LampExactID(setId)] = themes
            }
            themesChanged()
        case .madeSet(let set, let empty, let selecting):
            show(made: set, empty: empty, selecting: selecting)
        case .deletedSet(let id):
            availableSets.removeAll { LampExactID.same($0.id, id) }
            passage.marks[LampExactID(id)] = nil
            passage.themes[LampExactID(id)] = nil
            guard LampExactID.same(activeSetId, id) else { return }
            activeSetId = setToOpen
            showActiveSet()
            if writes.rememberedSetId == nil { writes.remember(activeSetId, in: currentTranslationId) }
        case .folded(let from, let into):
            if LampExactID.same(activeSetId, from) { activeSetId = into }
        case .stale:
            needsReload = true
            if !loading { scheduleReload() }
        case .forgotten:
            since = store.database.personalWrites.count
            loadGeneration &+= 1
            loading = false
            passage = .init()
            availableSets = []
            activeSetId = nil
            highlightsByVerse = [:]
            themesChanged()
            needsReload = true
            scheduleReload()
        }
    }

    private func show(made set: HighlightSet, empty: Bool, selecting: HighlightWrites.Selecting) {
        guard let currentTranslationId, HighlightWrites.translationKey(currentTranslationId)
                == HighlightWrites.translationKey(set.translationId) else { return }
        if !availableSets.contains(where: { LampExactID.same($0.id, set.id) }) {
            passage.marks[LampExactID(set.id)] = empty ? [:] : nil
            passage.themes[LampExactID(set.id)] = empty ? [] : nil
            let index = availableSets.firstIndex { LampExactID(set.name) < LampExactID($0.name) }
            availableSets.insert(set, at: index ?? availableSets.endIndex)
        }
        // Keep a choice made while the sheet was saving. A first mark
        // must stay visible even if sync selected a set in the meantime.
        switch selecting {
        case .always: break
        case .unlessChanged(let before): guard LampExactID.same(activeSetId, before) else { return }
        case .ifNone: guard activeSetId == nil else { return }
        }
        activeSetId = set.id
        showActiveSet()
        if case .ifNone = selecting { return }
        writes.remember(set.id, in: set.translationId)
    }

    /// The set last chosen in this translation, or else the first.
    private var setToOpen: String? {
        let chosen = [currentTranslationId.flatMap(writes.chosenSetId), writes.rememberedSetId].compactMap { id in
            availableSets.first { LampExactID.same($0.id, id) }
        }
        return (chosen.first ?? availableSets.first)?.id
    }

    // MARK: - Public API

    /// Retire the previous translation's menu and marks as soon as the
    /// reader starts moving. The first load still has a saved preference.
    func beginTranslation(_ id: String) {
        guard !LampExactID.same(currentTranslationId, id) else { return }
        loadGeneration &+= 1
        loading = false
        if let currentTranslationId, HighlightWrites.translationKey(currentTranslationId) != HighlightWrites.translationKey(id) {
            activeSetId = nil
        }
        writes.beganReading(id)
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
        if local != writes.localGeneration { return true }
        guard external != writes.externalGeneration, remaining > 0 else { return false }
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
            let local = writes.localGeneration
            let external = writes.externalGeneration
            let count = store.database.personalWrites.count
            let result: Result<HighlightStore.Passage, Error>
            do {
                await writeTail?.value
                let start = DispatchTime.now().uptimeNanoseconds
                let loaded = try await store.passage(translation: translationId, chapters: chapters)
                let ms = Double(DispatchTime.now().uptimeNanoseconds - start) / 1_000_000
                print("[HighlightManager] Passage read \(String(format: "%.2f", ms)) ms")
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
                    // A set's themes are the same in every chapter.
                    passage = .init(themes: passage.themes)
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
                since = count
                passage = loaded
                for set in loaded.sets where passage.themes[LampExactID(set.id)] == nil {
                    passage.themes[LampExactID(set.id)] = []
                }
                loadFailed = false
                needsReload = external != writes.externalGeneration
                writes.loaded(loaded.sets, for: translationId)
                availableSets = loaded.sets
                if !availableSets.contains(where: { LampExactID.same($0.id, activeSetId) }) {
                    activeSetId = setToOpen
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

    /// A set's themes, or nil where this reader hasn't read them, which
    /// isn't the same as a set without any.
    func themes(for setId: String) -> [HighlightTheme]? {
        passage.themes[LampExactID(writes.live(setId))]
    }

    /// A theme to be named or edited, as it is when its editor opens.
    struct ThemeEdit: Identifiable {
        let id = UUID()
        let setId: String
        let color: HighlightColor
        let style: HighlightStyle
        let existing: HighlightTheme?
        let since: Int
    }

    /// Nil where the set's themes haven't been read: the editor would open
    /// blank, and saving it could replace a theme it never showed.
    func themeEdit(setId: String, color: HighlightColor, style: HighlightStyle) -> ThemeEdit? {
        guard let themes = themes(for: setId) else { return nil }
        let existing = themes.first { $0.highlightColor == color && $0.highlightStyle == style }
        return ThemeEdit(setId: writes.live(setId), color: color, style: style, existing: existing, since: since)
    }

    func changeTheme(_ theme: HighlightTheme, removing: Bool = false, since count: Int) {
        writes.changeTheme(theme, removing: removing, since: count)
    }

    func applyFolds(_ folds: [LampLibrary.HighlightSetFold], defaults: UserDefaults) async {
        await writes.applyFolds(folds, defaults: defaults)
    }

    /// A set for this reader's translation unless another is named, which it
    /// then shows.
    func createHighlightSet(
        name: String? = nil, description: String? = nil, translationId: String? = nil,
        forFirstHighlight: Bool = false, since count: Int
    ) async throws -> HighlightSet {
        guard let translationId = translationId ?? currentTranslationId else {
            throw HighlightError.noTranslationSelected
        }
        return try await writes.makeSet(
            name: name, description: description, translationId: translationId, forFirstHighlight: forFirstHighlight,
            since: count, asking: self
        )
    }

    /// A set chosen to be deleted, which keeps the count of the list it was
    /// chosen from. The list is read again behind the question.
    struct SetDeletion {
        let set: HighlightSet
        let since: Int
    }

    func deletion(of set: HighlightSet) -> SetDeletion { SetDeletion(set: set, since: since) }

    func delete(_ chosen: SetDeletion) async throws {
        try await deleteHighlightSet(id: chosen.set.id, since: chosen.since)
    }

    /// Delete a highlight set
    func deleteHighlightSet(id: String, since count: Int) async throws {
        try await writes.deleteSet(id: id, since: count)
    }

    struct Chapter: Equatable {
        let book: Int
        let chapter: Int
    }

    /// The chapters a passage takes in, in order.
    static func chapters(of verses: [TranslationVerse]) -> [Chapter] {
        verses.reduce(into: []) { chapters, verse in
            let chapter = Chapter(book: verse.book, chapter: verse.chapter)
            if chapters.last != chapter { chapters.append(chapter) }
        }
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
        await writes.externalChange()
    }

    func reloadShownChapters() async {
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
        let since: Int
    }

    var target: Target { Target(setId: activeSetId, translationId: currentTranslationId, since: since) }

    /// The target for words of a passage. Nil while this reader is on its
    /// way to another: its sets would count another translation's words, or
    /// its marks be another chapter's.
    func target(in translation: String, chapters: [Chapter]) -> Target? {
        isShowing(translation, chapters) ? target : nil
    }

    func isShowing(_ translation: String, _ chapters: [Chapter] = []) -> Bool {
        guard let currentTranslationId, LampTranslationID.sameTranslation(currentTranslationId, translation)
        else { return false }
        return chapters.allSatisfy(shownChapters.contains)
    }

    /// The target with a set to save to, made for its translation if it
    /// has none: several highlights saved together go to one set.
    func resolved(_ target: Target) async throws -> Target {
        if let id = target.setId {
            return Target(setId: writes.live(id), translationId: target.translationId, since: target.since)
        }
        guard let translationId = target.translationId else { throw HighlightError.noTranslationSelected }
        let key = HighlightWrites.translationKey(translationId)
        if currentTranslationId.map(HighlightWrites.translationKey) == key, let activeSetId {
            return Target(setId: activeSetId, translationId: translationId, since: target.since)
        }
        // A failed read is not evidence that the first set is missing.
        if loadFailed, currentTranslationId.map(HighlightWrites.translationKey) == key {
            guard !loading else { throw HighlightError.noActiveSet }
            await loadSetsForTranslation(translationId, chapters: shownChapters)
            guard !loadFailed else { throw HighlightError.noActiveSet }
            if currentTranslationId.map(HighlightWrites.translationKey) == key, let activeSetId {
                return Target(setId: activeSetId, translationId: translationId, since: target.since)
            }
        }
        guard let first = try await writes.firstSet(for: translationId, since: target.since, asking: self)
        else { return try await resolved(target) }
        return Target(setId: first, translationId: translationId, since: target.since)
    }

    /// A split always stays in the original highlight's set. New marks
    /// resolve their target once before making any changes.
    @discardableResult
    func addHighlight(ref: Int, startChar: Int, endChar: Int, style: HighlightStyle, color: HighlightColor, to target: Target) throws -> HighlightEntry {
        guard let id = target.setId else { throw HighlightError.noActiveSet }
        let mark = HighlightEntry(setId: id, ref: ref, sc: startChar, ec: endChar, style: style, color: color)
        return try replace([], with: [mark], requiringOld: false, since: target.since)[0]
    }

    /// `new` in place of `old`: all of it is saved, or none. With
    /// `requiringOld`, they are the parts of one mark.
    private func replace(
        _ old: [HighlightEntry], with new: [HighlightEntry], requiringOld: Bool, since count: Int
    ) throws -> [HighlightEntry] {
        guard !new.isEmpty else { return [] }
        let old = old.map(writes.live)
        var made = new.map(writes.live)
        try writes.persist(old.isEmpty && made.count == 1 ? .add(made[0]) : .replace(old, with: made, requiringOld: requiringOld),
                           since: count)
        for index in made.indices { made[index].id = writes.nextProvisionalID() }
        if requiringOld, let whole = old.first {
            // In its place, so a mark drawn over it stays over its parts.
            edit(setId: whole.setId, ref: whole.ref) { [made] entries in
                let keys = Set(made.map(\.key))
                entries.removeAll { $0.key != whole.key && keys.contains($0.key) }
                let place = entries.firstIndex { $0.key == whole.key } ?? entries.count
                entries.removeAll { $0.key == whole.key }
                entries.insert(contentsOf: made, at: min(place, entries.count))
            }
            return made
        }
        for mark in old { edit(setId: mark.setId, ref: mark.ref) { $0.removeAll { $0.key == mark.key } } }
        for mark in made {
            edit(setId: mark.setId, ref: mark.ref) { entries in
                if let key = mark.libraryKey { entries.removeAll { $0.libraryKey == key } }
                entries.append(mark)
            }
        }
        return made
    }

    /// Leaves a mark only on `spans` of its words.
    func cut(_ mark: HighlightEntry, to spans: [(sc: Int, ec: Int)], since count: Int) throws {
        guard let first = spans.first else { return try removeHighlight(mark, since: count) }
        guard spans.count > 1 else { return try updateHighlight(mark, newSc: first.sc, newEc: first.ec, since: count) }
        // Copies, so each keeps the colour as it is stored.
        _ = try replace([mark], with: spans.map { span in
            var part = mark
            (part.sc, part.ec) = span
            return part
        }, requiringOld: true, since: count)
    }

    /// Drawn in every reader that shows it, in this turn.
    private func edit(setId: String, ref: Int, _ change: @escaping (inout [HighlightEntry]) -> Void) {
        writes.send(.marks(setId: setId, ref: ref, change))
    }

    /// A menu can outlive a page. Only the shown chapters (or a newly
    /// created, empty set) can answer without going back to disk.
    func cachedMarks(for target: Target, refs: [Int]) -> [Int: [HighlightEntry]]? {
        guard let id = target.setId, target.translationId.map({ isShowing($0) }) ?? true else { return nil }
        return rows(of: id, refs: refs)
    }

    private func rows(of setId: String, refs: [Int]) -> [Int: [HighlightEntry]]? {
        guard let rows = passage.marks[LampExactID(writes.live(setId))] else { return nil }
        guard shownChapters.isEmpty || refs.allSatisfy({ ref in
            shownChapters.contains { $0.book == ref / 1_000_000 && $0.chapter == ref / 1000 % 1000 }
        }) else { return nil }
        return rows
    }

    /// A mark shown a while ago, as it is now. Nil if it has since been
    /// removed, or changed to cover other words. Where the reader can't say,
    /// it is taken to be there still.
    func asItIs(_ shown: HighlightEntry) -> HighlightEntry? {
        let shown = writes.live(shown)
        guard let rows = rows(of: shown.setId, refs: [shown.ref]) else { return shown }
        let same = (rows[shown.ref] ?? []).filter { $0.key == shown.key }
        return same.first { $0.id == shown.id } ?? same.first
    }

    private func marks(for target: Target, refs: [Int]) async throws -> [Int: [HighlightEntry]] {
        guard let setId = target.setId else { throw HighlightError.noActiveSet }
        // The cached sets are all of the translation shown. Another's
        // counts characters into other words, and would lose the wrong ones.
        if cachedMarks(for: target, refs: refs) == nil, let translation = target.translationId,
           let set = try await store.set(id: writes.live(setId)),
           !LampTranslationID.sameTranslation(set.translationId, translation) {
            throw HighlightError.noActiveSet
        }
        var remaining = Self.maxExternalRestarts
        while true {
            if let rows = cachedMarks(for: target, refs: refs) { return rows }
            let local = writes.localGeneration
            let external = writes.externalGeneration
            await writeTail?.value
            let rows = try await store.marks(setId: writes.live(setId), refs: Set(refs))
            if !shouldRestart(local: local, external: external, remaining: &remaining) { return rows }
        }
    }

    @discardableResult
    func mark(_ spans: [HighlightSpan], style: HighlightStyle, color: HighlightColor, to target: Target) async throws -> [HighlightEntry] {
        let rows = try await marks(for: target, refs: spans.map(\.ref))
        return try mark(spans, style: style, color: color, to: target, replacing: rows)
    }

    /// Replace only marks wholly inside the selection. Keep partial
    /// overlaps beneath it.
    func mark(_ spans: [HighlightSpan], style: HighlightStyle, color: HighlightColor, to target: Target,
              replacing rows: [Int: [HighlightEntry]]) throws -> [HighlightEntry] {
        guard let id = target.setId else { throw HighlightError.noActiveSet }
        let covered = spans.flatMap { span in (rows[span.ref] ?? []).filter { $0.sc >= span.sc && $0.ec <= span.ec } }
        return try replace(covered, with: spans.map {
            HighlightEntry(setId: id, ref: $0.ref, sc: $0.sc, ec: $0.ec, style: style, color: color)
        }, requiringOld: false, since: target.since)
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
                for entry in full { try removeHighlight(entry, since: target.since) }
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

    func removeSearchHit(_ found: HighlightEntry, setId: String) async throws -> Bool {
        try await writes.removeSearchHit(found, setId: setId)
    }

    func removeHighlight(_ highlight: HighlightEntry, since count: Int) throws {
        let highlight = writes.live(highlight)
        try writes.persist(.remove(highlight), since: count)
        edit(setId: highlight.setId, ref: highlight.ref) { entries in
            if let index = entries.firstIndex(where: { $0.key == highlight.key }) {
                entries.remove(at: index)
            }
        }
    }

    func updateHighlight(_ highlight: HighlightEntry, newSc: Int, newEc: Int, since count: Int) throws {
        let highlight = writes.live(highlight)
        try writes.persist(.move(highlight, newSc, newEc), since: count)
        edit(setId: highlight.setId, ref: highlight.ref) { entries in
            guard let index = entries.firstIndex(where: { $0.key == highlight.key }),
                  highlight.sc != newSc || highlight.ec != newEc else { return }
            var destination = highlight
            destination.sc = newSc
            destination.ec = newEc
            if let key = destination.libraryKey, entries.contains(where: { $0.libraryKey == key }) {
                entries.remove(at: index)
                return
            }
            entries[index].sc = newSc
            entries[index].ec = newEc
        }
    }

    func removeHighlightsForVerse(ref: Int) throws {
        guard let setId = activeSetId else { return }
        try writes.persist(.clear(setId, ref), since: since)
        edit(setId: setId, ref: ref) { $0.removeAll() }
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

    /// Select a color and save preference
    func selectColor(_ color: HighlightColor) {
        writes.selectColor(color)
    }

    /// Select a style and save preference
    func selectStyle(_ style: HighlightStyle) {
        writes.selectStyle(style)
    }

    /// Select active set and save preference. A set of another translation
    /// isn't this reader's to show.
    func selectSet(_ setId: String?) {
        let setId = setId.map(writes.live)
        guard !LampExactID.same(setId, activeSetId),
              setId == nil || availableSets.contains(where: { LampExactID.same($0.id, setId) }) else { return }
        writes.choseSet()
        activeSetId = setId
        showActiveSet()
        writes.remember(setId, in: currentTranslationId)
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

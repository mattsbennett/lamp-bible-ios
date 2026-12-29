import Combine
import Foundation
import LampCore
import LampModuleKit

/// What every reader's highlights share: the one line their saves wait in,
/// the sets made and deleted, the folds a sync reports, and the choices
/// remembered for next time. One for each database.
///
/// What a reader shows is its own (`HighlightManager`). A change made here
/// goes to each of them in the same turn, so a tap draws at once in every
/// window that shows its words.
@MainActor
final class HighlightWrites: ObservableObject {
    static let shared = HighlightWrites(database: .shared)

    let store: HighlightStore
    private let isAppDatabase: Bool
    private let preferences: UserDefaults?
    #if DEBUG
    var beforeLibraryWrite: (() async throws -> Void)?
    var afterMakingSet: (() async throws -> Void)?
    #endif

    // MARK: Choices, the same in every reader

    /// Whether highlights are hidden in the reader
    @Published var highlightsHidden = false {
        didSet {
            preferences?.set(highlightsHidden, forKey: "highlightsHidden")
            guard oldValue && !highlightsHidden else { return }
            for reader in readers where reader.loadFailed {
                Task { await reader.reloadShownChapters() }
            }
        }
    }

    /// The color and style for new highlights
    @Published private(set) var selectedColor: HighlightColor = .yellow
    @Published private(set) var selectedStyle: HighlightStyle = .highlight
    @Published var writeFailure: String?

    /// The set last chosen or made, which a reader opens on where it belongs
    /// to its translation. What a reader shows is not a choice.
    private(set) var rememberedSetId: String?
    /// The set last chosen or made in each translation since the app opened,
    /// for a reader that comes to it. One made for a translation nobody was
    /// reading is only here: `rememberedSetId` stays with the one being read.
    private var chosenSetIds: [LampExactID: String] = [:]
    /// The translation a reader last came to, open still or not.
    private var lastRead: LampExactID?

    // MARK: The line

    private(set) var writeTail: Task<Void, Never>?
    private var provisionalID: Int64 = 0
    /// Changes made here, and those a sync or an import made. A reader's
    /// snapshot from before either is read again.
    private(set) var localGeneration = 0
    private(set) var externalGeneration = 0
    /// What this device had ended at the start or at the last wipe, for what
    /// no reader holds: a mark Search found, which a wipe clears from it.
    private(set) var since: Int
    private var wiped: AnyCancellable?
    private var modulesChanged: AnyCancellable?

    /// Pending syncs, one per highlights module.
    private var syncWorkItems: [LampExactID: DispatchWorkItem] = [:]
    private let syncDebounceInterval: TimeInterval = 2.0  // Wait 2 seconds before syncing

    /// Only the app's own hears of every sync and import. Another hears those
    /// of the `notices` it is given.
    init(
        database: ModuleDatabase, preferences: UserDefaults? = nil, notices: NotificationCenter? = nil,
        beforeRead: @escaping @Sendable () async throws -> Void = {},
        afterRead: @escaping @Sendable () async -> Void = {}
    ) {
        store = HighlightStore(database: database, beforeRead: beforeRead, afterRead: afterRead)
        since = database.personalWrites.count
        isAppDatabase = database.isAppDatabase
        self.preferences = isAppDatabase ? .standard : preferences
        if let preferences = self.preferences {
            _highlightsHidden = Published(initialValue: preferences.bool(forKey: "highlightsHidden"))
            rememberedSetId = preferences.string(forKey: "highlight_active_set_id")
            if let hex = preferences.string(forKey: "highlight_selected_color") {
                _selectedColor = Published(initialValue: HighlightColor(hex: hex))
            }
            if let raw = preferences.object(forKey: "highlight_selected_style") as? Int, let style = HighlightStyle(rawValue: raw) {
                _selectedStyle = Published(initialValue: style)
            }
        }
        wiped = NotificationCenter.default.publisher(for: .personalDataWiped, object: database).sink { [weak self] _ in
            MainActor.assumeIsolated { self?.forget() }
        }
        guard let notices = notices ?? (isAppDatabase ? .default : nil) else { return }
        modulesChanged = notices.publisher(for: .libraryModulesDidChange).sink { [weak self] notice in
            guard LibraryModulesChange.types(in: notice).contains(.highlights) else { return }
            Task { @MainActor in await self?.externalChange() }
        }
    }

    // MARK: Readers

    private struct Member {
        weak var reader: HighlightManager?
    }
    private var members: [Member] = []
    private var readers: [HighlightManager] { members.compactMap(\.reader) }

    func join(_ reader: HighlightManager) {
        members.removeAll { $0.reader == nil }
        members.append(Member(reader: reader))
    }

    /// What each reader is told, whichever of them made the change. It takes
    /// what is of its own passage and leaves the rest.
    enum Change {
        case marks(setId: String, ref: Int, (inout [HighlightEntry]) -> Void)
        case themes(setId: String, (inout [HighlightTheme]) -> Void)
        /// One not known to be `empty` is read before its marks or themes
        /// are answered for.
        case madeSet(HighlightSet, empty: Bool, selecting: Selecting)
        case deletedSet(id: String)
        case folded(from: String, into: String)
        /// A save that waited landed or failed: what's drawn is read again.
        case stale
        /// A wipe.
        case forgotten
    }

    /// Whether a reader shows a set just made for its translation.
    enum Selecting {
        /// Its first mark is going there, and must be seen.
        case always
        /// Unless another was chosen as this one was being made.
        case unlessChanged(from: String?)
        /// It was made for another reader.
        case ifNone
    }

    /// A direct call to each: a tap draws before its turn ends.
    func send(_ change: Change) {
        localGeneration &+= 1
        for reader in readers { reader.receive(change) }
    }

    /// A read begun before a set was chosen is done again.
    func choseSet() {
        localGeneration &+= 1
    }

    /// Sync or an import wrote highlights. Returns once every reader has
    /// read its passage again.
    func externalChange() async {
        externalGeneration &+= 1
        await readAgain()
    }

    private func readAgain() async {
        let readers = readers
        for reader in readers { reader.needsReload = true }
        // One that has moved on since has read its new passage already.
        for reader in readers where reader.needsReload { await reader.reloadShownChapters() }
    }

    private func forget() {
        since = store.database.personalWrites.count
        for item in syncWorkItems.values { item.cancel() }
        syncWorkItems = [:]
        firstSetIDs = [:]
        chosenSetIds = [:]
        retired = [:]
        writeFailure = nil
        remember(nil)
        send(.forgotten)
    }

    /// Says a change was refused, while a wipe is unfinished or before
    /// highlights are set up. One a wipe ended says nothing.
    func report(_ error: Error) {
        guard error as? PersonalWriteEnded == .unfinished || error is ModuleDatabase.KindNotReady else { return }
        writeFailure = error.localizedDescription
    }

    // MARK: - Preferences

    func selectColor(_ color: HighlightColor) {
        selectedColor = color
        preferences?.set(color.hex, forKey: "highlight_selected_color")
    }

    func selectStyle(_ style: HighlightStyle) {
        selectedStyle = style
        preferences?.set(style.rawValue, forKey: "highlight_selected_style")
    }

    /// Only for a set chosen or made, or one a fold, a deletion or a wipe
    /// took. A set shown for want of another isn't a choice.
    func remember(_ setId: String?, in translationId: String? = nil) {
        rememberedSetId = setId
        preferences?.set(setId, forKey: "highlight_active_set_id")
        if let translationId { chosenSetIds[Self.translationKey(translationId)] = setId }
    }

    /// It may have been deleted since.
    func chosenSetId(in translationId: String) -> String? {
        chosenSetIds[Self.translationKey(translationId)]
    }

    func beganReading(_ translationId: String) {
        lastRead = Self.translationKey(translationId)
    }

    // MARK: - Sync

    /// Schedule a debounced sync for a highlight set's module
    private func scheduleSync(setId: String?) {
        guard isAppDatabase, let setId else { return }

        if store.claimed {
            Task { await ModuleSyncManager.shared.scheduleLibraryPass() }
            return
        }
        if let set = loadedSet(setId) {
            debounce(moduleId: set.moduleId)
        } else {
            Task {
                do {
                    if let set = try await store.set(id: setId) { debounce(moduleId: set.moduleId) }
                } catch { print("[HighlightWrites] Could not find module: \(error)") }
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
                print("[HighlightWrites] Synced highlights module: \(moduleId)")
            } catch {
                print("[HighlightWrites] Failed to sync highlights: \(error)")
            }
        }
    }

    // MARK: - Folds

    // A selection, panel or theme sheet can still have an old ID. Only
    // forward this session's reader actions, never sync or set deletions.
    private var retired: [LampExactID: String] = [:]

    func live(_ id: String) -> String {
        retired[LampExactID(id)] ?? id
    }

    func live(_ entry: HighlightEntry) -> HighlightEntry {
        var entry = entry
        entry.setId = live(entry.setId)
        return entry
    }

    // Apply in order: a shared-name survivor can itself join the default.
    // A missed write can follow a fold once reported. Core deliberately
    // keeps no permanent redirect for retired set IDs.
    func applyFolds(_ folds: [LampLibrary.HighlightSetFold], defaults: UserDefaults) async {
        let preference = "highlight_active_set_id"
        for fold in folds {
            retired[LampExactID(fold.into)] = nil
            retired = retired.mapValues { LampExactID.same($0, fold.from) ? fold.into : $0 }
            retired[LampExactID(fold.from)] = fold.into
            if LampExactID.same(defaults.string(forKey: preference), fold.from) {
                defaults.set(fold.into, forKey: preference)
            }
            if LampExactID.same(rememberedSetId, fold.from) { remember(fold.into) }
            for (key, id) in firstSetIDs where LampExactID.same(id, fold.from) {
                firstSetIDs[key] = fold.into
            }
            for (key, id) in chosenSetIds where LampExactID.same(id, fold.from) {
                chosenSetIds[key] = fold.into
            }
            send(.folded(from: fold.from, into: fold.into))
        }
        // An in-flight snapshot can still contain the retired set.
        localGeneration &+= 1
        await externalChange()
    }

    // MARK: - Sets

    /// The making of a translation's first set, and those whose marks wait
    /// for it.
    private struct FirstSet {
        let making: Task<HighlightSet, Error>
        var askers: [HighlightManager]
    }

    // A menu can outlive both the first save and a switch of translation.
    // Two readers' first marks in a translation belong to one set too.
    private var firstSets: [LampExactID: FirstSet] = [:]
    private var firstSetIDs: [LampExactID: String] = [:]

    static func translationKey(_ id: String) -> LampExactID {
        LampExactID(LampTranslationID.original(id))
    }

    /// The sets a reader found for a translation.
    func loaded(_ sets: [HighlightSet], for translationId: String) {
        // An old phone can send back a renamed set in its own right.
        for set in sets { retired[LampExactID(set.id)] = nil }
        let key = Self.translationKey(translationId)
        if !sets.contains(where: { LampExactID.same($0.id, firstSetIDs[key]) }) {
            firstSetIDs[key] = sets.first?.id
        }
    }

    private func loadedSet(_ id: String) -> HighlightSet? {
        for reader in readers {
            if let set = reader.availableSets.first(where: { LampExactID.same($0.id, id) }) { return set }
        }
        return nil
    }

    /// The set a translation's first mark goes to, made if there is none.
    /// Nil when the making it joined was cancelled: the reader asks again.
    func firstSet(for translationId: String, since count: Int, asking reader: HighlightManager) async throws -> String? {
        let key = Self.translationKey(translationId)
        if let first = firstSetIDs[key] { return first }

        // Two marks made while the library loads belong to the same first set.
        let making: Task<HighlightSet, Error>
        let joined = firstSets[key] != nil
        if let pending = firstSets[key] {
            making = pending.making
            firstSets[key]?.askers.append(reader)
        } else {
            making = Task {
                defer { firstSets[key] = nil }
                return try await makeSet(translationId: translationId, forFirstHighlight: true, since: count, asking: reader)
            }
            firstSets[key] = FirstSet(making: making, askers: [reader])
        }
        do {
            return live(try await making.value.id)
        } catch is CancellationError where joined {
            try Task.checkCancellation()
            return nil
        }
    }

    /// A cold library may have to list its files before it can rule out
    /// a dictionary with this ID. Only publish the choice back on main.
    ///
    /// The set is shown by the reader asking, or, made outside any, by every
    /// reader in its translation. With none open there, it is what the next
    /// one shows.
    func makeSet(
        name: String? = nil, description: String? = nil, translationId: String,
        forFirstHighlight: Bool = false, since count: Int, asking reader: HighlightManager? = nil
    ) async throws -> HighlightSet {
        let key = Self.translationKey(translationId)
        let before = readers.map { (reader: $0, set: $0.activeSetId) }
        let chosenBefore = chosenSetIds[key], rememberedBefore = rememberedSetId
        var set = try await store.makeSet(
            name: name, description: description, translationId: translationId, forFirstHighlight: forFirstHighlight,
            since: count
        )
        #if DEBUG
        try await afterMakingSet?()
        #endif
        // Whether the set remembered is one of another translation's, and
        // which. One that can't be read is taken to be.
        var remembersAnothers = false, anothers: LampExactID?
        if let rememberedBefore {
            do {
                let its = try await store.set(id: live(rememberedBefore)).map { Self.translationKey($0.translationId) }
                remembersAnothers = its != nil && its != key
                if remembersAnothers { anothers = its }
            } catch { remembersAnothers = true }
        }
        // The first-set lookup may have returned an existing set just
        // as it folded. Publish the survivor, including its name and path.
        // An existing one can have marks and themes, from a sync no reader
        // has read. A first mark is to replace those it covers.
        var empty = !(forFirstHighlight && store.claimed)
        while !LampExactID.same(set.id, live(set.id)) {
            empty = false
            let id = live(set.id)
            if let loaded = loadedSet(id) {
                set = loaded
            } else if let current = try await store.set(id: id) {
                set = current
            } else if LampExactID.same(id, live(set.id)) {
                throw LampLibraryError.highlightSetNotFound(id)
            }
        }
        // A wipe can take the set between its save and this turn.
        try store.database.personalWrites.check(since: count)
        localGeneration &+= 1
        if forFirstHighlight || firstSetIDs[key] == nil { firstSetIDs[key] = set.id }

        // One remembered from an earlier launch is still the choice in its own
        // translation, once this one is remembered instead.
        if let anothers, chosenSetIds[anothers] == nil { chosenSetIds[anothers] = rememberedBefore.map(live) }

        let askers = firstSets[key]?.askers ?? []
        for member in readers {
            let selecting: Selecting
            if forFirstHighlight, member === reader || askers.contains(where: { $0 === member }) {
                selecting = .always
            } else if reader == nil || reader === member, let was = before.first(where: { $0.reader === member }) {
                selecting = .unlessChanged(from: was.set)
            } else {
                selecting = .ifNone
            }
            member.receive(.madeSet(set, empty: empty, selecting: selecting))
        }
        // Nobody is there to show it. A choice made as it was saved stands.
        // The set remembered gives way to it only if it is of the same
        // translation, or if that was the one last read.
        if !readers.contains(where: { $0.currentTranslationId.map(Self.translationKey) == key }),
           LampExactID.same(chosenSetIds[key], chosenBefore.map(live)) {
            chosenSetIds[key] = set.id
            if lastRead == key || !remembersAnothers, LampExactID.same(rememberedSetId, rememberedBefore.map(live)) {
                remember(set.id)
            }
        }
        if !empty { await readAgain() }

        guard isAppDatabase else { return set }
        Task {
            do {
                try await store.sync(moduleID: set.moduleId, using: .shared)
                print("[HighlightWrites] Synced new highlights module: \(set.moduleId)")
            } catch {
                print("[HighlightWrites] Failed to sync new highlights module: \(error)")
            }
        }
        return set
    }

    func deleteSet(id: String, since count: Int) async throws {
        await writeTail?.value
        let storage = isAppDatabase ? ModuleSyncManager.shared.getStorage() : nil
        let source = await LibrarySyncPass.activeSource(for: storage)
        guard let deletion = try await store.deleteSet(id: id, source: source, since: count) else { return }
        let key = Self.translationKey(deletion.set.translationId)
        if LampExactID.same(firstSetIDs[key], id) { firstSetIDs[key] = nil }
        if LampExactID.same(rememberedSetId, id) { remember(nil) }
        send(.deletedSet(id: id))

        if isAppDatabase, !deletion.moduleIDs.isEmpty { await ModuleSyncManager.shared.scheduleRemoval(at: storage) }

        await readAgain()
    }

    func changeTheme(_ theme: HighlightTheme, removing: Bool = false, since count: Int) {
        var theme = theme
        theme.setId = live(theme.setId)
        do {
            try persist(.theme(theme, removing: removing), since: count)
        } catch {
            print("[HighlightWrites] Could not change theme: \(error)")
            report(error)
            return
        }
        send(.themes(setId: theme.setId) { [theme] entries in
            entries.removeAll { LampExactID.same($0.id, theme.id) }
            if !removing { entries.append(theme) }
            entries.sort { ($0.style, $0.color) < ($1.style, $1.color) }
        })
        guard isAppDatabase, !store.claimed else { return }
        Task { [theme] in
            do {
                if let set = try await store.set(id: theme.setId) {
                    try await store.sync(moduleID: set.moduleId, using: .shared)
                }
            } catch { print("[HighlightWrites] Could not sync theme: \(error)") }
        }
    }

    // MARK: - Saving

    /// A number for a mark drawn before it is saved.
    func nextProvisionalID() -> Int64 {
        provisionalID -= 1
        return provisionalID
    }

    /// A tap draws before this turn ends. A later read waits for all
    /// edits already submitted, even if the reader has since moved.
    ///
    /// A refusal throws before anything is drawn. While a wipe is under way
    /// the edit draws and waits in line for how it ends.
    @discardableResult
    func persist(_ edit: HighlightStore.Edit, since count: Int) throws -> HighlightStore.Written? {
        let door = store.database.personalWrites
        let entry: PersonalWriteDoor.Entry?
        switch door.enter(since: count) {
        case .refused(let why): throw why
        case .wait: entry = nil
        case .enter(let write):
            entry = write
            do {
                if let written = try store.writeHere(edit, in: write) {
                    write.end()
                    if case .theme = edit { return written }
                    scheduleSync(setId: edit.setID)
                    return written
                }
            } catch {
                write.end()
                throw error
            }
        }
        writeTail = Task { [writeTail] in
            defer { entry?.end() }
            await writeTail?.value
            do {
                // One waiting here has nobody inside behind it: they'd have
                // been told to wait too.
                let write = if let entry { entry } else { try await door.entry(since: count) }
                defer { write.end() }
                if entry == nil, try await store.writeHereAfterWaiting(edit, in: write) != nil {
                    scheduleSync(setId: edit.setID)
                    // Drawn without the number it was saved with.
                    send(.stale)
                    return
                }
                // Another fold can land while this edit waits its turn.
                let pending = edit.inSet(live(edit.setID))
                #if DEBUG
                try await beforeLibraryWrite?()
                #endif
                try await writeLibrary(pending, in: write)
                scheduleSync(setId: live(pending.setID))
            } catch PersonalWriteEnded.wiped {
                // What it was drawn on has gone too.
            } catch {
                let message = switch edit {
                case .add: "Couldn’t save the highlight."
                case .remove: "Couldn’t remove the highlight."
                case .move: "Couldn’t move the highlight."
                case .clear: "Couldn’t clear the highlights."
                case .theme: "Couldn’t change the theme."
                }
                writeFailure = "\(message) \(error.localizedDescription)"
                // A reload waits for the tail, so each reader's runs outside this task.
                send(.stale)
            }
        }
        return nil
    }

    // The fold can commit after the FIFO chose a set. Only retry
    // a definite miss, and only once, against a reported survivor.
    private func writeLibrary(_ pending: HighlightStore.Edit, in write: PersonalWriteDoor.Entry) async throws {
        do {
            let result = try await store.writeLibrary(pending, in: write)
            guard result.missedRemoval else { return }
        } catch LampLibraryError.highlightSetNotFound(let id) {
            guard case .add = pending, !LampExactID.same(id, live(id)) else {
                throw LampLibraryError.highlightSetNotFound(id)
            }
        }
        let survivor = live(pending.setID)
        if !LampExactID.same(survivor, pending.setID) {
            try await store.writeLibrary(pending.inSet(survivor), in: write)
        }
    }

    func removeSearchHit(_ found: HighlightEntry, setId: String) async throws -> Bool {
        guard LampExactID.same(found.setId, setId) else { return false }
        let count = since, door = store.database.personalWrites
        // Through the door before joining the line, as `persist` goes. Held at
        // the door from a place in line, it would hold up an edit behind it
        // that is inside, which the wipe is waiting for.
        let entry: PersonalWriteDoor.Entry?
        switch door.enter(since: count) {
        case .refused(let why): throw why
        case .wait: entry = nil
        case .enter(let write): entry = write
        }
        let removal = Task { [writeTail] in
            defer { entry?.end() }
            await writeTail?.value
            let write = if let entry { entry } else { try await door.entry(since: count) }
            defer { write.end() }
            // Search can see a returned set before a reader loads it.
            if retired[LampExactID(found.setId)] != nil, try await store.set(id: found.setId) != nil {
                retired[LampExactID(found.setId)] = nil
            }
            var hit = live(found)
            #if DEBUG
            try await beforeLibraryWrite?()
            #endif
            if try await !store.removeSearchHit(hit, in: write) {
                let retry = live(hit)
                guard !LampExactID.same(retry.setId, hit.setId),
                      try await store.removeSearchHit(retry, in: write) else { return false }
                hit = retry
            }
            send(.marks(setId: hit.setId, ref: hit.ref) { [hit] entries in
                if let index = entries.firstIndex(where: { $0.key == hit.key }) { entries.remove(at: index) }
            })
            scheduleSync(setId: hit.setId)
            return true
        }
        writeTail = Task { _ = await removal.result }
        return try await removal.value
    }
}

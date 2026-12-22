import Combine
import LampCore
import LampModuleKit
import SwiftUI

/// One scene's path above the selected tab. The reader's opening arguments stay fixed
/// as it scrolls, so updating the Back menu never recreates the reader.
@MainActor @Observable
final class AppNavigator {
    struct Passage: Hashable {
        var verseID: Int?
        var translationID: LampExactID?
        var notesModule: LampExactID?
        var planMode = false
        var planID: LampExactID?
        // A second link to the same verse must reopen it after scrolling.
        private let opening = UUID()
    }

    /// The editor starts from a complete copy. Comparing routes never
    /// compares its text, attachments or metadata.
    struct Writing: Hashable {
        let linked: LinkedWriting
        private let opening = UUID()

        static func == (lhs: Self, rhs: Self) -> Bool { lhs.opening == rhs.opening }
        func hash(into hasher: inout Hasher) { hasher.combine(opening) }
    }

    enum Tab { case today, settings }
    enum SettingsPage: Hashable { case modules, translations }

    enum Screen: Hashable {
        case settingsPage(SettingsPage)
        case book(LampExactID, section: LampExactID? = nil, place: BookPlaceLink? = nil)
        indirect case writing(Writing)
        case passage(Passage)
        case dictionaries
        case dictionaryEntry(DictionaryArticlePlace, selection: DictionaryEntrySelection? = nil)
        case search, bibles, commentaries, books, writings, decks, plans, quizzes, notesAndHighlights, chats
        case modules(ModuleManagerView.Action?)
    }

    /// Decks take over the screen for playback. Links can arrive over them.
    enum Cover: Identifiable {
        case deck(PresentationDeckEntry)

        var id: String {
            switch self {
            case .deck(let entry): ContinueTarget.deck(entry).id
            }
        }
    }

    var currentPlace: LampLibraryPlace? {
        switch path.last {
        case .passage: .reader
        case .dictionaries, .dictionaryEntry: .dictionaries
        case .bibles: .bibles
        case .commentaries: .commentaries
        case .books, .book: .books
        case .writings, .writing: .writing
        case .decks: .decks
        case .plans: .plans
        case .quizzes: .quizzes
        case .notesAndHighlights: .notesAndHighlights
        case .chats: .chats
        case .modules: .modules
        case .search: .search
        case .settingsPage: nil
        case nil:
            if selectedTab == .today { .today }
            else if settingsPage == .modules { .modules }
            else { nil }
        }
    }

    enum Item {
        case writing(LinkedWriting)
        case article(DictionaryArticlePlace)
        case commentary(CommentaryLinkPage)
        case readerChat(DeepLinkManager.PendingReaderChat)
        case importedDecks
    }

    struct Presentation: Identifiable {
        let id = UUID()
        let host: UUID?
        let item: Item
        let onClose: () -> Void
    }

    enum BackStep: Hashable {
        case today, settings
        case passage(String)

        // A change of chapter updates the menu label without replacing its step.
        private var tab: Tab? {
            switch self {
            case .today: .today
            case .settings: .settings
            case .passage: nil
            }
        }

        static func == (lhs: Self, rhs: Self) -> Bool { lhs.tab == rhs.tab }
        func hash(into hasher: inout Hasher) { hasher.combine(tab) }

        var displayName: String {
            switch self {
            case .today: "Today"
            case .settings: "Settings"
            case .passage(let name): name
            }
        }
    }

    private let aiEnabled: @MainActor () -> Bool

    init(aiEnabled: @escaping @MainActor () -> Bool = { AIFeatures.shared.isEnabled }) {
        self.aiEnabled = aiEnabled
        wiped = NotificationCenter.default.publisher(for: .personalDataWiped).sink { [weak self] _ in
            MainActor.assumeIsolated { self?.closeWritings() }
        }
    }

    @ObservationIgnored private var wiped: AnyCancellable?

    /// A wipe took every writing. Those open close with no question; what's
    /// open over or under them stays, Settings among it.
    private func closeWritings() {
        writingLoad?.cancel()
        path.removeAll { if case .writing = $0 { true } else { false } }
        for sheet in sheets {
            guard case .writing = sheet.item else { continue }
            sheets.removeAll { $0.id == sheet.id }
            sheet.onClose()
        }
    }

    func redirectDisabledChats() {
        if path.last == .chats && !aiEnabled() { path.removeLast() }
    }

    var pendingBible: PhoneBibles.Choice?
    private(set) var path: [Screen] = [] {
        didSet {
            if oldValue.first != path.first { pendingBible = nil }
            if !path.isEmpty { settingsModuleSelectionID = nil }
        }
    }
    private(set) var cover: Cover? {
        didSet { if cover != nil { settingsModuleSelectionID = nil } }
    }
    // A book or deck can itself open from a linked sheet. Leave that sheet
    // mounted underneath it. Each presenter owns at most one sheet.
    final class CoverHost {
        let id = UUID()
        weak var navigator: AppNavigator?

        deinit {
            Task { @MainActor [weak navigator, id] in navigator?.coverRemoved(id) }
        }
    }

    private struct CoverRegistration {
        let id: UUID
        weak var host: CoverHost?
        var visible = true
    }

    private var coverHosts: [CoverRegistration] = []
    private var sheets: [Presentation] = []
    var presented: Presentation? { sheets.last }

    // An outside link can arrive while the Library is up. Wait for the
    // sheet to close before presenting the item or handling a queued import.
    private enum LibraryState { case closed, requested, dismissOnAppearance, showing, closing }
    private var libraryState = LibraryState.closed
    private(set) var libraryPresenter = UUID()
    var libraryIsUp: Bool { libraryState != .closed }
    var showingLibrary: Bool {
        get { libraryState == .requested || libraryState == .dismissOnAppearance || libraryState == .showing }
        set {
            switch (libraryState, newValue) {
            case (.closed, true):
                settingsModuleSelectionID = nil
                libraryState = .requested
            // Keep the request alive until onAppear. Retracting it early
            // can cancel presentation without ever sending onDismiss.
            case (.requested, false): libraryState = .dismissOnAppearance
            case (.showing, false): libraryState = .closing
            default: break
            }
        }
    }

    func libraryTapped() {
        switch libraryState {
        case .closed: showingLibrary = true
        case .requested, .dismissOnAppearance: resetPendingLibrary()
        case .showing, .closing: break
        }
    }

    /// A tap on the uncovered page can release a request SwiftUI refused.
    /// Retire its presenter so late callbacks cannot close a later sheet.
    func resetPendingLibrary() {
        guard libraryState == .requested || libraryState == .dismissOnAppearance else { return }
        libraryState = .closed
        libraryPresenter = UUID()
    }

    func libraryBinding(for presenter: UUID) -> Binding<Bool> {
        Binding(
            get: { self.libraryPresenter == presenter && self.showingLibrary },
            set: { if self.libraryPresenter == presenter { self.showingLibrary = $0 } }
        )
    }

    func libraryDidAppear() {
        if libraryState == .requested { libraryState = .showing }
        if libraryState == .dismissOnAppearance { libraryState = .closing }
    }

    func libraryDidDismiss() {
        libraryState = .closed
    }

    private var writingLoad: Task<Void, Never>?
    private var chapterName = "Reader"

    private(set) var selectedTab = Tab.today
    private(set) var settingsPage: SettingsPage? {
        didSet { if settingsPage != .modules { settingsModuleSelectionID = nil } }
    }

    /// Settings retains its page under other screens, but selection belongs
    /// only to the visible Module Manager. Its toolbar takes the bar's place.
    private(set) var settingsModuleSelectionID: UUID?
    var planBarVisible: Bool { path.isEmpty && settingsModuleSelectionID == nil }

    func beginSettingsModuleSelection(_ id: UUID) {
        // A menu action can arrive after a link has taken us elsewhere.
        guard selectedTab == .settings, settingsPage == .modules, path.isEmpty,
              cover == nil, presented == nil, !libraryIsUp else { return }
        settingsModuleSelectionID = id
    }

    func endSettingsModuleSelection(_ id: UUID) {
        if settingsModuleSelectionID == id { settingsModuleSelectionID = nil }
    }

    func select(_ tab: Tab) {
        settingsModuleSelectionID = nil
        showingLibrary = false
        writingLoad?.cancel()
        closeSheets()
        cover = nil
        path.removeAll()
        if tab == .settings && selectedTab == .settings { settingsPage = nil }
        selectedTab = tab
    }

    /// Each stack retains its own root. The Settings page stays below the
    /// shared path even when a passage replaces everything on that path.
    func stack(for tab: Tab) -> Binding<[Screen]> {
        Binding {
            let base = tab == .settings ? self.settingsPage.map { [Screen.settingsPage($0)] } ?? [] : []
            return self.selectedTab == tab ? base + self.path : base
        } set: { screens in
            guard tab == self.selectedTab else { return }
            if tab == .settings, case .settingsPage(let page) = screens.first {
                self.settingsPage = page
                self.stack = Array(screens.dropFirst())
            } else {
                if tab == .settings { self.settingsPage = nil }
                self.stack = screens
            }
        }
    }

    /// SwiftUI writes the path for value links, swipe-back and dismiss().
    var stack: [Screen] {
        get { path }
        set {
            guard newValue != path else { return }
            if path.starts(with: newValue) {
                writingLoad?.cancel()
                path = newValue
            } else if let screen = newValue.last {
                open(screen)
            }
        }
    }

    func open(_ screen: Screen) {
        showingLibrary = false
        writingLoad?.cancel()
        closeSheets()
        cover = nil
        if screen == .chats && !aiEnabled() {
            redirectDisabledChats()
            return
        }
        if case .writing(let next) = screen, case .writing(let current) = path.last,
           LampExactID(next.linked.id) == LampExactID(current.linked.id) {
            return
        }
        if case .passage(let passage) = screen {
            path = [screen]
            chapterName = "Reader"
            if let verse = passage.verseID { updatePassage(at: verse) }
        } else {
            removeItem()
            if screen == .modules(nil), currentPlace == .modules { return }
            path.append(screen)
        }
    }

    func openWriting(id: String, opensAssistant: Bool = false) {
        openWriting { await LinkedWriting.load(id: id, opensAssistant: opensAssistant) }
    }

    @discardableResult
    func openWriting(asScreen: Bool = false, load: @escaping @MainActor () async -> LinkedWriting?) -> Task<Void, Never> {
        writingLoad?.cancel()
        let task = Task { [weak self] in
            guard let linked = await load(), !Task.isCancelled else { return }
            if asScreen {
                self?.open(.writing(Writing(linked: linked)))
            } else {
                self?.present(.writing(linked))
            }
        }
        writingLoad = task
        return task
    }

    func openCover(_ target: Cover) {
        showingLibrary = false
        writingLoad?.cancel()
        closeSheets()
        cover = target
    }

    var visibleCover: Cover? {
        get { libraryIsUp ? nil : cover }
        set { cover = newValue }
    }

    func coverAppeared(_ host: CoverHost) {
        host.navigator = self
        coverHosts.removeAll { $0.id == host.id }
        coverHosts.append(CoverRegistration(id: host.id, host: host))
    }

    func coverDisappeared(_ id: UUID) {
        if let index = coverHosts.firstIndex(where: { $0.id == id }) {
            coverHosts[index].visible = false
        }
    }

    /// A compact-height sheet can hide its host. Only release the sheet
    /// when SwiftUI actually discards the host's state.
    func coverRemoved(_ id: UUID) {
        coverHosts.removeAll { $0.id == id }
        if let index = sheets.firstIndex(where: { $0.host == id }) {
            sheets.remove(at: index).onClose()
        }
    }

    /// The scene hosts links when no full-screen reader is in front.
    func sheet(on host: UUID? = nil) -> Presentation? {
        libraryIsUp ? nil : sheets.last { $0.host == host }
    }

    /// The outgoing sheet can finish dismissing after a new link arrives.
    func isPresented(_ id: UUID) -> Binding<Bool> {
        Binding(
            get: { !self.libraryIsUp && self.sheets.contains { $0.id == id } },
            set: { if !$0, self.presented?.id == id { self.closeSheet() } }
        )
    }

    func present(_ item: Item, onClose: @escaping () -> Void = {}) {
        settingsModuleSelectionID = nil
        showingLibrary = false
        writingLoad?.cancel()
        // A host's weak reference goes nil before its deinit task can run.
        // Retire that generation now, including any compact-height sheet
        // that would otherwise route the new link back to its dead host.
        for registration in coverHosts where registration.host == nil {
            coverRemoved(registration.id)
        }
        let host = coverHosts.last(where: { $0.visible })?.id ?? presented?.host
        if let current = presented, current.host == host { closeSheet() }
        sheets.append(Presentation(host: host, item: item, onClose: onClose))
    }

    private func closeSheet() {
        sheets.popLast()?.onClose()
    }

    private func closeSheets() {
        while !sheets.isEmpty { closeSheet() }
    }

    private func removeItem() {
        if case .passage = path.last { return }
        if !path.isEmpty { path.removeLast() }
    }

    func updatePassage(at verse: Int) {
        let place = LampBibleReferenceFormatter.components(of: verse)
        let name = "\(LampBibleReferenceFormatter.bookName(place.book)) \(place.chapter)"
        if name != chapterName { chapterName = name }
    }

    /// Nearest first, excluding the current screen.
    var backList: [BackStep] {
        let hasPresentation = presented != nil || cover != nil
        guard !path.isEmpty || hasPresentation else { return [] }
        let root: BackStep = selectedTab == .today ? .today : .settings
        if case .passage = path.first, path.count == 2 || hasPresentation {
            return [.passage(chapterName), root]
        }
        return [root]
    }

    func pop() {
        writingLoad?.cancel()
        if presented != nil { closeSheet() }
        else if cover != nil { cover = nil }
        else if !path.isEmpty { path.removeLast() }
    }

    func pop(to step: BackStep) {
        writingLoad?.cancel()
        guard backList.contains(step) else { return }
        closeSheets()
        cover = nil
        if case .passage = step { removeItem() }
        else { path.removeAll() }
    }
}

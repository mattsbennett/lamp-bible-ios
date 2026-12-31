import Combine
import LampCore
import LampModuleKit
import SwiftUI

/// One scene's path above the selected tab. The reader's opening arguments stay fixed
/// as it scrolls, so updating the Back menu never recreates the reader.
///
/// A request for a page takes every page and sheet in its way with it, whoever
/// asks, but waits while a form holds something unsaved. A writing asked for
/// by a link closes only what has said it may. The person's own Back, Close
/// and tabs ask nothing. So, for a page:
/// - What is chosen in a sheet goes with it, unless the sheet says it's unsaved.
/// - It opens beneath a sheet shown by a tab, or by a page that stays, and is
///   seen once that closes.
///
/// A link waiting for a writing finds nothing, and ends, once the writing is
/// recovered under another id.
///
/// `openCover`, and a linked sheet that takes another's place, close this
/// navigator's own sheets without asking. A commentary, article or preview
/// closes itself before it asks for its page, and a pin is in the study pane
/// before the reader is asked for, so both stand though that has to wait.
@MainActor @Observable
final class AppNavigator {
    struct Passage: Hashable {
        var verseID: Int?
        var translationID: LampExactID?
        var notesModule: LampExactID?
        var planMode = false
        var planID: LampExactID?
        var readingID: LampExactID?
        /// The day whose readings it is one of; nil for the one Today shows.
        var day: Date?
        // A second link to the same verse must reopen it after scrolling.
        private let opening = UUID()

        var reading: PlanReadingLink? {
            planID.map { PlanReadingLink(planID: $0.string, readingID: readingID?.string) }
        }
    }

    /// Tells an open writing's view to come forward, from under whatever it
    /// presents itself; or, once it is up with nothing over it, to ask its
    /// assistant.
    struct Return: Equatable {
        let writing: OpenWriting
        let asksAssistant: Bool
        /// Which of the assistant's chats, where it was chosen in a list.
        var chosen = AgentRemoteChosenChat()
        private let request = UUID()
    }

    /// The editor starts from a complete copy. Comparing routes never
    /// compares its text, attachments or metadata.
    struct Writing: Hashable {
        let linked: LinkedWriting
        private let opening = UUID()

        static func == (lhs: Self, rhs: Self) -> Bool { lhs.opening == rhs.opening }
        func hash(into hasher: inout Hasher) { hasher.combine(opening) }
    }

    /// A writing by its exact id and its module: two modules can hold one id.
    struct OpenWriting: Hashable {
        let id: LampExactID
        let module: LampExactID

        init(id: String, module: String) {
            self.id = LampExactID(id)
            self.module = LampExactID(module)
        }
    }

    /// An open writing's editor. A recovery can save the writing under
    /// another id, while its view is covered too, so where it is now is
    /// asked for each time.
    struct Editor {
        let opened: OpenWriting
        let current: @MainActor () -> OpenWriting
        /// Where its assistant's sheet is, while that is up.
        var assistant = Mark()
    }

    enum Tab { case today, library, settings }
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

        var place: LampLibraryPlace? {
            switch self {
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
            }
        }

        var writing: OpenWriting? {
            if case .writing(let writing) = self { writing.linked.open } else { nil }
        }

        /// One thing out of its place's list.
        var isItem: Bool {
            switch self {
            case .book, .writing, .dictionaryEntry: true
            default: false
            }
        }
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
        if let screen = path.last { return screen.place }
        return selectedTab == .today ? .today : nil
    }

    enum Item {
        case writing(LinkedWriting)
        case article(DictionaryArticlePlace)
        case commentary(CommentaryLinkPage)
        case readerChat(DeepLinkManager.PendingReaderChat)
        case importedDecks

        /// The writing it was opened with.
        var writing: OpenWriting? {
            if case .writing(let linked) = self { linked.open } else { nil }
        }

        fileprivate func isSame(as other: Item) -> Bool {
            switch (self, other) {
            case (.article(let one), .article(let other)): one == other
            case (.commentary(let one), .commentary(let other)): one.opensSame(as: other)
            case (.readerChat(let one), .readerChat(let other)): one == other
            default: false
            }
        }
    }

    struct Presentation: Identifiable {
        let id = UUID()
        let host: UUID?
        let item: Item
        /// Where its content is on screen.
        let mark = Mark()
        fileprivate let request: Request
    }

    /// What was asked for, until it closes.
    fileprivate struct Request {
        enum Wanted {
            case item(Item)
            /// As a page of the path, or in a sheet over what is in front.
            case writing(asScreen: Bool, load: @MainActor () async -> LinkedWriting?)
            /// A page that takes the place of what is open, or nil for the
            /// reader as it is, with what is over it gone.
            case page(Screen?)
        }

        let id = UUID()
        let wanted: Wanted
        /// What was in front. Nil where it came from outside Lamp.
        var origin: Origin?
    }

    /// A request that waits. One that can't open yet is read again once it
    /// can. One whose writing is open here waits for that to be up with
    /// nothing over it, when its view is told to ask its assistant.
    private struct Held {
        let request: Request
        var writing: OpenWriting?
        var opensAssistant = false
        var chosen = AgentRemoteChosenChat()
        /// Whether the writing is open here, and its assistant is waited for.
        var isOpen = false
        /// The looks running that found something over it, and nothing sliding.
        var covered = 0
    }

    /// A step is the number of pages it leaves above the tab. A change of
    /// chapter updates the menu label without replacing its step.
    struct BackStep: Hashable {
        let depth: Int
        let displayName: String

        static func == (lhs: Self, rhs: Self) -> Bool { lhs.depth == rhs.depth }
        func hash(into hasher: inout Hasher) { hasher.combine(depth) }
    }

    let aiEnabled: @MainActor () -> Bool

    init(aiEnabled: @escaping @MainActor () -> Bool = { AIFeatures.shared.isEnabled }) {
        self.aiEnabled = aiEnabled
        wiped = NotificationCenter.default.publisher(for: .personalDataWiped).sink { [weak self] _ in
            MainActor.assumeIsolated { self?.closeWritings() }
        }
    }

    @ObservationIgnored private var wiped: AnyCancellable?

    /// A wipe took every writing. Those open close with no question, and one
    /// on its way doesn't open; what's open over or under them stays, Settings
    /// among it.
    private func closeWritings() {
        writingLoad?.cancel()
        // The other window may yet fail to come forward, with a writing read
        // before the wipe to open here.
        linkElsewhere = nil
        returned = nil
        if case .writing = held?.request.wanted { held = nil }
        path.removeAll { if case .writing = $0 { true } else { false } }
        sheets.removeAll { $0.item.writing != nil }
        redirectDisabledChats()
    }

    /// Chats can be under a writing opened from it as AI features are turned
    /// off, so each way back asks too.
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
    var cover: Cover? {
        didSet { if cover != nil { settingsModuleSelectionID = nil } }
    }
    /// Where a view is among what a navigator shows: the page of its path,
    /// the cover and the linked sheet the view is in, each where there is one.
    struct Position {
        private(set) weak var navigator: AppNavigator?
        var page: Screen?
        var cover: Cover.ID?
        var sheet: UUID?

        init(_ navigator: AppNavigator?) { self.navigator = navigator }

        fileprivate func isSame(as other: Self) -> Bool {
            navigator === other.navigator && page == other.page && cover == other.cover && sheet == other.sheet
        }
    }

    /// Where a view is on screen, for UIKit to be asked about.
    class Mark {
        weak var view: UIView?
        /// Whether it has been seen on a level, and the looks since that
        /// it was missing from them.
        fileprivate var hasArrived = false
        fileprivate var misses = 0

        /// Whether a cover or sheet it is in has begun to close, which only
        /// its own view may know of.
        @MainActor fileprivate var isLeaving: Bool {
            sequence(first: view as UIResponder?, next: { $0?.next }).contains {
                ($0 as? UIViewController)?.isBeingDismissed == true
            }
        }

        /// What it's on: a window's root, or a sheet or cover over it. Nil
        /// for a page of a stack that another page covers.
        @MainActor fileprivate var level: UIViewController? {
            guard let view else { return nil }
            var level = sequence(first: view as UIResponder, next: { $0.next }).lazy.compactMap { $0 as? UIViewController }.first
            while let parent = level?.parent { level = parent }
            return level.flatMap { view.isDescendant(of: $0.view) ? $0 : nil }
        }
    }

    /// What UIKit shows in a window: its root, then each sheet, cover, alert,
    /// menu or popover over the one before, each by the marks on it.
    struct Seen {
        var levels: [[Mark]]
        /// Whether one is sliding in or out.
        var isMoving = false
        /// Whether a sheet hides what it opens over, as on an iPhone held
        /// sideways. A hidden view appears again after, and may start afresh.
        var sheetsHide = false
        /// Whether an alert or a confirmation is in front, or one is up in a
        /// window of its own. It says itself what it waits for.
        var isAsking = false

        init(levels: [[Mark]], isMoving: Bool = false, sheetsHide: Bool = false, isAsking: Bool = false) {
            self.levels = levels
            self.isMoving = isMoving
            self.sheetsHide = sheetsHide
            self.isAsking = isAsking
        }

        fileprivate func level(of mark: Mark) -> Int? {
            levels.firstIndex { $0.contains { $0 === mark } }
        }

        /// From the level `root` is on up; nil while that isn't in a window.
        @MainActor
        init?(from root: Mark?, marks: [Mark]) {
            guard var top = root?.level, top.viewIfLoaded?.window != nil || top.presentedViewController != nil else { return nil }
            var controllers = [top]
            /// A search field in use is presented by its own page, and what
            /// opens over it by the field.
            func presented(by controller: UIViewController) -> UIViewController? {
                controller.presentedViewController ?? controller.children.lazy.compactMap(presented).first
            }
            while let next = presented(by: top) {
                if !(next is UISearchController) { controllers.append(next) }
                top = next
            }
            let placed = marks.map { ($0, $0.level) }
            levels = controllers.map { controller in placed.filter { $0.1 === controller }.map(\.0) }
            isMoving = controllers.contains { $0.isBeingPresented || $0.isBeingDismissed }
            sheetsHide = top.traitCollection.verticalSizeClass == .compact
            isAsking = top is UIAlertController || TopAlert.isUp
        }
    }

    // A book or deck can itself open from a linked sheet. Leave that sheet
    // mounted underneath it. Each presenter owns at most one sheet.
    final class CoverHost: Mark {
        let id = UUID()
        weak var navigator: AppNavigator?
        /// Its view's editor, where it is a writing's.
        var editor: Editor?
        /// Whether what it's on survives being hidden, and may be closed for
        /// a link while nothing in it is unsaved.
        var isChecked = true
        var position = Position(nil)

        deinit {
            Task { @MainActor [weak navigator, id] in navigator?.coverRemoved(id) }
        }
    }

    private struct CoverRegistration {
        let id: UUID
        weak var host: CoverHost?
    }

    /// Every navigator's hosts.
    private static var hosts: [CoverRegistration] = []
    private var coverHosts: [CoverRegistration] = []
    private(set) var sheets: [Presentation] = []
    var presented: Presentation? { sheets.last }

    private(set) var returned: Return?

    /// A form, for as long as its view is kept, or whatever else holds what
    /// was typed in it.
    final class Form: Mark {
        /// Saves at once what is due to be saved later, for a link that waits.
        var save: (@MainActor () -> Void)?
    }

    private struct UnsavedForm {
        weak var form: Form?
        let position: Position
        /// Whether what it holds is being saved. Only the notice of a wait
        /// asks.
        let isSaving: Bool
    }

    @ObservationIgnored private var unsavedForms: [UnsavedForm] = []

    /// A form at `position` holds something that closing it would lose, or
    /// no longer does.
    func note(_ form: Form, isUnsaved: Bool, isSaving: Bool = false, at position: Position) {
        unsavedForms.removeAll { $0.form == nil || !isUnsaved && $0.form === form }
        guard isUnsaved else { return }
        let unsaved = UnsavedForm(form: form, position: position, isSaving: isSaving)
        if let index = unsavedForms.firstIndex(where: { $0.form === form }) {
            unsavedForms[index] = unsaved
        } else {
            unsavedForms.append(unsaved)
        }
    }

    /// Asks the system for a window. It answers at once where it can't, and
    /// calls `failed` where that is only known later.
    typealias BringForward = (_ failed: @escaping @MainActor () -> Void) -> Bool

    /// The scene a navigator's window is in.
    struct Window {
        let scene: String
        let isInFront: @MainActor () -> Bool
        let bringForward: BringForward
    }

    /// The windows' navigators. A window brings its own forward.
    private static let windows = NSHashTable<AppNavigator>.weakObjects()
    @ObservationIgnored private var window: Window?
    /// When the window was last the one in use, by count.
    private static var uses = 0
    @ObservationIgnored private var lastUse = 0

    /// Nil for a reader's own, in a full-screen book.
    var scene: String? { window?.scene }

    func belongs(to window: Window) {
        self.window = window
        Self.windows.add(self)
    }

    func windowIsInUse() {
        Self.uses += 1
        lastUse = Self.uses
    }

    /// Whether a link from outside is this window's to open: one that came to
    /// its scene, or, where none is named or that one has gone, the window
    /// used last of those in front.
    func claims(linkTo scene: String?) -> Bool {
        let windows = Self.windows.allObjects
        if let scene {
            if windows.contains(where: { $0.window?.scene == scene }) { return window?.scene == scene }
            // Its window may only be on its way.
            guard !UIApplication.shared.connectedScenes.contains(where: { $0.session.persistentIdentifier == scene }) else { return false }
        }
        return windows.filter { $0.window?.isInFront() == true }.max { $0.lastUse < $1.lastUse } === self
    }

    /// What was in front as a writing was asked for. The request ends when
    /// that is dismissed.
    fileprivate struct Origin {
        weak var host: CoverHost?
        let isHosted: Bool
        var sheet: UUID?
        let cover: Cover.ID?
    }

    /// A sheet already closing, or not up yet, isn't where a request comes
    /// from. Nor is one that isn't checked: a request can wait for it to close.
    private var front: Origin {
        let top = look()?.levels.last ?? []
        let host = host(on: top).flatMap { $0.isChecked ? $0 : nil }
        let sheet = presented.flatMap { $0.mark.hasArrived && !$0.mark.isLeaving ? $0.id : nil }
        return Origin(host: host, isHosted: host != nil, sheet: sheet, cover: cover?.id)
    }

    private func isDismissed(_ origin: Origin?) -> Bool {
        guard let origin else { return false }
        if origin.isHosted, origin.host.map(isClosing) ?? true { return true }
        if let sheet = origin.sheet, !sheets.contains(where: { $0.id == sheet }) { return true }
        return origin.cover != nil && origin.cover != cover?.id
    }

    // MARK: - What is in front

    /// The window's root, or the sheet a full-screen book's reader shows.
    @ObservationIgnored private weak var root: Mark?
    /// The navigator that shows the book this one is in.
    @ObservationIgnored private weak var outer: AppNavigator?
    /// Asks UIKit for the levels in front, by the marks given.
    @ObservationIgnored lazy var seen: @MainActor ([Mark]) -> Seen? = { [weak self] in Seen(from: self?.root, marks: $0) }
    /// Between one look and the next.
    @ObservationIgnored var pause: @MainActor () async -> Void = { try? await Task.sleep(for: .milliseconds(250)) }
    @ObservationIgnored private var looking: Task<Void, Never>?
    @ObservationIgnored private var held: Held?
    /// Tells the person that what they asked for waits for them, and hears
    /// whether it is still to open.
    @ObservationIgnored var tell: @MainActor (_ answered: @escaping @MainActor (_ opens: Bool) -> Void) -> Void = { answered in
        TopAlert(title: "Not Opened Yet", message: "It opens when you save or close what’s in front.", buttons: [
            ("OK", .cancel, { answered(true) }), ("Don’t Open", .default, { answered(false) }),
        ]).show()
    }
    /// The last request told of, which can be held more than once.
    @ObservationIgnored private var told: UUID?
    /// Whether that is still to be answered. Nothing held opens behind it, and
    /// its answer is for whatever is held by then.
    @ObservationIgnored private var isTelling = false

    func isRoot(on mark: Mark, in outer: AppNavigator? = nil) {
        root = mark
        self.outer = outer
    }

    func look() -> Seen? {
        let hosts = Self.hosts.compactMap(\.host)
        let seen = seen(hosts + hosts.compactMap { $0.editor?.assistant } + sheets.map(\.mark) + unsavedForms.compactMap(\.form))
        for sheet in sheets where seen?.level(of: sheet.mark) != nil { sheet.mark.hasArrived = true }
        return seen
    }

    /// Where a link opens over a level: from a view on it that says it's
    /// checked, else from the level's own host. None while one there is
    /// closing, which another beside it may not know of.
    private func host(on level: [Mark]) -> CoverHost? {
        let hosts = coverHosts.compactMap(\.host).filter { host in level.contains { $0 === host } }
        guard !hosts.contains(where: isClosing) else { return nil }
        return hosts.last(where: \.isChecked) ?? hosts.last
    }

    private func isOwn(_ mark: Mark) -> Bool { sheets.contains { $0.mark === mark } }

    /// By its word to this navigator, or to one whose book this one is in. A
    /// book's reader knows nothing of the sheet the book shows it in.
    private func isChecked(_ mark: Mark) -> Bool {
        guard let host = mark as? CoverHost, host.isChecked, let asked = host.navigator else { return false }
        return sequence(first: self, next: \.outer).contains { $0 === asked }
    }

    /// Whether a level may be closed for a link.
    private func mayClose(_ level: [Mark]) -> Bool { level.contains { isOwn($0) || isChecked($0) } }

    /// Whether a level goes with this navigator's sheets, its cover and every
    /// page but `pages`, for a writing opened as a page. What a view shows over
    /// a page that stays, or over a tab, stays too, and would cover it.
    private func goes(_ level: [Mark], keeping pages: [Screen]) -> Bool {
        level.contains { mark in
            if isOwn(mark) { return true }
            guard isChecked(mark), let position = (mark as? CoverHost)?.position else { return false }
            // With no page kept, a book's reader shows its own sheet in place of this one, or none.
            guard position.navigator === self else { return pages.isEmpty }
            return position.sheet != nil || position.cover != nil || position.page.map { path.contains($0) && !pages.contains($0) } == true
        }
    }

    /// Looks again while a request is held, or a sheet asked for isn't up,
    /// and the window is in front. `ContentView` asks as it comes back.
    func keepLooking() {
        guard looking == nil, isWaiting, isInFront else { return }
        looking = Task { [weak self] in
            while let pause = self?.pause {
                await pause()
                guard let self, isInFront, settle() else { break }
            }
            self?.looking = nil
        }
    }

    var isInFront: Bool { window?.isInFront() ?? true }

    /// A writing open here whose assistant is waited for. Nothing is closed
    /// for it. It ends where the writing has closed or this navigator shows
    /// something over it, and at the second look running that finds something
    /// else still over it: what going back closed has begun to slide by then,
    /// so that is the person's.
    private func followOpen(_ writing: OpenWriting) {
        guard let place = place(of: writing), isLast(place) else { held = nil; return }
        switch levels(over: place) {
        case nil: held?.covered = 0
        case 0?:
            returned = Return(writing: writing, asksAssistant: true, chosen: held?.chosen ?? .init())
            held = nil
        default:
            held?.covered += 1
            if held?.covered == 2 { held = nil }
        }
    }

    /// How many levels are over a writing's view. Nil while that can't be
    /// told: its view isn't up, a sheet listed isn't, or something slides.
    private func levels(over place: Place) -> Int? {
        guard let seen = look(), !isChanging(seen), let host = place.host, let level = seen.level(of: host) else { return nil }
        return seen.levels.count - 1 - level
    }

    /// Whether a writing's view may show a sheet of its own now: it is open
    /// here and up, with nothing over it and nothing sliding. One asked for
    /// otherwise can be refused, or take the place of what is in front.
    func isUncovered(_ writing: OpenWriting) -> Bool {
        guard let place = place(of: writing), isLast(place) else { return false }
        return levels(over: place) == 0
    }

    /// Whether this navigator shows nothing over a writing.
    private func isLast(_ place: Place) -> Bool {
        switch place.place {
        case .sheets(let count): sheets.count == count
        case .path(let depth): path.count == depth && cover == nil && sheets.isEmpty
        }
    }

    private var isWaiting: Bool {
        held != nil || sheets.contains { !$0.mark.hasArrived }
    }

    /// One look. A sheet missing from two running, with nothing sliding, is
    /// not up: it is asked for again if it never was. Says whether to look
    /// again.
    @discardableResult
    func settle() -> Bool {
        let seen = look()
        if let seen {
            for sheet in sheets {
                let isMissing = !seen.isMoving && seen.level(of: sheet.mark) == nil
                sheet.mark.misses = isMissing ? sheet.mark.misses + 1 : 0
                if sheet.mark.misses == 2 { withdraw(sheet) }
            }
        }
        if let held, !isTelling { followHeld(held) }
        if let seen { tellOfWait(seen) }
        return isWaiting
    }

    /// Once for each request, and never of a wait that ends by itself, for
    /// what slides, for a sheet on its way up or for a form that is saving,
    /// nor over what asks something itself.
    private func tellOfWait(_ seen: Seen) {
        guard let held, !isTelling, !held.isOpen, told != held.request.id, !isChanging(seen), !seen.isAsking,
              !unsavedForms.contains(where: { $0.isSaving && isLive($0) }) else { return }
        told = held.request.id
        isTelling = true
        tell { [weak self] opens in
            guard let self else { return }
            isTelling = false
            guard let held = self.held, !held.isOpen else { return }
            if opens { told = held.request.id } else { self.held = nil }
        }
    }

    private func withdraw(_ sheet: Presentation) {
        sheets.removeAll { $0.id == sheet.id }
        // The request held may be its own, waiting to ask its writing's assistant.
        guard !sheet.mark.hasArrived, held == nil || held?.request.id == sheet.request.id else { return }
        if case .writing(let linked) = sheet.item { hold(sheet.request, linked) } else { hold(sheet.request) }
    }

    private func followHeld(_ held: Held) {
        if held.opensAssistant, !aiEnabled() { self.held = nil; return }
        if held.isOpen, let writing = held.writing { return followOpen(writing) }
        if isDismissed(held.request.origin) { self.held = nil; return }
        switch held.request.wanted {
        case .item(let item):
            if case .wait = step(from: look()) { return }
            self.held = nil
            show(item, for: held.request)
        case .page(let screen):
            guard replacePages(with: screen) else { return }
            self.held = nil
        case .writing(let asScreen, _):
            if let writing = held.writing,
               case .wait = step(to: writing, opensAssistant: held.opensAssistant, asScreen: asScreen) { return }
            self.held = nil
            _ = follow(held.request)
        }
    }

    private func hold(_ request: Request, _ writing: LinkedWriting? = nil, isOpen: Bool = false) {
        held = Held(request: request, writing: writing?.open, opensAssistant: writing?.opensAssistant ?? false,
                    chosen: writing?.chosen ?? .init(), isOpen: isOpen)
        for (form, _) in liveForms { form.save?() }
        keepLooking()
    }

    @ObservationIgnored private(set) var writingLoad: Task<Void, Never>?
    /// The link that went to another window last, until this one moves on.
    @ObservationIgnored private var linkElsewhere: UUID?

    /// Going anywhere gives up what is still on its way.
    func giveUpLink() {
        // A host's weak reference goes nil before its deinit task can run.
        for registration in coverHosts where registration.host == nil { coverRemoved(registration.id) }
        writingLoad?.cancel()
        linkElsewhere = nil
        held = nil
    }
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
              cover == nil, presented == nil else { return }
        settingsModuleSelectionID = id
    }

    func endSettingsModuleSelection(_ id: UUID) {
        if settingsModuleSelectionID == id { settingsModuleSelectionID = nil }
    }

    func select(_ tab: Tab) {
        settingsModuleSelectionID = nil
        giveUpLink()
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
            if tab == .settings {
                let page: SettingsPage? = if case .settingsPage(let page) = screens.first { page } else { nil }
                // The path beneath may be empty before and after.
                if page != self.settingsPage { self.giveUpLink() }
                self.settingsPage = page
                self.stack = page == nil ? screens : Array(screens.dropFirst())
            } else {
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
                giveUpLink()
                path = newValue
                redirectDisabledChats()
            } else if let screen = newValue.last {
                open(screen)
            }
        }
    }

    /// Back goes one level at a time. A passage becomes the only page above
    /// its tab. Anything else goes on top of what is showing, except that a
    /// place holds one list and one item at most: opening either again cuts
    /// the path back to where that place began, and an item keeps its list.
    func open(_ screen: Screen) {
        giveUpLink()
        if case .writing(let writing) = screen {
            open(writing, for: Request(wanted: .writing(asScreen: true, load: { writing.linked }), origin: front))
        } else {
            openPage(screen)
        }
    }

    private func openPage(_ screen: Screen?) {
        if !replacePages(with: screen) { hold(Request(wanted: .page(screen))) }
    }

    /// The pages that stay under a new one, or under none.
    private func pages(under screen: Screen?) -> [Screen] {
        guard let screen else { return Array(path.prefix(1)) }
        if case .passage = screen { return [] }
        return pages(under: screen.place, isItem: screen.isItem)
    }

    private func pages(under place: LampLibraryPlace?, isItem: Bool) -> [Screen] {
        guard let start = path.firstIndex(where: { $0.place == place }) else { return path }
        return Array(path.prefix(isItem && !path[start].isItem ? start + 1 : start))
    }

    /// `page` has left the path, and a passage opened at a verse is in it.
    /// Over that passage, as a book found from it in Search, it is covered
    /// and not replaced.
    func hasVerseLink(inPlaceOf page: Screen?) -> Bool {
        guard let page, !path.contains(page) else { return false }
        return path.contains { screen in
            guard case .passage(let passage) = screen else { return false }
            return passage.verseID != nil
        }
    }

    /// Takes every page and sheet in its way with it, whoever asks and from
    /// wherever, but nothing unsaved. False where it can't yet.
    private func replacePages(with screen: Screen?) -> Bool {
        guard canReplacePages else { return false }
        closeSheets()
        cover = nil
        if screen == .chats && !aiEnabled() {
            redirectDisabledChats()
            return true
        }
        path = pages(under: screen) + (screen.map { [$0] } ?? [])
        if case .passage(let passage) = screen {
            chapterName = "Reader"
            if let verse = passage.verseID { updatePassage(at: verse) }
        }
        return true
    }

    /// Whether no form holds something unsaved. One half pulled down says it
    /// is leaving, and can still stay. With none there is nothing to look at.
    private var canReplacePages: Bool {
        unsavedForms.allSatisfy { $0.form == nil } || liveForms.isEmpty && look()?.isMoving != true
    }

    /// A link or notification from outside Lamp.
    func openWriting(id: String, opensAssistant: Bool = false) {
        openWriting(fromOutside: true) { await LinkedWriting.load(id: id, opensAssistant: opensAssistant) }
    }

    @discardableResult
    func openWriting(
        asScreen: Bool = false, fromOutside: Bool = false, load: @escaping @MainActor () async -> LinkedWriting?
    ) -> Task<Void, Never> {
        giveUpLink()
        return follow(Request(wanted: .writing(asScreen: asScreen, load: load), origin: fromOutside ? nil : front))
    }

    private func follow(_ request: Request) -> Task<Void, Never> {
        let task = Task { [weak self] in
            guard case .writing(_, let load) = request.wanted, let linked = await load(),
                  !Task.isCancelled, let self, !self.isDismissed(request.origin) else { return }
            self.open(Writing(linked: linked), for: request)
        }
        writingLoad = task
        return task
    }

    /// What a request can do now.
    private enum Step {
        /// What it asks for is in front already.
        case none
        /// Closes the sheets after the first `keeping`, and what else is over
        /// the writing unless a form stays in front.
        case back(Place, keeping: Int, toForm: Bool)
        case elsewhere(AppNavigator)
        case page
        case sheet(on: UUID?, replacesLast: Bool)
        /// It is held until what is in the way has gone.
        case wait
    }

    /// Every route to a writing ends here.
    private func open(_ writing: Writing, for request: Request) {
        guard case .writing(let asScreen, _) = request.wanted else { return }
        let linked = writing.linked
        take(step(to: linked.open, opensAssistant: linked.opensAssistant, asScreen: asScreen), writing, for: request)
    }

    private func take(_ step: Step, _ writing: Writing, for request: Request) {
        let linked = writing.linked
        // One asked for with its assistant is nothing without it.
        guard !linked.opensAssistant || aiEnabled() else { return }
        switch step {
        case .none: return
        case .wait: return hold(request, linked)
        case .page:
            guard replacePages(with: .writing(writing)) else { return hold(request, linked) }
        case .sheet(let host, let replacesLast): present(.writing(linked), on: host, replacesLast: replacesLast, for: request)
        case .back(let place, let kept, let toForm):
            while sheets.count > kept { closeSheet() }
            guard !toForm else { return }
            if case .path(let depth) = place.place {
                cover = nil
                path = Array(path.prefix(depth))
            }
            returned = Return(writing: linked.open, asksAssistant: false)
        case .elsewhere(let other):
            guard case .writing(let asScreen, _) = request.wanted else { return }
            let openHere: @MainActor () -> Void = { [weak self] in
                guard let self else { return }
                self.take(self.step(from: self.look(), asScreen: asScreen), writing, for: request)
            }
            guard other.window?.bringForward({ [weak self, weak other] in
                if other?.held?.request.id == request.id { other?.held = nil }
                guard let self, self.linkElsewhere == request.id else { return }
                self.linkElsewhere = nil
                if !self.isDismissed(request.origin) { openHere() }
            }) == true else { return openHere() }
            linkElsewhere = request.id
            other.giveUpLink()
            var request = request
            request.origin = nil
            other.open(writing, for: request)
            return
        }
        // The writing is open here from now, or on its way up.
        if linked.opensAssistant { hold(request, linked, isOpen: true) }
    }

    private func step(to writing: OpenWriting, opensAssistant: Bool, asScreen: Bool) -> Step {
        let seen = look()
        if let place = place(of: writing) {
            // Its assistant, up, stays as it is. One on its way out is waited
            // for, and one the system refused is on no level.
            if opensAssistant, let assistant = place.host?.editor?.assistant,
               seen?.level(of: assistant) != nil, !assistant.isLeaving { return .none }
            return back(to: place, from: seen)
        }
        if let other = Self.windows.allObjects.first(where: { $0 !== self && $0.place(of: writing) != nil }) {
            return .elsewhere(other)
        }
        return step(from: seen, asScreen: asScreen)
    }

    /// Whether a sheet this lists isn't up, or anything slides in or out.
    private func isChanging(_ seen: Seen) -> Bool {
        seen.isMoving || sheets.contains { seen.level(of: $0.mark) == nil }
    }

    /// Opening something new, over what `seen` has in front.
    private func step(from seen: Seen?, asScreen: Bool = false) -> Step {
        if asScreen, !canReplacePages { return .wait }
        // A page can be there before its window is.
        guard let seen else { return asScreen ? .page : .wait }
        guard !isChanging(seen), let top = seen.levels.last else { return .wait }
        if asScreen {
            let kept = pages(under: .writing, isItem: true)
            return seen.levels.dropFirst().allSatisfy { goes($0, keeping: kept) } ? .page : .wait
        }
        if let host = host(on: top) {
            guard host.isChecked || !seen.sheetsHide else { return .wait }
            return .sheet(on: host.id, replacesLast: false)
        }
        if seen.levels.count == 1 { return .sheet(on: nil, replacesLast: false) }
        // The chats, references and decks it shows itself give way to the next.
        if let presented, top.contains(where: { $0 === presented.mark }), !top.contains(where: { $0 is CoverHost }) {
            return .sheet(on: presented.host, replacesLast: true)
        }
        return .wait
    }

    /// Where a writing is open in this window, and its view's host once it has
    /// one: under the sheets after the first `sheets` of them, or on the page
    /// `path` pages up.
    private struct Place {
        enum Kind {
            case sheets(Int)
            case path(Int)
        }

        let place: Kind
        let host: CoverHost?
    }

    private func place(of writing: OpenWriting) -> Place? {
        let editors = coverHosts.compactMap(\.host).filter { $0.editor != nil && !isClosing($0) }
        /// Where a writing opened there is now is its view's to say.
        func isThere(_ opened: OpenWriting?, _ own: [CoverHost]) -> (Bool, CoverHost?) {
            let host = own.last { $0.editor?.opened == opened }
            return ((host?.editor?.current() ?? opened) == writing, host)
        }
        for (index, sheet) in sheets.enumerated().reversed() {
            let (isOpen, host) = isThere(sheet.item.writing, editors.filter { $0.position.sheet == sheet.id })
            if isOpen { return Place(place: .sheets(index + 1), host: host) }
        }
        for (index, page) in path.enumerated() {
            let (isOpen, host) = isThere(page.writing, editors.filter { $0.position.sheet == nil })
            if isOpen { return Place(place: .path(index + 1), host: host) }
        }
        return nil
    }

    /// The forms that hold something unsaved, not those on their way out.
    private var liveForms: [(form: Form, position: Position)] {
        unsavedForms.filter(isLive).compactMap { unsaved in unsaved.form.map { ($0, unsaved.position) } }
    }

    private func isLive(_ unsaved: UnsavedForm) -> Bool {
        unsaved.form.map { !$0.isLeaving && !isGone(unsaved.position) } == true
    }

    /// Goes to a writing already open here, as it stands: what is over it
    /// closes, down to a form with something unsaved in it, which stays in
    /// front. Anything over it that doesn't say it can close is waited for.
    /// What the writing's own view has unsaved is under all that, and stays.
    private func back(to place: Place, from seen: Seen?) -> Step {
        let kept = if case .sheets(let kept) = place.place { kept } else { 0 }
        func isWritings(_ form: Form, _ position: Position) -> Bool {
            guard let seen, let host = place.host else { return false }
            return position.isSame(as: host.position) && seen.level(of: form) == seen.level(of: host)
        }
        // How many sheets are up to and under each form over it. One with no
        // view is nowhere to stop at, and saves or asks by itself.
        let forms = liveForms.filter { $0.form.view != nil && !isWritings($0.form, $0.position) }.map { form, position in
            (form: form, under: sheets.firstIndex { $0.id == position.sheet }.map { $0 + 1 } ?? 0)
        }
        let front = forms.filter { $0.under >= kept }.max { $0.under < $1.under }
        let keeping = front?.under ?? kept
        if let seen {
            guard !isChanging(seen) else { return .wait }
            let stays: Mark? = front?.form ?? place.host
            // A page under another is on none.
            let level = stays.flatMap(seen.level) ?? (keeping > 0 ? seen.level(of: sheets[keeping - 1].mark) : nil) ?? 0
            guard seen.levels.dropFirst(level + 1).allSatisfy(mayClose) else { return .wait }
        }
        return .back(place, keeping: keeping, toForm: front != nil)
    }

    func openCover(_ target: Cover) {
        giveUpLink()
        closeSheets()
        cover = target
    }

    func coverAppeared(_ host: CoverHost) {
        host.navigator = self
        guard !coverHosts.contains(where: { $0.id == host.id }) else { return }
        let registration = CoverRegistration(id: host.id, host: host)
        coverHosts.append(registration)
        Self.hosts.removeAll { $0.host == nil }
        Self.hosts.append(registration)
    }

    /// A compact-height sheet can hide its host. Only release the sheet
    /// when SwiftUI actually discards the host's state.
    func coverRemoved(_ id: UUID) {
        coverHosts.removeAll { $0.id == id }
        if let sheet = sheets.first(where: { $0.host == id }) { withdraw(sheet) }
    }

    /// The scene hosts links when no full-screen reader is in front.
    func sheet(on host: UUID? = nil) -> Presentation? {
        sheets.last { $0.host == host }
    }

    /// The outgoing sheet can finish dismissing after a new link arrives.
    func isPresented(_ id: UUID) -> Binding<Bool> {
        Binding(
            get: { self.sheets.contains { $0.id == id } },
            set: { if !$0, self.presented?.id == id { self.closeSheet() } }
        )
    }

    func present(_ item: Item) {
        giveUpLink()
        show(item, for: Request(wanted: .item(item)))
    }

    private func show(_ item: Item, for request: Request) {
        // Tapping its notification again leaves the chat in front as it is.
        if let presented, presented.item.isSame(as: item), !presented.mark.isLeaving { return }
        if case .sheet(let host, let replacesLast) = step(from: look()) {
            present(item, on: host, replacesLast: replacesLast, for: request)
        } else {
            hold(request)
        }
    }

    private func present(_ item: Item, on host: UUID?, replacesLast: Bool, for request: Request) {
        settingsModuleSelectionID = nil
        var request = request
        if replacesLast {
            closeSheet()
            // Closed by the request itself, which doesn't end it.
            request.origin?.sheet = nil
        }
        sheets.append(Presentation(host: host, item: item, request: request))
        keepLooking()
    }

    /// What a view was in may be closed here, or gone back from, and still
    /// be on screen while it slides away.
    private func isGone(_ position: Position) -> Bool {
        if let sheet = position.sheet, !sheets.contains(where: { $0.id == sheet }) { return true }
        if let cover = position.cover, self.cover?.id != cover { return true }
        if let page = position.page, !pages.contains(page) { return true }
        return false
    }

    private func isClosing(_ host: CoverHost) -> Bool {
        host.isLeaving || isGone(host.position)
    }

    private func closeSheet() {
        _ = sheets.popLast()
    }

    private func closeSheets() {
        while !sheets.isEmpty { closeSheet() }
    }

    func updatePassage(at verse: Int) {
        let place = LampBibleReferenceFormatter.components(of: verse)
        let name = "\(LampBibleReferenceFormatter.bookName(place.book)) \(place.chapter)"
        if name != chapterName { chapterName = name }
    }

    /// Everything above the selected tab's root, a page of Settings included.
    private var pages: [Screen] {
        get { stack(for: selectedTab).wrappedValue }
        set { stack(for: selectedTab).wrappedValue = newValue }
    }

    private func name(_ screen: Screen) -> String {
        switch screen {
        case .passage: chapterName
        case .settingsPage(.modules): LampLibraryPlace.modules.displayName
        case .settingsPage(.translations): "Translations & Lexicons"
        case .book: "Book"
        case .writing(let writing): writing.linked.pin.title
        case .dictionaryEntry: "Entry"
        default: screen.place?.displayName ?? ""
        }
    }

    /// Nearest first, excluding the current screen.
    var backList: [BackStep] {
        let covered = presented != nil || cover != nil
        guard covered || !pages.isEmpty else { return [] }
        let root = switch selectedTab {
        case .today: LampLibraryPlace.today.displayName
        case .library: LampLibraryPlaces.title
        case .settings: "Settings"
        }
        let names = [root] + pages.map(name)
        return names.enumerated().dropLast(covered ? 0 : 1).reversed()
            .map { BackStep(depth: $0.offset, displayName: $0.element) }
    }

    func pop() {
        giveUpLink()
        if presented != nil { closeSheet() }
        else if cover != nil { cover = nil }
        else if !pages.isEmpty { pages.removeLast() }
    }

    func pop(to step: BackStep) {
        giveUpLink()
        guard backList.contains(step) else { return }
        closeSheets()
        cover = nil
        pages = Array(pages.prefix(step.depth))
    }

    func popToRoot() {
        if let root = backList.last { pop(to: root) }
    }

    /// The reader is always the first page, so what is over it goes.
    func openReader() {
        guard case .passage = path.first else { return open(.passage(.init())) }
        giveUpLink()
        openPage(nil)
    }
}

extension EnvironmentValues {
    /// Where a view is in each navigator that shows it, the window's first: a
    /// reader in a full-screen book has a navigator of its own.
    @Entry var positions: [AppNavigator.Position] = []
}

extension View {
    /// Shows what `navigator` opens over this view.
    func navigates(with navigator: AppNavigator) -> some View {
        background { LinkedSheetHost(isRoot: true) }
            .environment(navigator)
            .transformEnvironment(\.positions) { $0.append(AppNavigator.Position(navigator)) }
    }

    /// Marks this view as part of what `navigator` shows.
    func positioned(in navigator: AppNavigator, _ place: @escaping (inout AppNavigator.Position) -> Void) -> some View {
        transformEnvironment(\.positions) { positions in
            guard let own = positions.lastIndex(where: { $0.navigator === navigator }) else { return }
            place(&positions[own])
        }
    }

    /// For a form that fills a sheet and is filled in once: links open over
    /// it, and while something in it is unsaved, none closes it.
    func staysForLinks(whileUnsaved isUnsaved: Bool = true, isSaving: Bool = false) -> some View {
        notesUnsaved(isUnsaved, isSaving: isSaving).opensLinksOver()
    }

    /// Notes something unsaved, which nothing closes for a link. The person
    /// isn't told of a link that waits for it while it is being saved, or
    /// while this view asks them about it.
    func notesUnsaved(_ isUnsaved: Bool, isSaving: Bool = false) -> some View {
        modifier(NotesUnsaved(isUnsaved: isUnsaved, isSaving: isSaving))
    }

    /// As `notesUnsaved`, for a form that already has its mark.
    func notes(_ form: AppNavigator.Form, isUnsaved: Bool, isSaving: Bool) -> some View {
        modifier(NotesForm(form: form, isUnsaved: isUnsaved, isSaving: isSaving))
    }

    /// Fills a form in once, however often it appears: what fills the screen
    /// over it hides it, and it appears again, with what was typed, after.
    func onFirstAppear(perform load: @escaping () -> Void) -> some View {
        modifier(FirstAppearance(load: load))
    }
}

private struct FirstAppearance: ViewModifier {
    let load: () -> Void
    @State private var hasAppeared = false

    func body(content: Content) -> some View {
        content.onAppear {
            guard !hasAppeared else { return }
            hasAppeared = true
            load()
        }
    }
}

private struct NotesUnsaved: ViewModifier {
    let isUnsaved: Bool
    let isSaving: Bool
    @State private var form = AppNavigator.Form()

    func body(content: Content) -> some View {
        content
            .background { Marker(mark: form) }
            .notes(form, isUnsaved: isUnsaved, isSaving: isSaving)
    }
}

private struct NotesForm: ViewModifier {
    let form: AppNavigator.Form
    let isUnsaved: Bool
    let isSaving: Bool
    @Environment(\.positions) private var positions

    func body(content: Content) -> some View {
        content.onChange(of: [isUnsaved, isSaving], initial: true) {
            for position in positions {
                position.navigator?.note(form, isUnsaved: isUnsaved, isSaving: isSaving, at: position)
            }
        }
    }
}

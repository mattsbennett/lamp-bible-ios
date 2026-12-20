import LampCore
import LampModuleKit
import SwiftUI

/// One scene's path below Today. The reader's opening arguments stay fixed
/// as it scrolls, so updating the Back menu never recreates the reader.
@MainActor @Observable
final class AppNavigator {
    struct Passage: Hashable {
        var verseID: Int?
        var translationID: LampExactID?
        var planMode = false
        var planID: LampExactID?
        // A second link to the same verse must reopen it after scrolling.
        private let opening = UUID()
    }

    enum Screen: Hashable {
        case passage(Passage)
        case search, books, writings, decks, plans, settings
        case modules(ModuleManagerView.Action?)
    }

    /// Continue opens books and decks full screen. A link can arrive over either.
    enum Cover: Identifiable {
        case book(String)
        case deck(PresentationDeckEntry)

        var id: String {
            switch self {
            case .book(let id): ContinueTarget.book(id).id
            case .deck(let entry): ContinueTarget.deck(entry).id
            }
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
        case today
        case passage(String)

        private var isToday: Bool {
            if case .today = self { return true }
            return false
        }

        static func == (lhs: Self, rhs: Self) -> Bool { lhs.isToday == rhs.isToday }
        func hash(into hasher: inout Hasher) { hasher.combine(isToday) }

        var displayName: String {
            switch self {
            case .today: "Today"
            case .passage(let name): name
            }
        }
    }

    private(set) var path: [Screen] = []
    private(set) var cover: Cover?
    // A book or deck can itself open from a linked sheet. Leave that sheet
    // mounted underneath it. Each presenter owns at most one sheet.
    private var coverHosts: [UUID] = []
    private var sheets: [Presentation] = []
    var presented: Presentation? { sheets.last }

    // An outside link can arrive while the Library is up. Wait for the
    // sheet to close before presenting the item or handling a queued import.
    private enum LibraryState { case closed, requested, showing, closing }
    private var libraryState = LibraryState.closed
    var libraryIsUp: Bool { libraryState != .closed }
    var showingLibrary: Bool {
        get { libraryState == .requested || libraryState == .showing }
        set {
            switch (libraryState, newValue) {
            case (.closed, true): libraryState = .requested
            // A sheet SwiftUI never presented won't send onDismiss.
            case (.requested, false): libraryState = .closed
            case (.showing, false): libraryState = .closing
            default: break
            }
        }
    }

    func libraryDidAppear() {
        if libraryState == .requested { libraryState = .showing }
    }

    func libraryDidDismiss() {
        if libraryState == .closing || libraryState == .showing { libraryState = .closed }
    }

    private var writingLoad: Task<Void, Never>?
    private var chapterName = "Reader"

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
        if case .passage(let passage) = screen {
            path = [screen]
            chapterName = "Reader"
            if let verse = passage.verseID { updatePassage(at: verse) }
        } else {
            removeItem()
            path.append(screen)
        }
    }

    func openWriting(id: String, opensAssistant: Bool = false) {
        openWriting { await LinkedWriting.load(id: id, opensAssistant: opensAssistant) }
    }

    @discardableResult
    func openWriting(load: @escaping @MainActor () async -> LinkedWriting?) -> Task<Void, Never> {
        writingLoad?.cancel()
        let task = Task { [weak self] in
            guard let linked = await load(), !Task.isCancelled else { return }
            self?.present(.writing(linked))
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

    func coverAppeared(_ id: UUID) {
        coverHosts.removeAll { $0 == id }
        coverHosts.append(id)
    }

    func coverDisappeared(_ id: UUID) {
        coverHosts.removeAll { $0 == id }
    }

    /// A compact-height sheet can hide its host. Only release the sheet
    /// when SwiftUI actually discards the host's state.
    func coverRemoved(_ id: UUID) {
        coverDisappeared(id)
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
        showingLibrary = false
        writingLoad?.cancel()
        // In compact height a sheet can hide its own presenter.
        let host = coverHosts.last ?? presented?.host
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
        if case .passage = path.first, path.count == 2 || hasPresentation {
            return [.passage(chapterName), .today]
        }
        return [.today]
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
        if step == .today { path.removeAll() }
        else { removeItem() }
    }
}

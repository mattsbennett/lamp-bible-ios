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

    enum Item {
        case book(BookLinkedBook)
        case deck(PresentationDeckEntry, slide: Int)
        case writing(LinkedWriting)
        case article(DictionaryArticlePlace)
        case commentary(CommentaryLinkPage)
        case readerChat(DeepLinkManager.PendingReaderChat)
        case importedDecks

        var fullScreen: Bool {
            switch self {
            case .book, .deck: true
            default: false
            }
        }
    }

    struct Presentation: Identifiable {
        let id = UUID()
        let item: Item
        let onClose: () -> Void
    }

    enum BackStep: Hashable {
        case today
        case passage(String)

        var displayName: String {
            switch self {
            case .today: "Today"
            case .passage(let name): name
            }
        }
    }

    private(set) var path: [Screen] = []
    private(set) var presented: Presentation? {
        // Two links may arrive before SwiftUI draws either presentation.
        didSet { oldValue?.onClose() }
    }
    // An outside link can arrive while the Library is up. Wait for the
    // sheet to close before presenting the item or handling a queued import.
    private enum LibraryState { case closed, showing, closing }
    private var libraryState = LibraryState.closed
    var libraryIsUp: Bool { libraryState != .closed }
    var showingLibrary: Bool {
        get { libraryState == .showing }
        set {
            if newValue { libraryState = .showing }
            else if libraryIsUp { libraryState = .closing }
        }
    }

    func libraryDidDismiss() { libraryState = .closed }

    private var writingLoad: Task<Void, Never>?
    private var chapterName = "Reader"

    /// SwiftUI writes the path for value links, swipe-back and dismiss().
    var stack: [Screen] {
        get { path }
        set {
            guard newValue != path else { return }
            if path.starts(with: newValue) {
                path = newValue
            } else if let screen = newValue.last {
                open(screen)
            }
        }
    }

    func open(_ screen: Screen) {
        showingLibrary = false
        writingLoad?.cancel()
        presented = nil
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
        writingLoad?.cancel()
        writingLoad = Task { [weak self] in
            guard let linked = await LinkedWriting.load(id: id, opensAssistant: opensAssistant),
                  !Task.isCancelled else { return }
            self?.present(.writing(linked))
        }
    }

    /// A dismissal from an outgoing sheet must not close its replacement.
    func presentation(fullScreen: Bool) -> Binding<Presentation?> {
        let current = !libraryIsUp && presented?.item.fullScreen == fullScreen ? presented?.id : nil
        return Binding(
            get: { !self.libraryIsUp && self.presented?.item.fullScreen == fullScreen ? self.presented : nil },
            set: { if $0 == nil, let current, self.presented?.id == current { self.presented = nil } }
        )
    }

    func present(_ item: Item, onClose: @escaping () -> Void = {}) {
        showingLibrary = false
        writingLoad?.cancel()
        removeItem()
        presented = Presentation(item: item, onClose: onClose)
    }

    private func removeItem() {
        if case .passage = path.last { return }
        if !path.isEmpty { path.removeLast() }
    }

    func updatePassage(at verse: Int) {
        let place = LampBibleReferenceFormatter.components(of: verse)
        chapterName = "\(LampBibleReferenceFormatter.bookName(place.book)) \(place.chapter)"
    }

    /// Nearest first, excluding the current screen.
    var backList: [BackStep] {
        guard !path.isEmpty || presented != nil else { return [] }
        if case .passage = path.first, path.count == 2 || presented != nil {
            return [.passage(chapterName), .today]
        }
        return [.today]
    }

    func pop() {
        if presented != nil { presented = nil }
        else if !path.isEmpty { path.removeLast() }
    }

    func pop(to step: BackStep) {
        guard backList.contains(step) else { return }
        presented = nil
        if step == .today { path.removeAll() }
        else { removeItem() }
    }
}

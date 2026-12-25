import SwiftUI

/// Every sheet and full-screen cover of the app is shown by one of these, so
/// that each has a host of its own for a link to open over it. A sheet asked
/// for by a view under another closes the one in front to open.
extension View {
    func lampSheet<Content: View>(
        isPresented: Binding<Bool>, onDismiss: (() -> Void)? = nil, @ViewBuilder content: @escaping () -> Content
    ) -> some View {
        sheet(isPresented: isPresented, onDismiss: onDismiss) { content().modifier(PresentedLevel()) }
    }

    func lampSheet<Item: Identifiable, Content: View>(
        item: Binding<Item?>, onDismiss: (() -> Void)? = nil, @ViewBuilder content: @escaping (Item) -> Content
    ) -> some View {
        sheet(item: item, onDismiss: onDismiss) { content($0).modifier(PresentedLevel()) }
    }

    func lampCover<Content: View>(
        isPresented: Binding<Bool>, onDismiss: (() -> Void)? = nil, @ViewBuilder content: @escaping () -> Content
    ) -> some View {
        fullScreenCover(isPresented: isPresented, onDismiss: onDismiss) { content().modifier(PresentedLevel()) }
    }

    func lampCover<Item: Identifiable, Content: View>(
        item: Binding<Item?>, onDismiss: (() -> Void)? = nil, @ViewBuilder content: @escaping (Item) -> Content
    ) -> some View {
        fullScreenCover(item: item, onDismiss: onDismiss) { content($0).modifier(PresentedLevel()) }
    }

    /// Says that the sheet or cover this fills loses nothing when something
    /// hides it, and may be closed for a link while nothing in it is unsaved.
    func opensLinksOver() -> some View {
        preference(key: ChecksLevel.self, value: true)
    }
}

private struct ChecksLevel: PreferenceKey {
    static let defaultValue = false
    static func reduce(value: inout Bool, nextValue: () -> Bool) { value = value || nextValue() }
}

/// What fills a sheet or cover, with the window's host for links over it.
private struct PresentedLevel: ViewModifier {
    @Environment(\.positions) private var positions
    @State private var isChecked = false

    func body(content: Content) -> some View {
        content
            .onPreferenceChange(ChecksLevel.self) { isChecked = $0 }
            .background { LinkedSheetHost(isChecked: isChecked).environment(positions.first?.navigator) }
    }
}

/// Shows what a link opens over the view it's on, which stays in place: the
/// window's root, a sheet or cover, or a view in one of them.
struct LinkedSheetHost: View {
    @Environment(AppNavigator.self) private var navigator: AppNavigator?
    @Environment(\.positions) private var positions
    @State private var host = AppNavigator.CoverHost()
    var isRoot = false
    /// The editor it's on, for a link to its writing to come back to.
    var editor: AppNavigator.Editor?
    /// Whether the view it's on holds something unsaved, and is saving it.
    /// Noted here: with a mark of its own, a second view behind a writing's
    /// page, UI tests find the page's Mode button can't be tapped.
    var isUnsaved = false
    var isSaving = false
    @State private var form = AppNavigator.Form()
    /// `opensLinksOver`, which a view that puts one on itself says by it.
    var isChecked = true

    var body: some View {
        Color.clear
            .onAppear {
                guard !isRoot else { navigator?.isRoot(on: host, in: positions.dropLast().last?.navigator); return }
                host.editor = editor
                host.position = positions.last { $0.navigator === navigator } ?? AppNavigator.Position(navigator)
                navigator?.coverAppeared(host)
            }
            .onChange(of: isChecked, initial: true) { host.isChecked = isChecked }
            .background { Marker(mark: host, form) }
            .notes(form, isUnsaved: isUnsaved, isSaving: isSaving)
            .background {
                if let navigator, let sheet = navigator.sheet(on: isRoot ? nil : host.id) {
                    // Keep the binding with its own presenter throughout dismissal.
                    Color.clear
                        .sheet(isPresented: navigator.isPresented(sheet.id)) {
                            linkedContent(sheet)
                                .background { Marker(mark: sheet.mark) }
                                .positioned(in: navigator) { $0.sheet = sheet.id }
                        }
                        .id(sheet.id)
                }
            }
    }

    @ViewBuilder
    private func linkedContent(_ presentation: AppNavigator.Presentation) -> some View {
        switch presentation.item {
        case .writing(let linked):
            LinkedWritingSheet(linked: linked)
        case .readerChat:
            ReaderChatSheet()
        case .importedDecks:
            DeckLibraryView().presentationDetents([.large])
        case .commentary(let page):
            LinkedReferenceSheet { reader in
                CommentaryLinkSheet(
                    root: page, translationID: reader, readerTranslationID: reader,
                    onNavigateToVerse: { openReader(at: $0, in: reader) }
                )
            }
        case .article(let place):
            LinkedReferenceSheet { reader in
                DictionaryArticleSheet(
                    root: .article(place), translationID: reader, readerTranslationID: reader,
                    onNavigateToVerse: { openReader(at: $0, in: reader) }
                )
            }
        }
    }

    /// In this window, whichever was used last.
    private func openReader(at verse: Int, in translationID: String) {
        navigator?.open(ContentView.reader(verseID: verse, translationID: translationID, planMode: false))
    }
}

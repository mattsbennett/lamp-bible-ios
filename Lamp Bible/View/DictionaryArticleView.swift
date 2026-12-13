import LampCore
import LampModuleKit
import SwiftUI

extension View {
    @ViewBuilder
    func dictionaryArticleFallback(_ place: Binding<DictionaryArticlePlace?>, enabled: Bool) -> some View {
        if enabled { dictionaryArticleSheet(place) } else { self }
    }

    func dictionaryArticleSheet(
        _ place: Binding<DictionaryArticlePlace?>, translationID: String? = nil,
        readerTranslationID: String? = nil, onNavigateToVerse: ((Int) -> Void)? = nil
    ) -> some View {
        sheet(item: place) { root in
            DictionaryArticleSheet(
                root: .article(root), translationID: translationID ?? UserDatabase.shared.getSettings().readerTranslation,
                readerTranslationID: readerTranslationID, onNavigateToVerse: onNavigateToVerse
            )
        }
    }
}

struct DictionaryArticleSheet: View {
    enum Root {
        case article(DictionaryArticlePlace)
        case browse(DisplayModule)
    }

    let root: Root
    let translationID: String
    var readerTranslationID: String? = nil
    var onNavigateToVerse: ((Int) -> Void)?

    private struct Lookup: Identifiable {
        let key: String
        var lexicon: String?
        let id = UUID()
    }

    @Environment(\.dismiss) private var dismiss
    @Environment(\.openURL) private var openURL
    @SceneStorage("readerTranslationId") private var windowTranslation = ""
    @State private var path: [DictionaryArticlePlace] = []
    @State private var preview: PreviewSheetState?
    @State private var lookup: Lookup?
    @State private var linkedBook: BookLinkedBook?
    @State private var commentary: CommentaryLinkPage?
    @State private var alert: BookPlaceAlert?
    @State private var places = ModulePlaceOpener()
    private let text = LampToolText.current

    var body: some View {
        NavigationStack(path: $path) {
            ZStack {
                switch root {
                case .article(let place): page(place)
                case .browse(let module):
                    DictionaryArticleBrowseView(module: module, text: text) { path.append($0) }
                        .id(LampExactID(module.id))
                        .toolbar { close }
                }
            }
            .navigationDestination(for: DictionaryArticlePlace.self) { page($0) }
        }
        .sheet(item: $preview) { _ in
            PreviewSheet(
                state: $preview, translationId: translationID,
                onNavigateToVerse: navigate, namedByLamp: true, readerTranslationId: readerTranslationID
            )
        }
        .sheet(item: $lookup) { item in
            LexiconSheetView(
                word: "", strongs: [item.key], morphology: nil, translationId: translationID,
                onNavigateToVerse: navigate,
                readerTranslationId: PreviewSheet.departureTranslation(
                    host: readerTranslationID, window: windowTranslation, preview: translationID
                ),
                restrictToLexicon: item.lexicon
            )
            .presentationDetents([.medium, .large])
            .presentationDragIndicator(.visible)
        }
        .sheet(item: $commentary) { page in
            CommentaryLinkSheet(
                root: page, translationID: translationID, readerTranslationID: readerTranslationID, onNavigateToVerse: navigate
            )
        }
        .fullScreenCover(item: $linkedBook) { book in
            BookModuleView(moduleId: book.moduleID, initialPlace: book.place)
        }
        .bookPlaceAlert($alert)
        .onChange(of: path) { places.cancel() }
        .onDisappear { places.cancel() }
    }

    private var navigate: ((Int) -> Void)? {
        onNavigateToVerse.map { navigate in
            { verse in
                preview = nil
                lookup = nil
                commentary = nil
                dismiss()
                navigate(verse)
            }
        }
    }

    private func page(_ place: DictionaryArticlePlace) -> some View {
        DictionaryArticlePageView(place: place, text: text, onOpen: open) { entry in
            places.cancel()
            lookup = Lookup(key: entry.key, lexicon: "user-\(entry.moduleID)")
        }
        .id(place)
        .toolbar { close }
    }

    private var close: some ToolbarContent {
        ToolbarItem(placement: .cancellationAction) {
            Button("Close", systemImage: "xmark") { dismiss() }.labelStyle(.iconOnly)
        }
    }

    private func open(_ url: URL, references: [PreviewItem]) -> OpenURLAction.Result {
        places.cancel()
        let origin = path
        switch ModuleTextLink(url) {
        case .dictionaryPlace(let link):
            places.openDictionary(link, url: url, local: { place in
                guard origin == path else { return }
                path.append(place)
            }, web: { address in
                guard origin == path else { return }
                openURL(address)
            })
        case .passage(let start, let end, let translation):
            if translation == nil, let cited = references.first(where: {
                guard case .verse(let sv, let ev, _, _) = $0.type else { return false }
                return start == sv && end == ev
            }) {
                preview = PreviewSheetState(currentItem: cited, allItems: references)
            } else {
                let item = PreviewItem.verse(
                    index: 0, verseId: start, endVerseId: end, displayText: "", translationId: translation
                )
                preview = PreviewSheetState(currentItem: item, allItems: [item])
            }
        case .strongs(let key):
            lookup = Lookup(key: key)
        case .bookPlace(let place):
            places.books.open(place) { opening in
                guard origin == path else { return }
                switch opening {
                case .book(let book): linkedBook = book
                case .alert(let missing): alert = missing
                }
            }
        case .commentaryPlace(let link):
            places.commentaries.open(link, fontSize: Double(text.size)) { opening in
                guard origin == path else { return }
                if let page = opening.page {
                    commentary = page
                } else if let missing = opening.alert {
                    alert = missing
                } else if case .passage(let start, let end) = opening {
                    preview = CommentaryLinkOpening.passagePreview(start, through: end)
                }
            }
        case .web: return .systemAction
        case .footnote, .writing, .nothing: break
        }
        return .handled
    }
}

struct DictionaryArticlePageView: View {
    let place: DictionaryArticlePlace
    let text: LampToolText
    let onOpen: (URL, [PreviewItem]) -> OpenURLAction.Result
    let onSenses: (LampDictionaryResult) -> Void

    private struct Loaded {
        let place: DictionaryArticlePlace
        let page: DictionaryArticlePage?
        let serial = UUID()
    }

    @State private var loaded: Loaded?
    @State private var landed: UUID?
    private var style: BookTextStyle { .tool(text) }

    var body: some View {
        ZStack {
            if let loaded, loaded.place == place {
                if let page = loaded.page {
                    article(page, serial: loaded.serial)
                        .navigationTitle(page.entry.moduleName)
                        .environment(\.openURL, OpenURLAction { onOpen($0, page.document?.references ?? []) })
                } else {
                    ContentUnavailableView("Entry Not Found", systemImage: "book.closed")
                }
            } else {
                ProgressView()
            }
        }
        .navigationBarTitleDisplayMode(.inline)
        .task(id: place) {
            guard loaded?.place != place else { return }
            let page = try? await DictionaryArticlePages.read(place, fontSize: style.fontSize, user: .shared)
            guard !Task.isCancelled else { return }
            loaded = Loaded(place: place, page: page)
        }
    }

    private func article(_ page: DictionaryArticlePage, serial: UUID) -> some View {
        ScrollViewReader { proxy in
            ScrollView {
                LazyVStack(alignment: .leading, spacing: style.paragraphSpacing) {
                    Text(verbatim: page.title)
                        .font(style.font(1.4, weight: .bold))
                        .id(-1)
                    if !page.entry.senses.isEmpty {
                        Button { onSenses(page.entry) } label: {
                            Label("Senses", systemImage: "list.bullet").font(style.font())
                        }
                    }
                    if let document = page.document {
                        ForEach(document.blocks.indices, id: \.self) { index in
                            BookContentBlockView(
                                index: index, document: document, moduleId: page.entry.moduleID,
                                mediaByID: page.mediaByID, style: style
                            )
                            .equatable()
                            .environment(\.moduleMediaLookup, page.mediaLookup)
                            .id(index)
                        }
                    }
                }
                .padding(.horizontal, 20)
                .padding(.vertical, 16)
                .textSelection(.enabled)
            }
            .id(serial)
            .task(id: serial) {
                guard let anchor = page.anchor, landed != serial else { return }
                await landOnBlock(anchor.block, child: anchor.child, with: proxy) { landed = serial }
            }
        }
    }
}

extension View {
    func dictionaryBrowseSheet(_ module: Binding<DisplayModule?>) -> some View {
        sheet(item: module) { dictionary in
            DictionaryArticleSheet(
                root: .browse(dictionary), translationID: UserDatabase.shared.getSettings().readerTranslation
            )
        }
    }
}

private struct DictionaryArticleBrowseView: View {
    let module: DisplayModule
    let text: LampToolText
    let onOpen: (DictionaryArticlePlace) -> Void

    @State private var list = DictionaryArticleList()

    var body: some View {
        List {
            ForEach(list.divisions) { division in
                Section {
                    ForEach(division.articles) { article in
                        Button {
                            if let place = DictionaryArticlePlace(.dictionaryEntry(
                                moduleID: article.moduleID, key: article.key, anchor: nil
                            )) {
                                onOpen(place)
                            }
                        } label: {
                            Text(verbatim: article.title)
                                .font(text.font())
                                .lineSpacing(text.lineSpacing)
                                .frame(maxWidth: .infinity, alignment: .leading)
                                .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                    }
                } header: {
                    if let name = division.id?.string {
                        Text(verbatim: name).textCase(nil)
                    }
                }
            }
            if list.hasMore {
                let cursor = list.next
                ProgressView()
                    .frame(maxWidth: .infinity)
                    .task(id: cursor) {
                        let page = try? await DictionaryArticlePages.browse(moduleID: module.id, after: cursor, user: .shared)
                        guard !Task.isCancelled, list.hasMore, list.next == cursor else { return }
                        list.append(page)
                    }
            }
        }
        .listStyle(.plain)
        .overlay {
            if list.divisions.isEmpty && !list.hasMore {
                ContentUnavailableView("No Articles", systemImage: "book.closed")
            }
        }
        .navigationTitle(module.name)
        .navigationBarTitleDisplayMode(.inline)
    }
}

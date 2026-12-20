import LampCore
import LampModuleKit
import SwiftUI

extension EnvironmentValues {
    /// A peek can be several sheets above the reader. Release the outer
    /// sheet as well when leaving for the pane or Dictionaries.
    @Entry var leaveStudySheet: StudySheetExit?
    @Entry var studyNavigator: AppNavigator?
}

struct StudySheetExit {
    let dismiss: () -> Void
    init(_ dismiss: @escaping () -> Void) { self.dismiss = dismiss }
}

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
            LinkedReferenceSheet { reader in
                DictionaryArticleSheet(
                    root: .article(root), translationID: translationID ?? reader,
                    readerTranslationID: readerTranslationID, onNavigateToVerse: onNavigateToVerse
                )
            }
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

    var screenNavigator: AppNavigator?
    var others: [DictionaryArticlePlace] = []
    var sources: [LampDictionarySource] = []
    var onTitle: ((String) -> Void)?
    var opensBooksInSheet = false
    var pinned: LampPinnedItem?
    var lexiconID: LampPinnedItem.ID?
    var text = LampToolText.current

    @Environment(AppNavigator.self) private var navigator: AppNavigator?
    @Environment(\.leaveStudySheet) private var leaveStudySheet
    @Environment(\.studyNavigator) private var studyNavigator
    @Environment(\.readerLexicon) private var readerLexicon
    @State private var revision = 0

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
    private var inline: Bool { screenNavigator != nil || pinned != nil || lexiconID != nil }

    var body: some View {
        ZStack {
            if inline, case .article(let place) = root {
                page(place)
            } else {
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
            }
        }
        .onReceive(NotificationCenter.default.publisher(for: .libraryModulesDidChange)) { notice in
            if (pinned != nil || lexiconID != nil) && DictionariesView.shouldRefresh(for: notice) {
                places.cancel()
                revision &+= 1
            }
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
            .environment(\.leaveStudySheet, leaveStudySheet ?? StudySheetExit {
                commentary = nil
                if !inline { dismiss() }
            })
        }
        .fullScreenCover(item: $linkedBook) { book in
            BookModuleView(moduleId: book.moduleID, initialPlace: book.place)
                .environment(\.leaveStudySheet, leaveStudySheet ?? StudySheetExit {
                    linkedBook = nil
                    if !inline { dismiss() }
                })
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
                if !inline { dismiss() }
                navigate(verse)
            }
        }
    }

    private func page(_ place: DictionaryArticlePlace) -> some View {
        DictionaryArticlePageView(
            place: place, text: text, translationID: translationID, navigate: navigate,
            onOpen: open, others: others, sources: sources, onTitle: onTitle,
            actions: articleActions, expectedID: pinned?.id ?? lexiconID, closeSheet: inline ? nil : { dismiss() },
            back: path.isEmpty ? nil : { _ = path.popLast() }
        ) { entry in
            places.cancel()
            lookup = Lookup(key: entry.key, lexicon: "user-\(entry.moduleID)")
        }
        .id(place)
        .id(text.size)
        .id(revision)
    }

    private var articleActions: StudyArticleActions? {
        guard pinned == nil, lexiconID == nil else { return nil }
        if let screenNavigator { return StudyArticleActions(navigator: screenNavigator, exit: nil) }
        guard let target = studyNavigator ?? navigator, studyNavigator != nil || target.currentPlace == .reader else {
            return nil
        }
        return StudyArticleActions(navigator: target) {
            dismiss()
            leaveStudySheet?.dismiss()
        }
    }

    private var follow: ((LampPinnedItem, DictionaryArticlePlace) -> Void)? {
        guard let pinned else { return nil }
        return { item, place in
            PhoneStudyPane.shared.follow(item, at: place, from: pinned.id)
        }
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
            places.openDictionary(link, url: url, follow: follow, local: { place in
                guard origin == path else { return }
                if let screenNavigator { screenNavigator.open(.dictionaryEntry(place)) }
                else { path.append(place) }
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
            let exit = StudySheetExit {
                if !inline { dismiss() }
                leaveStudySheet?.dismiss()
            }
            readerLexicon.open(.strongs(key, translationID: translationID), leaving: exit) { lookup = Lookup(key: key) }
        case .bookPlace(let place):
            places.books.open(place) { opening in
                guard origin == path else { return }
                switch opening {
                case .book(let book):
                    if let screenNavigator, !opensBooksInSheet { screenNavigator.open(.book(LampExactID(book.moduleID), place: book.place)) }
                    else { linkedBook = book }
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

struct StudyArticleActions {
    let navigator: AppNavigator
    let exit: (() -> Void)?

    func offers(_ item: LampPinnedItem) -> Bool {
        exit == nil || item.kind == .bibleDictionaryEntry
    }

    @MainActor
    func perform(_ action: PhoneStudyPane.ArticleAction, item: LampPinnedItem,
                 place: DictionaryArticlePlace, pane: PhoneStudyPane) {
        exit?()
        if case .open = action, exit != nil {
            // A book's reader presents Dictionaries in its own sheet. Give
            // SwiftUI a turn to dismiss the peek before asking it to present.
            DispatchQueue.main.async {
                pane.perform(.open, item: item, place: place, in: navigator)
            }
        } else {
            pane.perform(action, item: item, place: place, in: navigator)
        }
    }
}

private struct StudyArticleButtons: View {
    let actions: StudyArticleActions
    let item: LampPinnedItem
    let place: DictionaryArticlePlace
    private let pane = PhoneStudyPane.shared

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            Button("Pin Beside Reader", systemImage: "pin") { perform(.pin) }
                .accessibilityIdentifier("lamp.study.pin")
            if let line = pane.replacementLine(for: item) {
                Text(line).font(.caption).foregroundStyle(.secondary)
            }
            if actions.exit != nil {
                Button("Open in Dictionaries", systemImage: "arrow.up.forward.square") { perform(.open) }
                    .accessibilityIdentifier("lamp.study.open")
            }
        }
        .buttonStyle(.bordered)
        .buttonBorderShape(.capsule)
        .font(.subheadline.weight(.medium))
    }

    private func perform(_ action: PhoneStudyPane.ArticleAction) {
        actions.perform(action, item: item, place: place, pane: pane)
    }
}

struct DictionaryArticlePageView: View {
    let place: DictionaryArticlePlace
    let text: LampToolText
    let translationID: String
    let navigate: ((Int) -> Void)?
    let onOpen: (URL, [PreviewItem]) -> OpenURLAction.Result
    let others: [DictionaryArticlePlace]
    let sources: [LampDictionarySource]
    let onTitle: ((String) -> Void)?
    let actions: StudyArticleActions?
    let expectedID: LampPinnedItem.ID?
    let closeSheet: (() -> Void)?
    let back: (() -> Void)?
    let onSenses: (LampDictionaryResult) -> Void

    private struct Loaded {
        let place: DictionaryArticlePlace
        let page: DictionaryArticlePage?
        let serial = UUID()
    }

    @State private var loaded: Loaded?
    @State private var landed: UUID?
    private var style: BookTextStyle { .tool(text) }

    @ViewBuilder var body: some View {
        if let closeSheet {
            content.lampScreenBar {
                LampScreenHeader(close: closeSheet) {
                    LampHeaderTitle(loaded?.page?.title ?? place.key.string)
                } actions: {
                    if let back {
                        Button(action: back) { LampHeaderIcon("chevron.backward") }.accessibilityLabel("Previous Entry")
                    }
                }
            }
        } else {
            content
        }
    }

    private var content: some View {
        ZStack {
            if let loaded, loaded.place == place {
                if let page = loaded.page, expectedID == nil || page.pin.id == expectedID {
                    article(page, serial: loaded.serial)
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
            onTitle?(page?.title ?? place.key.string)
        }
    }

    private func article(_ page: DictionaryArticlePage, serial: UUID) -> some View {
        ScrollViewReader { proxy in
            ScrollView {
                LazyVStack(alignment: .leading, spacing: style.paragraphSpacing) {
                    if let lexicon = page.lexicon {
                        if let actions, actions.offers(page.pin) {
                            StudyArticleButtons(actions: actions, item: page.pin, place: place)
                        }
                        LexiconEntryView(entry: lexicon, senses: page.senses, translationId: translationID,
                                         onNavigateToVerse: navigate, baseFontSize: text.size)
                            .id(-1)
                    } else {
                        let source = Text(verbatim: page.entry.moduleName)
                            .font(.caption.weight(.semibold)).foregroundStyle(.secondary)
                        let title = Text(verbatim: page.title)
                            .font(style.font(1.4, weight: .bold))
                        if expectedID != nil {
                            ViewThatFits(in: .horizontal) {
                                HStack(alignment: .firstTextBaseline) {
                                    title
                                    source
                                }
                                VStack(alignment: .leading, spacing: 2) {
                                    source
                                    title
                                }
                            }
                            .id(-1)
                        } else {
                            source
                            title.id(-1)
                        }
                        if let actions, actions.offers(page.pin) {
                            StudyArticleButtons(actions: actions, item: page.pin, place: place)
                            Divider()
                        }
                        if !page.entry.senses.isEmpty {
                            Button { onSenses(page.entry) } label: {
                                Label("Senses", systemImage: "list.bullet").font(style.font())
                            }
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
                    ForEach(others) { other in
                        if let url = other.link.placeURL {
                            Divider()
                            Button {
                                _ = onOpen(url, [])
                            } label: {
                                Label(sources.first { $0.id == other.moduleID }?.name ?? other.moduleID.string,
                                      systemImage: "character.book.closed")
                            }
                        }
                    }
                }
                .padding(.horizontal, 20)
                .padding(.top, expectedID == nil ? 16 : 4)
                .padding(.bottom, 16)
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
            LinkedReferenceSheet { reader in
                DictionaryArticleSheet(root: .browse(dictionary), translationID: reader)
            }
        }
    }
}

private struct DictionaryArticleBrowseView: View {
    let module: DisplayModule
    let text: LampToolText
    let onOpen: (DictionaryArticlePlace) -> Void

    @State private var list = LampDictionaryArticleList()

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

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
        lampSheet(item: place) { root in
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
    var selection: DictionaryEntrySelection? = nil
    var onTitle: ((String) -> Void)?
    var opensBooksInSheet = false
    var pinned: LampPinnedItem?
    var lexiconID: LampPinnedItem.ID?
    var text = LampToolText.current

    @Environment(AppNavigator.self) private var navigator: AppNavigator?
    @Environment(\.leaveStudySheet) private var leaveStudySheet
    @Environment(\.studyNavigator) private var studyNavigator
    @Environment(\.readerLexicon) private var readerLexicon

    @Environment(\.dismiss) private var dismiss
    @Environment(\.openURL) private var openURL
    @SceneStorage("readerTranslationId") private var windowTranslation = ""
    @State private var path: [DictionaryArticlePlace] = []
    @State private var preview: PreviewSheetState?
    @State private var lookup: PhoneWordLookup?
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
        .lampSheet(item: $preview) { _ in
            PreviewSheet(
                state: $preview, translationId: translationID,
                onNavigateToVerse: navigate, namedByLamp: true, readerTranslationId: readerTranslationID
            )
        }
        .lampSheet(item: $lookup) { item in
            LexiconSheetView(
                lookup: item, translationId: translationID, onNavigateToVerse: navigate,
                readerTranslationId: PreviewSheet.departureTranslation(
                    host: readerTranslationID, window: windowTranslation, preview: translationID
                )
            )
            .environment(\.leaveStudySheet, lookupExit)
            .presentationDetents([.medium, .large])
            .presentationDragIndicator(.visible)
        }
        .lampSheet(item: $commentary) { page in
            CommentaryLinkSheet(
                root: page, translationID: translationID, readerTranslationID: readerTranslationID, onNavigateToVerse: navigate
            )
            .environment(\.leaveStudySheet, leaveStudySheet ?? StudySheetExit {
                commentary = nil
                if !inline { dismiss() }
            })
        }
        .lampCover(item: $linkedBook) { book in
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

    private var lookupExit: StudySheetExit {
        StudySheetExit {
            if !inline { dismiss() }
            leaveStudySheet?.dismiss()
        }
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
            opening: place, text: text, translationID: translationID, navigate: navigate,
            onOpen: open, selection: selection, cancelLinks: places.cancel, onTitle: onTitle,
            actions: articleActions, expectedID: pinned?.id ?? lexiconID, closeSheet: inline ? nil : { dismiss() },
            back: path.isEmpty ? nil : { _ = path.popLast() }
        ) { entry in
            places.cancel()
            var word = PhoneWordLookup.strongs(entry.key, translationID: translationID)
            word.lexicon = "user-\(entry.moduleID)"
            word.isHeadword = true
            lookup = word
        }
        .id(place)
        .id(text.size)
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
            let word = PhoneWordLookup.strongs(key, translationID: translationID)
            readerLexicon.open(word, leaving: lookupExit) { lookup = word }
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

/// The navigation screen owns the choice across article and text-size reloads.
/// Changing entries leaves the screen's identity and Back history intact.
@Observable final class DictionaryEntrySelection: Hashable {
    let labels: [LampDictionaryIndex.EntryLabel]
    private(set) var index: Int

    init?(_ words: [LampDictionaryIndex.Headword], opening: DictionaryArticlePlace, sources: [LampDictionarySource]) {
        guard words.count > 1, let index = words.firstIndex(where: {
            LampExactID($0.moduleID) == opening.moduleID && LampExactID($0.key) == opening.key
        }) else { return nil }
        labels = LampDictionaryIndex.entryLabels(for: words, sources: sources)
        self.index = index
    }

    var place: DictionaryArticlePlace {
        let word = labels[index].word
        return DictionaryArticlePlace(moduleID: word.moduleID, key: word.key)
    }

    func select(_ position: Int) {
        guard labels.indices.contains(position) else { return }
        index = position
    }

    static func == (lhs: DictionaryEntrySelection, rhs: DictionaryEntrySelection) -> Bool { lhs === rhs }
    func hash(into hasher: inout Hasher) { hasher.combine(ObjectIdentifier(self)) }
}

private struct DictionaryEntryChips: View {
    private struct ChipID: Hashable { let index: Int }

    // A horizontal scroll view proposes an unspecified width. Offer each chip
    // the viewport minus the row padding, but reserve only the width it uses.
    private struct ChipLayout: Layout {
        let width: CGFloat

        private var limit: ProposedViewSize {
            ProposedViewSize(width: width > 4 ? width - 4 : nil, height: nil)
        }

        func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
            subviews[0].sizeThatFits(limit)
        }

        func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
            subviews[0].place(at: bounds.origin, anchor: .topLeading, proposal: limit)
        }
    }

    let selection: DictionaryEntrySelection
    let choose: (Int) -> Void
    @State private var width: CGFloat = 0

    var body: some View {
        ScrollViewReader { proxy in
            ScrollView(.horizontal) {
                HStack(spacing: 6) {
                    ForEach(selection.labels.indices.map(ChipID.init), id: \.self) { id in
                        let label = selection.labels[id.index]
                        ChipLayout(width: width) {
                            ViewThatFits(in: .horizontal) {
                                chip(label.label, spoken: label.label, at: id.index).fixedSize()
                                chip(label.compactLabel, spoken: label.label, at: id.index)
                            }
                        }
                    }
                }
                .padding(.horizontal, 2)
            }
            .scrollIndicators(.hidden)
            .onGeometryChange(for: CGFloat.self) { $0.size.width } action: { width = $0 }
            .onChange(of: selection.index) { proxy.scrollTo(ChipID(index: selection.index)) }
            .onChange(of: width, initial: true) {
                proxy.scrollTo(ChipID(index: selection.index), anchor: .center)
            }
            .accessibilityElement(children: .contain)
            .accessibilityLabel("Entries")
        }
    }

    private func chip(_ title: String, spoken: String, at index: Int) -> some View {
        let selected = index == selection.index
        return Button {
            if !selected { choose(index) }
        } label: {
            Text(verbatim: title)
                .font(.subheadline.weight(selected ? .semibold : .regular))
                .lineLimit(1)
                .truncationMode(.middle)
                .foregroundStyle(selected ? Color.primary : LampTheme.caption)
                .padding(.horizontal, 12).padding(.vertical, 7)
                .background {
                    if selected {
                        Capsule().fill(LampTheme.chromeFill)
                            .shadow(color: .black.opacity(0.16), radius: 2, y: 1)
                    }
                }
                .overlay {
                    Capsule().strokeBorder(selected ? LampTheme.caption : LampTheme.rule, lineWidth: selected ? 1 : 0.5)
                }
                .frame(minHeight: 44)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel(spoken)
        .accessibilityIdentifier("lamp.dictionary.chip.\(spoken)")
        #if DEBUG && targetEnvironment(simulator)
        // Let UI tests inspect the visible abbreviation independently of the spoken label.
        .accessibilityValue(Text(verbatim: ProcessInfo.processInfo.arguments.contains("-lamp-study-ui-test") ? title : ""))
        #endif
        .accessibilityAddTraits(selected ? .isSelected : [])
    }
}

/// Keeps the paragraph being read where it is when the open article is read
/// again, as when its pictures come in above. Only then: it moves the page
/// once, as the new copy is drawn, and never otherwise. A page that a finger
/// or a glide is moving is left to it, and what comes in above then pushes
/// the words down.
@MainActor private final class ArticleHold {
    struct Target {
        let index: Int
        let anchor: UnitPoint
    }

    /// The blocks in view, as the scroll view says. A block scrolled away
    /// keeps the last place it had in `frames`.
    var visible: [Int] = []
    /// Where each block is, down from the top of the view.
    var frames: [Int: CGRect] = [:]
    /// The view's, without what the bars cover.
    var size = CGSize.zero
    var isIdle = true

    /// Where to scroll to, for the first block in view that `new` still has.
    /// Nil with the article's head in view, which stays there instead.
    func target(from old: [BookContentBlock], to new: [BookContentBlock]) -> Target? {
        let seen = visible.sorted().compactMap { index in frames[index].map { (index: index, frame: $0) } }
            .filter { $0.frame.maxY > 0 }
        guard isIdle, let top = seen.first, top.index > 0 || top.frame.minY < 0 else { return nil }
        var gone = IndexSet(), added = IndexSet()
        for change in new.difference(from: old) {
            switch change {
            case .remove(let index, _, _): gone.insert(index)
            case .insert(let index, _, _): added.insert(index)
            }
        }
        let kept = Dictionary(uniqueKeysWithValues: zip(
            old.indices.filter { !gone.contains($0) }, new.indices.filter { !added.contains($0) }
        ))
        for (block, frame) in seen {
            guard let index = kept[block] else { continue }
            // The point that is as far along the block as along the view,
            // outside both for a block that starts above the view.
            let room = CGSize(width: size.width - frame.width, height: size.height - frame.height)
            guard room.height != 0 else { continue }
            return Target(index: index, anchor: UnitPoint(
                x: room.width == 0 ? 0.5 : frame.minX / room.width, y: frame.minY / room.height))
        }
        return nil
    }
}

struct DictionaryArticlePageView: View {
    let opening: DictionaryArticlePlace
    let text: LampToolText
    let translationID: String
    let navigate: ((Int) -> Void)?
    let onOpen: (URL, [PreviewItem]) -> OpenURLAction.Result
    let selection: DictionaryEntrySelection?
    let cancelLinks: () -> Void
    let onTitle: ((String) -> Void)?
    let actions: StudyArticleActions?
    let expectedID: LampPinnedItem.ID?
    let closeSheet: (() -> Void)?
    let back: (() -> Void)?
    var user = ModuleDatabase.shared
    var pictures: (LampPictureEdition) -> PictureEditionDownload = PictureEditionDownload.of
    let onSenses: (LampDictionaryResult) -> Void

    /// What is read again: another entry, or this one after the dictionaries changed.
    private struct Reading: Hashable {
        let place: DictionaryArticlePlace
        let revision: Int
    }

    private struct Loaded {
        let reading: Reading
        let page: DictionaryArticlePage?
        /// The same for an entry read again, so the page isn't sent to its top.
        let serial: UUID
        /// Where an entry read again is scrolled to.
        var held: ArticleHold.Target?
        var place: DictionaryArticlePlace { reading.place }
    }

    private var place: DictionaryArticlePlace { selection?.place ?? opening }
    // Only the drag recognizer needs the row's position during scrolling.
    private final class ChipFrame { var rect = CGRect.zero }
    @State private var chipFrame = ChipFrame()
    @State private var hold = ArticleHold()
    @State private var loaded: Loaded?
    @State private var landed: UUID?
    @State private var revision = 0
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
                    article(page, serial: loaded.serial, revision: loaded.reading.revision)
                        .environment(\.openURL, OpenURLAction { onOpen($0, page.document?.references ?? []) })
                } else {
                    VStack {
                        chips
                        ContentUnavailableView("Entry Not Found", systemImage: "book.closed")
                    }
                }
            } else {
                ProgressView()
            }
        }
        .navigationBarTitleDisplayMode(.inline)
        .task(id: Reading(place: place, revision: revision)) { [place, revision] in
            let reading = Reading(place: place, revision: revision)
            guard loaded?.reading != reading else { return }
            let page = try? await DictionaryArticlePages.read(place, fontSize: style.fontSize, user: user)
            guard !Task.isCancelled, place == self.place else { return }
            if let edition = page?.pictureEdition { pictures(edition).isOfferedAgain() }
            var next = Loaded(reading: reading, page: page, serial: UUID())
            if let loaded, loaded.place == place {
                next = Loaded(reading: reading, page: page, serial: loaded.serial, held: hold.target(
                    from: loaded.page?.document?.blocks ?? [], to: page?.document?.blocks ?? []))
            }
            loaded = next
            onTitle?(page?.title ?? place.key.string)
        }
        .onReceive(NotificationCenter.default.publisher(for: .libraryModulesDidChange)) { notice in
            guard DictionariesView.shouldRefresh(for: notice) else { return }
            cancelLinks()
            revision &+= 1
        }
    }

    private func choose(_ index: Int) {
        guard let selection, selection.labels.indices.contains(index), index != selection.index else { return }
        cancelLinks()
        selection.select(index)
    }

    @ViewBuilder private var chips: some View {
        if let selection {
            DictionaryEntryChips(selection: selection, choose: choose)
                .onGeometryChange(for: CGRect.self) { $0.frame(in: .global) } action: { chipFrame.rect = $0 }
        }
    }

    private func article(_ page: DictionaryArticlePage, serial: UUID, revision: Int) -> some View {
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
                            if selection == nil { source }
                            title.id(-1)
                            chips
                        }
                        if let edition = page.pictureEdition {
                            PictureEditionRow(download: pictures(edition))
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
                            // In a stack of its own: the lazy one would take the
                            // inner id for the row's, the same for every row.
                            VStack(spacing: 0) {
                                BookContentBlockView(
                                    index: index, document: document, moduleId: page.entry.moduleID,
                                    mediaByID: page.mediaByID, style: style
                                )
                                .equatable()
                                .environment(\.moduleMediaLookup, page.mediaLookup)
                                // A picture looked for before is looked for again.
                                .id(revision)
                            }
                            .onGeometryChange(for: CGRect.self) { $0.frame(in: .scrollView(axis: .vertical)) } action: {
                                hold.frames[index] = $0
                            }
                            .id(index)
                        }
                    }
                }
                .scrollTargetLayout()
                .padding(.horizontal, 20)
                .padding(.top, expectedID == nil ? 0 : 4)
                .padding(.bottom, 16)
                .textSelection(.enabled)
            }
            .simultaneousGesture(
                DragGesture(minimumDistance: 24, coordinateSpace: .global).onEnded { drag in
                    guard let selection, drag.startLocation.x > 32, !chipFrame.rect.contains(drag.startLocation),
                          abs(drag.translation.width) > max(50, 2 * abs(drag.translation.height)) else { return }
                    choose(selection.index + (drag.translation.width < 0 ? 1 : -1))
                }, isEnabled: selection != nil
            )
            // Inset the content while keeping the scroll edge against the header.
            .contentMargins(.top, expectedID == nil ? 16 : 0, for: .scrollContent)
            .onScrollGeometryChange(for: CGSize.self) { $0.containerSize } action: { hold.size = $1 }
            .onScrollTargetVisibilityChange(idType: Int.self, threshold: 0.001) { hold.visible = $0 }
            .onScrollPhaseChange { hold.isIdle = $1 == .idle }
            .onChange(of: revision) {
                if hold.isIdle, let held = loaded?.held { proxy.scrollTo(held.index, anchor: held.anchor) }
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
        lampSheet(item: module) { dictionary in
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

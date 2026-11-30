//
//  CommentaryFrontMatterView.swift
//  Lamp Bible
//
//  A commentary's front matter, a section a page, drawn with the book
//  reader's views (Documentation/CommentaryFrontMatterPlan.md).
//

import LampCore
import LampModuleKit
import SwiftUI

/// One front-matter section as a page: the sections above it, its title,
/// its blocks, every section below it, and Previous and Next in core's
/// order. A place with no section opens the book's only top-level section,
/// or lists them all where there are several.
///
/// A destination: it presents nothing itself, and hands what a tap opens to
/// its host. Previous and Next step in place, as the book reader's do.
struct CommentaryFrontMatterPageView: View {
    /// The panel's text: its size, typeface and line spacing.
    let text: LampToolText
    /// Another section, opened over this one.
    let onOpen: (CommentaryFrontMatterPlace) -> Void
    /// A passage tapped, with the page's others to step through.
    let onPreview: (PreviewSheetState) -> Void
    let onStrongs: (String) -> Void

    @State private var place: CommentaryFrontMatterPlace
    @State private var loaded: Loaded?
    @State private var loads = 0
    @State private var landedLoad = 0

    init(
        place: CommentaryFrontMatterPlace,
        text: LampToolText,
        onOpen: @escaping (CommentaryFrontMatterPlace) -> Void,
        onPreview: @escaping (PreviewSheetState) -> Void,
        onStrongs: @escaping (String) -> Void
    ) {
        _place = State(initialValue: place)
        self.text = text
        self.onOpen = onOpen
        self.onPreview = onPreview
        self.onStrongs = onStrongs
    }

    /// A load and the request it answers, numbered so a page lands on its
    /// place once, not again each time it comes back on screen.
    private struct Loaded {
        let request: CommentaryFrontMatterRequest
        let load: CommentaryFrontMatterLoad
        let serial: Int
    }

    private var request: CommentaryFrontMatterRequest {
        CommentaryFrontMatterRequest(place: place, fontSize: Double(text.size))
    }

    var body: some View {
        content
            .task(id: request) { await load(request) }
            .navigationTitle(navigationTitle)
            .navigationBarTitleDisplayMode(.inline)
            .environment(\.openURL, OpenURLAction { open($0) })
    }

    @ViewBuilder
    private var content: some View {
        // A step to another section shows it loading rather than leaving
        // the last one to be tapped.
        if let loaded, loaded.request.place == place {
            switch loaded.load {
            case .page(let page):
                pageView(page, loaded: loaded)
            case .top(let contents):
                scrolled {
                    CommentaryFrontMatterList(
                        heading: "Front Matter", contents: contents, below: nil, text: text, onOpen: onOpen
                    )
                }
            case .missing(let contents):
                scrolled { missing(contents) }
            }
        } else {
            ProgressView()
                .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
    }

    private var navigationTitle: String {
        switch loaded?.load {
        case .page(let page)?: page.contents.volumeTitle ?? page.contents.seriesName
        case .top(let contents)?: contents.volumeTitle ?? contents.seriesName
        default: ""
        }
    }

    // MARK: Loading

    /// Reads `request` off the main actor, as a child of this task so a
    /// step that cancels it cancels the read, and applies it only if the
    /// page still asks for it.
    private func load(_ request: CommentaryFrontMatterRequest) async {
        // Back on screen, the page it already holds.
        if loaded?.request == request { return }
        guard let load = await CommentaryFrontMatterPages.read(
            request, bundled: BundledModuleDatabase.shared, user: ModuleDatabase.shared
        ) else { return }
        guard !Task.isCancelled, request == self.request else { return }
        loads += 1
        loaded = Loaded(request: request, load: load, serial: loads)
    }

    // MARK: Drawing

    private func pageView(_ page: CommentaryFrontMatterPage, loaded: Loaded) -> some View {
        ScrollViewReader { proxy in
            ScrollView {
                CommentaryFrontMatterPageBody(
                    page: page, text: text, onOpen: onOpen, onStep: { place = $0 }
                )
                .padding(.horizontal, 20)
                .padding(.top, 16)
                .padding(.bottom, 32)
                .textSelection(.enabled)
            }
            .id(page.section.id)
            .task(id: loaded.serial) {
                // Once a load: coming back on screen leaves the reader
                // where they had scrolled since.
                guard let anchor = loaded.request.place.anchor, loaded.serial != landedLoad else { return }
                await landOnBlock(anchor.block, child: anchor.child, with: proxy) {
                    landedLoad = loaded.serial
                }
            }
        }
    }

    private func scrolled<Content: View>(@ViewBuilder _ content: () -> Content) -> some View {
        ScrollView {
            content()
                .padding(.horizontal, 20)
                .padding(.top, 16)
                .padding(.bottom, 32)
        }
    }

    @ViewBuilder
    private func missing(_ contents: CommentaryFrontMatterContents?) -> some View {
        VStack(alignment: .leading, spacing: 16) {
            ContentUnavailableView(
                contents == nil ? "Commentary Not Installed" : "Section Not Found",
                systemImage: "book.closed",
                description: Text(contents.map {
                    "This section isn't in the front matter of \($0.volumeTitle ?? $0.seriesName)."
                } ?? "The commentary this links to isn't installed.")
            )
            if let contents, !contents.sections.isEmpty {
                CommentaryFrontMatterList(heading: nil, contents: contents, below: nil, text: text, onOpen: onOpen)
            }
        }
    }

    // MARK: Links

    /// A trail title opens its section; a passage its preview, stepping
    /// through the page's other passages; a Strong's number its lexicon.
    /// Another section or book opens nothing yet.
    private func open(_ url: URL) -> OpenURLAction.Result {
        if let index = CommentaryFrontMatterPageBody.trailIndex(in: url) {
            if case .page(let page)? = loaded?.load {
                let trail = page.contents.ancestors(of: page.section.sectionID)
                if trail.indices.contains(index) { onOpen(page.contents.place(of: trail[index])) }
            }
            return .handled
        }
        switch ModuleTextLink(url) {
        case .passage(let sv, let ev, let translationID):
            guard case .page(let page)? = loaded?.load else { return .handled }
            onPreview(Self.preview(
                sv: sv, ev: ev, translationID: translationID.map(TranslationDatabase.shared.held),
                citations: page.citations
            ))
            return .handled
        case .strongs(let key):
            onStrongs(key)
            return .handled
        case .web:
            return .systemAction
        case .footnote, .bookPlace, .commentaryPlace, .writing, .nothing:
            // Front matter has no notes; a place in another section or book
            // waits on the links work.
            return .handled
        }
    }

    /// The preview a passage tapped on a page opens: at its first citation,
    /// with the page's others to step through, as the panel opens a unit's;
    /// a link naming its translation opens on its own, there.
    static func preview(sv: Int, ev: Int?, translationID: String?, citations: [CommentaryBlockCitation]) -> PreviewSheetState {
        let items = citations.enumerated().map { index, citation in
            PreviewItem.verse(
                index: index, verseId: citation.reference, endVerseId: citation.endReference, displayText: citation.text
            )
        }
        let cited = items.first { item in
            guard case .verse(let start, let end, _, _) = item.type else { return false }
            return start == sv && end == ev
        }
        if translationID == nil, let cited {
            return PreviewSheetState(currentItem: cited, allItems: items)
        }
        let item = PreviewItem.verse(index: 0, verseId: sv, endVerseId: ev, displayText: "", translationId: translationID)
        return PreviewSheetState(currentItem: item, allItems: [item])
    }
}

/// What a front-matter page draws, without its scroll view: its trail and
/// title, its blocks, the sections below it and Previous and Next.
struct CommentaryFrontMatterPageBody: View {
    let page: CommentaryFrontMatterPage
    let text: LampToolText
    let onOpen: (CommentaryFrontMatterPlace) -> Void
    /// Previous or Next.
    let onStep: (CommentaryFrontMatterPlace) -> Void
    /// Lazy in a scroll view: one ESVSB section is 78 KB of tables.
    var isLazy = true

    private var style: BookTextStyle { .tool(text) }

    var body: some View {
        if isLazy {
            LazyVStack(alignment: .leading, spacing: style.paragraphSpacing) { rows }
        } else {
            VStack(alignment: .leading, spacing: style.paragraphSpacing) { rows }
        }
    }

    @ViewBuilder
    private var rows: some View {
        let contents = page.contents
        let around = contents.neighbours(of: page.section.sectionID)

        header
            .id(-1)

        ForEach(page.document.blocks.indices, id: \.self) { index in
            BookContentBlockView(
                index: index,
                document: page.document,
                moduleId: contents.moduleID,
                mediaByID: page.mediaByID,
                style: style
            )
            .equatable()
            .id(index)
        }

        if !contents.below(page.section.sectionID).isEmpty {
            CommentaryFrontMatterList(
                heading: nil, contents: contents, below: page.section.sectionID, text: text, onOpen: onOpen
            )
            .padding(.top, page.document.blocks.isEmpty ? 0 : style.fontSize * 0.5)
        }

        if around.previous != nil || around.next != nil {
            HStack(alignment: .top, spacing: 12) {
                stepCard(to: around.previous, isNext: false)
                stepCard(to: around.next, isNext: true)
            }
            .padding(.top, 24)
        }
    }

    /// The sections above, each a link to its own page, then the title.
    private var header: some View {
        let trail = page.contents.ancestors(of: page.section.sectionID)
        return VStack(alignment: .leading, spacing: 6) {
            if !trail.isEmpty {
                Text(Self.trailText(trail))
                    .font(.system(size: max(11, text.size - 5), weight: .semibold))
                    .foregroundStyle(LampTheme.caption)
                    .fixedSize(horizontal: false, vertical: true)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
            Text(page.section.title)
                .font(style.font(1.35, weight: .bold))
                .fixedSize(horizontal: false, vertical: true)
                .frame(maxWidth: .infinity, alignment: .leading)
                .accessibilityAddTraits(.isHeader)
        }
        .padding(.bottom, style.fontSize * 0.25)
    }

    private static let trailScheme = "lamp-front-matter-trail"

    /// The trail as one wrapping line, each title a link to its section by
    /// its place in `trail`.
    static func trailText(_ trail: [LampCommentaryFrontMatterSection]) -> AttributedString {
        var line = AttributedString()
        for (index, section) in trail.enumerated() {
            if index > 0 { line += AttributedString("  ›  ") }
            var title = AttributedString(section.title.uppercased())
            title.link = URL(string: "\(trailScheme)://section/\(index)")
            line += title
        }
        return line
    }

    /// Which of the trail's sections a link of `trailText` names; nil for
    /// any other link.
    static func trailIndex(in url: URL) -> Int? {
        guard url.scheme == trailScheme, url.host == "section" else { return nil }
        return Int(url.lastPathComponent)
    }

    @ViewBuilder
    private func stepCard(to section: LampCommentaryFrontMatterSection?, isNext: Bool) -> some View {
        if let section {
            Button {
                onStep(page.contents.place(of: section))
            } label: {
                VStack(alignment: isNext ? .trailing : .leading, spacing: 5) {
                    HStack(spacing: 4) {
                        if !isNext { Image(systemName: "chevron.left") }
                        Text(isNext ? "Next" : "Previous")
                        if isNext { Image(systemName: "chevron.right") }
                    }
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(.tint)
                    Text(section.title)
                        .font(.subheadline.weight(.semibold))
                        .foregroundStyle(.primary)
                        .multilineTextAlignment(isNext ? .trailing : .leading)
                        .lineLimit(3)
                }
                .frame(maxWidth: .infinity, alignment: isNext ? .trailing : .leading)
                .padding(14)
                .background(.fill.tertiary, in: RoundedRectangle(cornerRadius: 14))
                .contentShape(RoundedRectangle(cornerRadius: 14))
            }
            .buttonStyle(.plain)
            .accessibilityLabel("\(isNext ? "Next" : "Previous") section, \(section.title)")
        } else {
            Color.clear.frame(maxWidth: .infinity, maxHeight: 1)
        }
    }
}

/// Sections as a list, each opening its page: those under one section,
/// indented by how far below it, or every section by how far below the top.
struct CommentaryFrontMatterList: View {
    let heading: String?
    let contents: CommentaryFrontMatterContents
    /// nil: every section.
    let below: String?
    let text: LampToolText
    let onOpen: (CommentaryFrontMatterPlace) -> Void

    /// A section in the list, and how far below the list's top it is.
    struct Entry: Identifiable {
        let section: LampCommentaryFrontMatterSection
        let level: Int
        var id: String { section.id }
        /// How many steps it is indented: its level, up to `maxIndent`, so a
        /// section nested deep keeps room for its title (found by Codex).
        var indent: Int { min(level, Self.maxIndent) }
        static let maxIndent = 4
    }

    static func entries(_ contents: CommentaryFrontMatterContents, below sectionID: String?) -> [Entry] {
        let base = sectionID.map { contents.ancestors(of: $0).count + 1 } ?? 0
        return contents.below(sectionID).map { section in
            Entry(section: section, level: max(0, contents.ancestors(of: section.sectionID).count - base))
        }
    }

    private var style: BookTextStyle { .tool(text) }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            if let heading {
                Text(heading)
                    .font(style.font(1.35, weight: .bold))
                    .accessibilityAddTraits(.isHeader)
                    .padding(.bottom, style.fontSize * 0.75)
            }
            Divider()
            ForEach(Self.entries(contents, below: below)) { entry in
                let indent = CGFloat(entry.indent) * style.fontSize * 1.1
                Button {
                    onOpen(contents.place(of: entry.section))
                } label: {
                    HStack {
                        Text(entry.section.title)
                            .font(style.font(entry.level == 0 ? 1 : 0.94))
                            .multilineTextAlignment(.leading)
                            .fixedSize(horizontal: false, vertical: true)
                        Spacer(minLength: 8)
                        Image(systemName: "chevron.forward")
                            .font(.footnote.weight(.semibold))
                            .foregroundStyle(.tertiary)
                    }
                    .padding(.vertical, 11)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .padding(.leading, indent)
                Divider()
                    .padding(.leading, indent)
            }
        }
    }
}

/// The front matter in a sheet of its own, until the panel's link sheet
/// takes its pages: a stack of sections from `root`, and the verse preview
/// and lexicon over it as the panel presents them.
struct CommentaryFrontMatterSheet: View {
    let root: CommentaryFrontMatterPlace
    let translationID: String
    var onNavigateToVerse: ((Int) -> Void)? = nil

    @Environment(\.dismiss) private var dismiss
    @State private var path: [CommentaryFrontMatterPlace] = []
    @State private var preview: PreviewSheetState?
    @State private var strongsKey: String?
    /// Read once: the settings can't be changed under a sheet.
    private let text = LampToolText.current

    var body: some View {
        NavigationStack(path: $path) {
            page(root)
                .navigationDestination(for: CommentaryFrontMatterPlace.self) { place in
                    page(place)
                }
        }
        .sheet(item: $preview) { _ in
            PreviewSheet(
                state: $preview,
                translationId: translationID,
                onNavigateToVerse: onNavigateToVerse.map { navigate in
                    { verse in
                        preview = nil
                        dismiss()
                        navigate(verse)
                    }
                }
            )
        }
        .sheet(item: Binding(
            get: { strongsKey.map { CommentaryStrongsSheetItem(key: $0) } },
            set: { strongsKey = $0?.key }
        )) { item in
            LexiconSheetView(
                word: "",
                strongs: [item.key],
                morphology: nil,
                translationId: translationID,
                onNavigateToVerse: onNavigateToVerse.map { navigate in
                    { verse in
                        strongsKey = nil
                        dismiss()
                        navigate(verse)
                    }
                }
            )
            .presentationDetents([.fraction(0.325), .medium, .large])
            .presentationDragIndicator(.visible)
            .presentationContentInteraction(.scrolls)
        }
    }

    private func page(_ place: CommentaryFrontMatterPlace) -> some View {
        CommentaryFrontMatterPageView(
            place: place,
            text: text,
            onOpen: { path.append($0) },
            onPreview: { preview = $0 },
            onStrongs: { strongsKey = $0 }
        )
        .id(place)
        .toolbar {
            ToolbarItem(placement: .topBarTrailing) {
                Button("Close") { dismiss() }
            }
        }
    }
}

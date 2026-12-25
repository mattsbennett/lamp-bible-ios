//
//  CommentaryLinkSheet.swift
//  Lamp Bible
//
//  What a commentary link opens over the screen it was tapped on (P4 of
//  core's RichModulesPlan step 6.7; Documentation/CommentaryLinksPlan.md):
//  the note, or a section of a volume's front matter (P3,
//  Documentation/CommentaryFrontMatterPlan.md), in a stack a link inside
//  it pushes onto, so Back returns to the page that linked.
//

import LampCore
import LampModuleKit
import SwiftUI

/// A page of the link sheet: what a commentary link opened.
enum CommentaryLinkPage: Hashable, Identifiable {
    case note(CommentaryNotePage)
    /// A section of a volume's front matter, or from its top: the panel's
    /// entry opens one.
    case frontMatter(CommentaryFrontMatterPlace)

    var id: Self { self }

    /// Whether a link to `other` leads where this one did, each opening of a
    /// note being a page of its own.
    func opensSame(as other: Self) -> Bool {
        guard case .note(let one) = self, case .note(let two) = other else { return self == other }
        return LampExactID.same(one.note.unit.id, two.note.unit.id) && one.note.anchor == two.note.anchor
    }
}

/// A note a link opened, as a page of the sheet. Each opening is a page of
/// its own, so a note linked twice is two pages to go Back through.
struct CommentaryNotePage: Hashable {
    let note: CommentaryLinkedNote
    /// The volume's abbreviations, decoded once rather than on each draw.
    let abbreviations: [CommentaryAbbreviation]?
    private let serial = UUID()

    init(_ note: CommentaryLinkedNote) {
        self.note = note
        abbreviations = note.book.abbreviations
    }

    static func == (lhs: Self, rhs: Self) -> Bool { lhs.serial == rhs.serial }
    func hash(into hasher: inout Hasher) { hasher.combine(serial) }
}

extension CommentaryLinkOpening {
    /// The sheet's page it opens; nil for a passage, which opens in the
    /// host's verse preview, for a missing section, and for nothing.
    var page: CommentaryLinkPage? {
        switch self {
        case .note(let note): .note(CommentaryNotePage(note))
        case .frontMatter(let place): .frontMatter(place)
        case .passage, .missingSection, .nothing: nil
        }
    }

    /// P1's alert, for a front-matter section the installed volume lacks.
    var alert: BookPlaceAlert? {
        guard case .missingSection(let name) = self else { return nil }
        return .missingSection(in: name)
    }

    /// A passage a commentary place opened, as a verse preview shows it:
    /// naming no translation, so a host whose previews take Lamp's numbering
    /// (`PreviewSheet.namedByLamp`) shows it where the reader's translation
    /// has it, a psalm's title at its verse 0 where there is one.
    static func passagePreview(_ reference: Int, through endReference: Int?) -> PreviewSheetState {
        let item = PreviewItem.verse(index: 0, verseId: reference, endVerseId: endReference, displayText: "")
        return PreviewSheetState(currentItem: item, allItems: [item])
    }
}

/// The sheet a commentary link opens: a stack from `root`, each link in a
/// page opening over it as a page of its own, and the verse preview and
/// lexicon over it all. Presented by the panel (for a link, and for its
/// front-matter entry), the book reader and its footnote sheet alike; it
/// knows nothing of which.
struct CommentaryLinkSheet: View {
    let root: CommentaryLinkPage
    /// The translation previews show.
    let translationID: String
    /// The translation the window's reader shows, where a preview's arrow
    /// opens it, where the host knows it.
    var readerTranslationID: String? = nil
    /// Opens the reader at a verse, once the sheet is closed.
    var onNavigateToVerse: ((Int) -> Void)? = nil

    @Environment(\.dismiss) private var dismiss
    @Environment(\.leaveStudySheet) private var leaveStudySheet
    /// The translation this window's reader shows, as the reader keeps it:
    /// where the note's arrow lands when the host doesn't say.
    @SceneStorage("readerTranslationId") private var sceneReaderTranslationID: String = ""
    // What the note's arrow sets: the panel shown, on the note's commentary.
    @AppStorage("selectedCommentarySeries") private var panelSeries: String = ""
    @AppStorage("notesPanelVisible") private var panelVisible: Bool = false
    @State private var path: [CommentaryLinkPage] = []
    @State private var preview: PreviewSheetState?
    @State private var strongsKey: String?
    @Environment(\.readerLexicon) private var readerLexicon

    private func openStrongs(_ key: String) {
        let exit = leaveStudySheet ?? StudySheetExit { dismiss() }
        readerLexicon.open(.strongs(key, translationID: translationID), leaving: exit) { strongsKey = key }
    }

    @State private var footnote: CommentaryFootnote?
    @State private var places = ModulePlaceOpener()
    @State private var articlePlace: DictionaryArticlePlace?
    /// A book a link opened, over the sheet.
    @State private var linkedBook: BookLinkedBook?
    /// A link's place that isn't here.
    @State private var placeAlert: BookPlaceAlert?
    /// Read once: the settings can't be changed under a sheet.
    private let text = LampToolText.current

    var body: some View {
        NavigationStack(path: $path) {
            page(root)
                .navigationDestination(for: CommentaryLinkPage.self) { page($0) }
        }
        .dictionaryArticleSheet(
            $articlePlace, translationID: translationID, readerTranslationID: arrowTranslationID,
            onNavigateToVerse: onNavigateToVerse.map { navigate in
                { verse in
                    articlePlace = nil
                    dismiss()
                    navigate(verse)
                }
            }
        )
        .environment(\.leaveStudySheet, leaveStudySheet ?? StudySheetExit { dismiss() })
        .lampSheet(item: $preview) { _ in
            PreviewSheet(
                state: $preview,
                translationId: translationID,
                onNavigateToVerse: onNavigateToVerse.map { navigate in
                    { verse in
                        preview = nil
                        dismiss()
                        navigate(verse)
                    }
                },
                // A commentary names its passages in the English scheme.
                namedByLamp: true,
                readerTranslationId: readerTranslationID
            )
        }
        .lampSheet(item: Binding(
            get: { strongsKey.map { CommentaryStrongsSheetItem(key: $0) } },
            set: { strongsKey = $0?.key }
        )) { item in
            LexiconSheetView(
                lookup: .strongs(item.key, translationID: translationID),
                translationId: translationID,
                onNavigateToVerse: onNavigateToVerse.map { navigate in
                    { verse in
                        strongsKey = nil
                        dismiss()
                        navigate(verse)
                    }
                },
                readerTranslationId: arrowTranslationID
            )
            .environment(\.leaveStudySheet, leaveStudySheet ?? StudySheetExit { dismiss() })
            .presentationDetents([.fraction(0.325), .medium, .large])
            .presentationDragIndicator(.visible)
            .presentationContentInteraction(.scrolls)
        }
        .lampSheet(item: $footnote) { footnote in
            CommentaryFootnoteSheet(footnote: footnote, text: text) { sv, ev in
                self.footnote = nil
                preview = CommentaryLinkOpening.passagePreview(sv, through: ev)
            } onStrongs: { key in
                self.footnote = nil
                openStrongs(key)
            }
        }
        // As the library opens a book: full screen, so pulling a section's
        // top down doesn't close it.
        .lampCover(item: $linkedBook) { linked in
            BookModuleView(moduleId: linked.moduleID, initialPlace: linked.place)
        }
        .bookPlaceAlert($placeAlert)
        .onChange(of: path) { places.cancel() }
        .onDisappear { places.cancel() }
    }

    @ViewBuilder
    private func page(_ page: CommentaryLinkPage) -> some View {
        Group {
            switch page {
            case .note(let note):
                CommentaryNotePageView(
                    page: note,
                    text: text,
                    readerTranslationID: arrowTranslationID,
                    onOpenInReader: onNavigateToVerse == nil ? nil : { openInReader(note.note, at: $0) },
                    onPreview: { preview = $0 },
                    onStrongs: openStrongs,
                    onFootnote: { footnote = $0 },
                    onCommentaryPlace: open,
                    onBookPlace: openBook,
                    dictionaryLanding: dictionaryLanding,
                    hostPlaces: places
                )
            case .frontMatter(let place):
                CommentaryFrontMatterPageView(
                    place: place,
                    text: text,
                    onOpen: { path.append(.frontMatter($0)) },
                    onPreview: { preview = $0 },
                    onStrongs: openStrongs,
                    onCommentaryPlace: open,
                    onBookPlace: openBook,
                    dictionaryLanding: dictionaryLanding,
                    hostPlaces: places
                )
                .id(place)
            }
        }
        .toolbar {
            // As the verse preview closes: an ✕ before the title, with the
            // arrow after it.
            ToolbarItem(placement: .cancellationAction) {
                Button("Close", systemImage: "xmark") { dismiss() }
                    .labelStyle(.iconOnly)
            }
        }
    }

    /// The translation the note's arrow opens the reader in: the host's word
    /// for it, else the window's reader's, else the previews'.
    private var arrowTranslationID: String? {
        PreviewSheet.departureTranslation(host: readerTranslationID, window: sceneReaderTranslationID, preview: translationID)
    }

    /// The note's arrow: the panel shown on the note's commentary, landed on
    /// the row drawing it once the reader is at `start`, where the note's
    /// passage opens in the reader's translation: in the reader's chapter
    /// where it holds the note, else on the note's own page.
    private func openInReader(_ note: CommentaryLinkedNote, at start: Int) {
        guard let navigate = onNavigateToVerse, let series = note.book.seriesFull else { return }
        PhoneStudyPane.shared.followCommentarySeries()
        panelSeries = series
        PhoneStudyPane.shared.mode = .commentary
        panelVisible = true
        CommentaryLandings.shared.land(note, readerStart: start)
        dismiss()
        navigate(start)
    }

    /// Whether the sheet still shows the page a link was tapped on, `origin`
    /// being its path then: what the link opens is pushed over that page or
    /// not at all (found by Codex).
    static func isStill(on origin: [CommentaryLinkPage], _ path: [CommentaryLinkPage]) -> Bool {
        origin == path
    }

    /// Capture the page at the tap, before the entry is checked off main.
    private func dictionaryLanding() -> (LampApplicationLink) -> Void {
        let origin = path
        return { link in
            guard Self.isStill(on: origin, path) else { return }
            articlePlace = DictionaryArticlePlace(link)
        }
    }

    /// A place in a book tapped in a page: the book over the sheet, or the
    /// alert saying what isn't there.
    private func openBook(_ place: BookPlaceLink) {
        places.books.open(place) { opening in
            switch opening {
            case .book(let linked): linkedBook = linked
            case .alert(let alert): placeAlert = alert
            }
        }
    }

    /// A commentary place tapped in a page: its note or front-matter section
    /// over the page, its passage in the preview, a section not there said
    /// to be missing.
    private func open(_ link: LampApplicationLink) {
        let origin = path
        places.commentaries.open(link, fontSize: Double(text.size)) { opening in
            // Read off main: the reader may have gone Back, or on, since.
            guard Self.isStill(on: origin, path) else { return }
            if let page = opening.page {
                path.append(page)
            } else if let alert = opening.alert {
                placeAlert = alert
            } else if case .passage(let reference, let endReference) = opening {
                preview = CommentaryLinkOpening.passagePreview(reference, through: endReference)
            }
        }
    }
}

/// A note as a page: the outline above it, then the unit as the panel draws
/// it, landed once on the block the link's anchor names.
struct CommentaryNotePageView: View {
    let page: CommentaryNotePage
    let text: LampToolText
    /// The translation the arrow opens the reader in.
    var readerTranslationID: String? = nil
    /// The arrow: the reader at the verse where the note's passage opens,
    /// and the panel on the note. Nil for no arrow.
    var onOpenInReader: ((Int) -> Void)? = nil
    /// A passage tapped, with the note's others to step through.
    let onPreview: (PreviewSheetState) -> Void
    let onStrongs: (String) -> Void
    let onFootnote: (CommentaryFootnote) -> Void
    let onCommentaryPlace: (LampApplicationLink) -> Void
    let onBookPlace: (BookPlaceLink) -> Void
    let dictionaryLanding: () -> (LampApplicationLink) -> Void
    let hostPlaces: ModulePlaceOpener

    @State private var landed = false
    /// Where the arrow takes the reader, read for the key it was read for;
    /// a start of nil is nowhere, and hides it.
    @State private var readerStart: (key: ReaderStartKey, start: Int?)?

    private var note: CommentaryLinkedNote { page.note }

    /// The note's passage, in the translation the arrow opens.
    struct ReaderStartKey: Equatable {
        let reference: Int
        let endReference: Int?
        let translationID: String
    }

    /// Nil where there is no arrow: no reader to open, no translation, or a
    /// note in a volume naming no series, which the panel can't show.
    private var readerStartKey: ReaderStartKey? {
        guard onOpenInReader != nil, note.book.seriesFull != nil, let readerTranslationID else { return nil }
        return ReaderStartKey(
            reference: note.unit.startReference, endReference: note.unit.endReference, translationID: readerTranslationID
        )
    }

    /// The arrow's verse, once read; nil hides the arrow.
    private var arrowStart: Int? {
        guard let key = readerStartKey, let readerStart, readerStart.key == key else { return nil }
        return readerStart.start
    }

    /// Reads where the note's passage opens in the reader's translation,
    /// off the main actor, as a child of the view's task, kept only for the
    /// key it was read for.
    private func loadReaderStart() async {
        guard let key = readerStartKey else { return }
        let start = await Self.readReaderStart(key)
        guard !Task.isCancelled, key == readerStartKey else { return }
        readerStart = (key, start)
    }

    /// A commentary names its passages in the English scheme.
    @concurrent nonisolated private static func readReaderStart(_ key: ReaderStartKey) async -> Int? {
        ReaderPlaces.opens(key.reference, through: key.endReference, in: key.translationID)?.start
    }

    var body: some View {
        ScrollViewReader { proxy in
            ScrollView {
                CommentaryNoteBody(
                    page: page,
                    text: text,
                    onPreview: onPreview,
                    onStrongs: onStrongs,
                    onFootnote: onFootnote,
                    onCommentaryPlace: onCommentaryPlace,
                    onBookPlace: onBookPlace,
                    dictionaryLanding: dictionaryLanding,
                    hostPlaces: hostPlaces
                )
                .padding(.horizontal, 20)
                .padding(.top, 16)
                .padding(.bottom, 32)
                .textSelection(.enabled)
            }
            .task {
                // Once: coming back on screen from a page over it leaves the
                // reader where they had scrolled since.
                guard !landed, let anchor = note.anchor else { return }
                await landOnBlock(anchor.block, child: anchor.child, with: proxy) { landed = true }
            }
        }
        .navigationTitle(note.book.seriesFull ?? note.book.title ?? note.book.moduleId)
        .navigationBarTitleDisplayMode(.inline)
        .lampNavigationSubtitle(subtitle)
        .task(id: readerStartKey) { await loadReaderStart() }
        .toolbar {
            if let start = arrowStart, let onOpenInReader {
                ToolbarItem(placement: .primaryAction) {
                    Button("Open in Reader", systemImage: "arrow.up.right") { onOpenInReader(start) }
                        .labelStyle(.iconOnly)
                }
            }
        }
    }

    /// The volume and the chapter the note is filed under: "John 2".
    private var subtitle: String {
        [note.book.title, note.unit.chapterNumber.map(String.init)].compactMap { $0 }.joined(separator: " ")
    }
}

/// What a note's page draws, without its scroll view: the outline trail,
/// then the unit.
struct CommentaryNoteBody: View {
    let page: CommentaryNotePage
    let text: LampToolText
    let onPreview: (PreviewSheetState) -> Void
    let onStrongs: (String) -> Void
    let onFootnote: (CommentaryFootnote) -> Void
    let onCommentaryPlace: (LampApplicationLink) -> Void
    let onBookPlace: (BookPlaceLink) -> Void
    let dictionaryLanding: () -> (LampApplicationLink) -> Void
    let hostPlaces: ModulePlaceOpener

    private var note: CommentaryLinkedNote { page.note }

    /// The passages the note's blocks cite, in the order drawn.
    private var citations: [CommentaryBlockCitation] {
        note.drawn.parts.flatMap { part -> [CommentaryBlockCitation] in
            if case .blocks(_, let citations) = part { return citations }
            return []
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            if !note.trail.isEmpty {
                Text(note.trail.joined(separator: "  ›  ").uppercased())
                    .font(.system(size: max(11, text.size - 5), weight: .semibold))
                    .tracking(0.5)
                    .foregroundStyle(LampTheme.caption)
                    .fixedSize(horizontal: false, vertical: true)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .accessibilityLabel(note.trail.joined(separator: ", "))
                    .accessibilityAddTraits(.isHeader)
            }
            CommentaryUnitView(
                unit: note.drawn,
                abbreviations: page.abbreviations,
                style: .tool(text),
                blockStyle: .tool(text),
                onScriptureTap: { sv, ev in
                    onPreview(CommentaryLinkOpening.passagePreview(sv, through: ev))
                },
                onStrongsTap: onStrongs,
                onFootnoteTap: { _, footnote in onFootnote(footnote) },
                onPassageTap: { sv, ev, translationID in
                    onPreview(CommentaryFrontMatterPageView.preview(
                        sv: sv, ev: ev, translationID: translationID, citations: citations
                    ))
                },
                onCommentaryPlace: onCommentaryPlace,
                onBookPlace: onBookPlace,
                dictionaryLanding: dictionaryLanding,
                hostPlaces: hostPlaces
            )
        }
    }
}

/// One of a commentary unit's notes, over the note sheet.
struct CommentaryFootnoteSheet: View {
    let footnote: CommentaryFootnote
    let text: LampToolText
    let onPassage: (Int, Int?) -> Void
    let onStrongs: (String) -> Void

    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationStack {
            ScrollView {
                AnnotatedTextView(
                    footnote.content,
                    style: .tool(text),
                    onScriptureTap: onPassage,
                    onStrongsTap: onStrongs
                )
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding()
            }
            .navigationTitle("Footnote \(footnote.id)")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Close", systemImage: "xmark") { dismiss() }
                        .labelStyle(.iconOnly)
                }
            }
        }
        .presentationDetents([.fraction(0.325), .medium, .large])
        .presentationDragIndicator(.visible)
        .presentationContentInteraction(.scrolls)
    }
}

extension View {
    /// P1's alert for a link's place that isn't here: its book, or its
    /// section.
    func bookPlaceAlert(_ alert: Binding<BookPlaceAlert?>) -> some View {
        self.alert(
            alert.wrappedValue?.title ?? "",
            isPresented: Binding(get: { alert.wrappedValue != nil }, set: { if !$0 { alert.wrappedValue = nil } }),
            presenting: alert.wrappedValue
        ) { _ in
            Button("OK", role: .cancel) {}
        } message: { shown in
            Text(shown.message)
        }
    }
}

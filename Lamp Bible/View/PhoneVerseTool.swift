import LampCore
import LampModuleKit
import SwiftUI

/// One reader and its pane share the same read, including partial chapters
/// and readings that span chapters. A replacement can keep every verse ID.
@MainActor @Observable
final class PhoneVerseSource {
    enum Content {
        case loading, unavailable
        case passage(LampExactID, ReaderView.LoadedVerses)
    }

    private(set) var content = Content.loading
    private var revision = 0
    var selected: Int?
    private var readingLine: Int?
    var showStrongsHints = false
    var destination: Int?
    /// What this reader scrolls in, for a scroll of its own.
    @ObservationIgnored weak var scrollView: UIScrollView?
    /// A note is open to write in, or a sheet shows notes or asks about one,
    /// in this reader's own panel.
    var isNoteOpen = false
    /// The place while the page is at another chapter, for the note's sake.
    @ObservationIgnored private var placeKept: Int?

    func clearSelection() {
        if selected != nil { selected = nil }
    }

    func read(_ verse: Int, linked: Bool) {
        guard case .passage = content else { return }
        if linked { clearSelection() }
        if readingLine != verse { readingLine = verse }
    }

    func settled() {
        readingLine = nil
    }

    /// Whether the verse a scroll ended at waits for the open note to close
    /// before it becomes the place. A place in another chapter would load
    /// that chapter's notes, closing the one being written.
    func keepsPlace(_ place: Int, from verse: Int) -> Bool {
        placeKept = isNoteOpen && verse / 1_000 != place / 1_000 ? place : nil
        guard placeKept != nil else { return false }
        readingLine = verse
        return true
    }

    /// The verse the page is at once the note has closed, if it waited and
    /// the reader hasn't gone anywhere else since.
    func verseWaiting(at place: Int) -> Int? {
        defer { placeKept = nil }
        return placeKept == place ? readingLine : nil
    }

    func begin(translationID: String, refreshing: Bool) {
        if refreshing, case .passage(let id, _) = content, id == LampExactID(translationID) { return }
        content = .loading
        readingLine = nil
        selected = nil
    }

    func failed() {
        // A failed refresh leaves the reader's previous text on screen.
        if case .loading = content { content = .unavailable }
    }

    func publish(_ loaded: ReaderView.LoadedVerses, translationID: String) {
        revision &+= 1
        content = .passage(LampExactID(translationID), loaded)
    }

    func request(visible: Int, canonical: Bool) -> PhoneVerseRequest? {
        guard case .passage(let translation, _) = content else { return nil }
        return PhoneVerseRequest(translation: translation, reference: selected ?? readingLine ?? visible,
                                 revision: revision, canonical: canonical)
    }
}

/// Hands on the verse the page was left at, for the reader to take as the
/// place, once the panel is done with the note that kept it, or as the
/// reader goes with the note still open.
struct PlaceAfterNote: ViewModifier {
    let source: PhoneVerseSource
    /// Read as it's needed: a link can put another reader here, and its
    /// verse is the place by the time this one goes.
    let place: () -> Int
    /// A link's reader is here instead, at a verse of its own, which can be
    /// the very one this reader kept.
    let isReplaced: () -> Bool
    let take: (Int) -> Void
    let leave: (Int) -> Void

    func body(content: Content) -> some View {
        content
            .onChange(of: source.isNoteOpen) { _, isOpen in
                if !isOpen, let verse = source.verseWaiting(at: place()) { take(verse) }
            }
            .onDisappear {
                if !isReplaced(), let verse = source.verseWaiting(at: place()) { leave(verse) }
            }
    }
}

struct PhoneVerseRequest: Hashable, Sendable {
    let translation: LampExactID
    /// Full book, chapter and verse, including verse zero.
    let reference: Int
    let revision: Int
    let canonical: Bool

    struct Notes {
        let request: PhoneVerseRequest
        let footnotes: [LampVerseFootnote]
    }

    struct Display {
        let groups: [LampVerseStudy.Group]
        let noteRequest: PhoneVerseRequest?
        var loading: Bool { groups.isEmpty && noteRequest != nil }
    }

    /// The phone's text tags omit passage ranges, so decode the stored
    /// annotations for just the verse the pane follows.
    func display(in passage: ReaderView.LoadedVerses, loaded: Notes?) -> Display? {
        guard let row = passage.verses.first(where: { $0.ref == reference }) else { return nil }
        let verse = LampVerse(
            id: row.ref, number: row.verse, text: row.text, beginsParagraph: row.paragraph,
            annotations: LampVerseAnnotation.decode(annotationsJSON: row.annotationsJson, verseText: row.text),
            hasFootnotes: row.footnotesJson != nil
        )
        let study = LampVerseStudy(
            bookName: passage.bookNames[row.book] ?? LampBibleReferenceFormatter.bookName(row.book),
            chapterNumber: row.chapter, verse: verse, canonicalCrossReferenceOrder: canonical
        )
        let current = loaded?.request == self ? loaded : nil
        let groups = study.groups(footnotes: current?.footnotes ?? [])
        return Display(groups: groups, noteRequest: verse.hasFootnotes && current == nil ? self : nil)
    }

    func notes(in passage: ReaderView.LoadedVerses) -> Notes {
        let data = passage.apparatus[reference]
        let matches = data.map { LampExactID.same($0.translationID, translation.string) } ?? false
        return Notes(request: self, footnotes: matches ? data?.footnotes ?? [] : [])
    }

    static func lookup(_ annotation: LampVerseAnnotation) -> PhoneWordLookup? {
        word(annotation).map { PhoneWordLookup(word: $0) }
    }

    static func word(_ annotation: LampVerseAnnotation) -> AnnotatedWord? {
        guard let strongs = annotation.strongs, !strongs.isEmpty else { return nil }
        let keys = LampStrongsKey.readerLookupKeys([strongs])
        let lookup = keys.isEmpty ? [strongs] : keys
        return AnnotatedWord(
            text: annotation.text ?? annotation.lemma ?? strongs, strongs: lookup,
            morphology: annotation.morphology, isAnnotated: true, gloss: annotation.gloss,
            subKeys: lookup.compactMap { LampSubMeaning.key(for: $0, strongs: strongs, subKey: annotation.subKey) }
        )
    }

    func passages(_ group: LampVerseStudy.Group) -> [LampTranslationPassage] {
        group.scripture.compactMap { annotation in
            guard let start = annotation.startReference else { return nil }
            return LampTranslationPassage(translationID: translation.string, startReference: start,
                                          endReference: annotation.endReference)
        }
    }
}

struct PhoneVerseTool: View {
    let source: PhoneVerseSource
    let visible: Int
    let text: LampToolText
    let openWord: (PhoneWordLookup) -> Void
    let openPassage: (Int) -> Void
    @AppStorage("reader.crossReferences.canonicalOrder") private var canonical = false
    @Environment(\.panelObscuredBottom) private var bottom
    @State private var loaded: PhoneVerseRequest.Notes?
    @State private var preview: PreviewSheetState?
    private static let top = "lamp.verse.top"

    var body: some View {
        let request = source.request(visible: visible, canonical: canonical)
        ZStack {
            if let request, case .passage(_, let passage) = source.content,
               let display = request.display(in: passage, loaded: loaded) {
                ScrollViewReader { proxy in
                    ScrollView {
                        VStack(alignment: .leading, spacing: 14) {
                            ForEach(display.groups) { group in
                                verse(group, request: request)
                            }
                        }
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(.horizontal, 20)
                        .padding(.vertical, 12)
                        .padding(.bottom, bottom)
                        .id(Self.top)
                    }
                    // The scroll view stays mounted across verses, so a new
                    // verse starts at its title rather than the last one's offset.
                    .onChange(of: request.reference) { proxy.scrollTo(Self.top, anchor: .top) }
                }
                .overlay {
                    if display.loading {
                        ProgressView("Loading Verse…").centeredInVisibleSpace()
                    } else if display.groups.isEmpty {
                        ContentUnavailableView("No Verse Notes", systemImage: "text.book.closed",
                            description: Text("This verse has no translation notes, original-language words or cross-references."))
                            .centeredInVisibleSpace()
                    }
                }
                .task(id: display.noteRequest) {
                    guard let key = display.noteRequest, !Task.isCancelled else { return }
                    loaded = key.notes(in: passage)
                }
            } else if case .loading = source.content {
                ProgressView("Loading Verse…").centeredInVisibleSpace()
            } else {
                unavailable.centeredInVisibleSpace()
            }
        }
        .lampSheet(item: $preview) { _ in
            PreviewSheet(state: $preview, translationId: request?.translation.string,
                         onNavigateToVerse: openPassage, namedByLamp: true)
        }
    }

    private var unavailable: some View {
        ContentUnavailableView("Verse Unavailable", systemImage: "exclamationmark.triangle")
    }

    @ViewBuilder
    private func verse(_ group: LampVerseStudy.Group, request: PhoneVerseRequest) -> some View {
        Text(group.title)
            .font(.title3.bold())
            .accessibilityAddTraits(.isHeader)
            .accessibilityIdentifier("lamp.verse.title")
        if !group.footnotes.isEmpty {
            heading("Translation Notes")
            ForEach(Array(group.footnotes.enumerated()), id: \.offset) { index, note in
                VStack(alignment: .leading, spacing: 4) {
                    HStack {
                        Text(note.id).font(.caption.monospaced().weight(.semibold))
                        if let kind = note.kind { Text(kind.capitalized).font(.caption).foregroundStyle(.secondary) }
                    }
                    ReaderNoteContent(
                        note: .init(id: .init(verse: group.id, kind: .footnote, index: index),
                                    content: .footnote(number: index + 1, note), translationID: request.translation.string),
                        translationId: request.translation.string, onNavigateToVerse: openPassage, toolText: text
                    )
                }
            }
        }
        if !group.lexical.isEmpty {
            heading("Original Language")
            VStack(spacing: 0) {
                ForEach(Array(group.lexical.enumerated()), id: \.offset) { index, annotation in
                    if index > 0 { Divider() }
                    if let lookup = PhoneVerseRequest.lookup(annotation) {
                        Button { openWord(lookup) } label: { wordRow(annotation) }
                            .buttonStyle(.plain)
                            .accessibilityIdentifier("lamp.verse.word.\(index)")
                    } else {
                        wordRow(annotation)
                    }
                }
            }
        }
        if !group.scripture.isEmpty {
            heading("Cross-References")
            ReaderPassageRows(passages: request.passages(group), previewState: $preview)
                .font(text.font())
        }
    }

    private func heading(_ title: String) -> some View {
        Text(title).font(.subheadline.weight(.semibold)).foregroundStyle(.secondary)
            .accessibilityAddTraits(.isHeader)
    }

    static func wordColor(_ words: String, fallback: Color = .primary) -> Color {
        words.contains(/[\p{Greek}\p{Hebrew}]/) ? .lampOriginalLanguage : fallback
    }

    private func wordRow(_ annotation: LampVerseAnnotation) -> some View {
        let showNumber = source.showStrongsHints || (annotation.text == nil && annotation.lemma == nil)
        return HStack(alignment: .firstTextBaseline, spacing: 10) {
            if let words = annotation.text, words != annotation.lemma {
                Text(words).font(text.font(weight: .medium))
                    .foregroundStyle(Self.wordColor(words))
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
            VStack(alignment: .leading, spacing: 3) {
                if let lemma = annotation.lemma {
                    Text(lemma).font(.system(size: text.size + 2, design: .serif))
                        .foregroundStyle(Color.lampOriginalLanguage)
                }
                if let gloss = annotation.gloss { Text(gloss).font(text.font()) }
                if let morphology = annotation.morphology {
                    Text(morphology).font(.caption.monospaced()).foregroundStyle(.secondary)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            if let strongs = annotation.strongs, showNumber {
                Text(strongs).font(.subheadline.monospacedDigit()).foregroundStyle(Color.lampOriginalLanguage)
            }
        }
        .fixedSize(horizontal: false, vertical: true)
        .padding(.vertical, 6)
        .frame(minHeight: 44)
        .contentShape(Rectangle())
    }
}

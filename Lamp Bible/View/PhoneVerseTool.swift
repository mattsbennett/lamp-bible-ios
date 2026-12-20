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
    var word: AnnotatedWord?
    var destination: Int?

    func read(_ verse: Int, linked: Bool) {
        guard case .passage = content else { return }
        if linked { selected = nil }
        if readingLine != verse { readingLine = verse }
    }

    func settled() {
        readingLine = nil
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

struct PhoneVerseRequest: Hashable, Sendable {
    let translation: LampExactID
    /// Full book, chapter and verse, including verse zero.
    let reference: Int
    let revision: Int
    let canonical: Bool

    /// Decode only the verse the pane follows. The phone's text tags omit
    /// passage ranges, so give core the stored annotations directly.
    @concurrent nonisolated func study(
        in passage: ReaderView.LoadedVerses, bookName: String? = nil
    ) async -> LampVerseStudy? {
        guard !Task.isCancelled, let row = passage.verses.first(where: { $0.ref == reference }) else { return nil }
        let verse = LampVerse(
            id: row.ref, number: row.verse, text: row.text, beginsParagraph: row.paragraph,
            annotations: LampVerseAnnotation.decode(annotationsJSON: row.annotationsJson, verseText: row.text),
            hasFootnotes: row.footnotesJson != nil
        )
        let name = bookName ?? TranslationDatabase.shared.bookName(row.book, translationId: translation.string)
            ?? LampBibleReferenceFormatter.bookName(row.book)
        return await LampVerseStudy(bookName: name, chapterNumber: row.chapter, verses: [verse],
                                    reference: reference, canonicalCrossReferenceOrder: canonical)
    }

    func groups(_ study: LampVerseStudy, in passage: ReaderView.LoadedVerses) async throws -> [LampVerseStudy.Group] {
        try await study.groups(translationID: translation.string) { id, ref in
            guard let data = passage.apparatus[ref], LampExactID.same(data.translationID, id) else { return [] }
            return data.footnotes
        }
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
    let openWord: (AnnotatedWord) -> Void
    let openPassage: (Int) -> Void
    @AppStorage("reader.crossReferences.canonicalOrder") private var canonical = false
    @Environment(\.panelObscuredBottom) private var bottom
    @State private var loaded: (request: PhoneVerseRequest, groups: [LampVerseStudy.Group], failed: Bool)?
    @State private var preview: PreviewSheetState?

    var body: some View {
        let request = source.request(visible: visible, canonical: canonical)
        ZStack {
            if let request, let loaded, loaded.request == request {
                if loaded.groups.isEmpty && !loaded.failed {
                    ContentUnavailableView("No Verse Notes", systemImage: "text.book.closed",
                        description: Text("This verse has no translation notes, original-language words or cross-references."))
                        .centeredInVisibleSpace()
                } else {
                    ScrollView {
                        VStack(alignment: .leading, spacing: 14) {
                            ForEach(loaded.groups) { group in
                                verse(group, request: request)
                            }
                            if loaded.failed { unavailable }
                        }
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(.horizontal, 20)
                        .padding(.vertical, 12)
                        .padding(.bottom, bottom)
                    }
                    .id(request)
                }
            } else if case .unavailable = source.content {
                unavailable.centeredInVisibleSpace()
            } else {
                ProgressView("Loading Verse…").centeredInVisibleSpace()
            }
        }
        .task(id: request) {
            guard let request, request == source.request(visible: visible, canonical: canonical),
                  case .passage(_, let passage) = source.content else { return }
            let study = await request.study(in: passage)
            guard !Task.isCancelled else { return }
            guard let study else {
                loaded = (request, [], true)
                return
            }
            let early = study.annotationGroups
            if !early.isEmpty { loaded = (request, early, false) }
            do {
                let groups = try await request.groups(study, in: passage)
                guard !Task.isCancelled else { return }
                loaded = (request, groups, false)
            } catch {
                guard !Task.isCancelled else { return }
                loaded = (request, early, true)
            }
        }
        .sheet(item: $preview) { _ in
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
                    if let word = PhoneVerseRequest.word(annotation) {
                        Button { openWord(word) } label: { wordRow(annotation) }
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

    /// A tagged surface form can itself be Greek or Hebrew, even when
    /// the lemma is spelled differently. A word with no lemma or visible
    /// number carries the lexicon link on the translated words alone.
    static func wordColor(_ words: String, onlyLink: Bool) -> Color {
        onlyLink || words.contains(/[\p{Greek}\p{Hebrew}]/) ? .lampOriginalLanguage : .primary
    }

    private func wordRow(_ annotation: LampVerseAnnotation) -> some View {
        let showNumber = source.showStrongsHints || (annotation.text == nil && annotation.lemma == nil)
        let onlyLink = annotation.strongs != nil && annotation.lemma == nil && !showNumber
        return HStack(alignment: .firstTextBaseline, spacing: 10) {
            if let words = annotation.text, words != annotation.lemma {
                Text(words).font(text.font(weight: .medium))
                    .foregroundStyle(Self.wordColor(words, onlyLink: onlyLink))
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

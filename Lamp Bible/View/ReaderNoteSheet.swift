//
//  ReaderNoteSheet.swift
//  Lamp Bible
//
//  The sheet for a footnote or cross-reference opened in the reader.
//

import SwiftUI
import GRDB
import LampCore
import LampModuleKit

enum ReaderMarkerSettings {
    /// Whether the reader draws cross-reference markers among the words.
    /// Footnote markers are always drawn.
    static let showsCrossReferencesKey = "reader.showsCrossReferenceMarkers"
    /// Shown until turned off: the owner's call, both apps alike.
    static let showsCrossReferencesByDefault = true

    /// Whether View Options shows the cross-references toggle: on now the
    /// reader decodes markers (the plan's item 4). Off before it, so no
    /// build offered a switch that changed nothing (found by Codex).
    static let offersCrossReferenceToggle = true
}

/// A marker's note: a footnote's words, or a cross-reference's entry as
/// printed with a row for each passage it names. A row opens the verse
/// preview, every passage in it, each in the translation it names, shown
/// and opened unmapped; its arrow goes on to the reader.
///
/// A footnote draws its styles, passages and links (`ReaderFootnoteText`):
/// a passage opens in the preview, in the translation, unmapped; a link to
/// a commentary opens its note or front matter over the sheet, as the
/// commentary link sheet does, and one to a book opens the book. A link
/// whose module isn't installed is drawn as plain words, found by one read
/// when the sheet opens.
struct ReaderNoteSheet: View {
    /// SwiftUI needs a stable sheet identity. Core's note carries the content,
    /// and the apparatus supplies the translation for the footnote's links.
    struct Item: Identifiable {
        let id: LampReaderNoteLink
        let content: LampReaderOpenedNote
        let translationID: String

        func footnoteText(fontSize: Double, installed: Set<ReaderFootnoteText.LinkedModule>) -> AttributedString? {
            guard case .footnote(_, let footnote) = content else { return nil }
            return ReaderFootnoteText.styled(footnote, translationID: translationID, fontSize: fontSize, installed: installed)
        }
    }

    let note: Item
    /// The reader's translation: the preview's own where a passage names
    /// none.
    let translationId: String?
    /// The preview's arrow: the reader moves to the verse.
    var onNavigateToVerse: ((Int) -> Void)?

    @Environment(\.dismiss) private var dismiss
    /// Where the preview's arrow takes the reader.
    enum Destination: Equatable {
        /// Scrolled to, or its chapter loaded.
        case scroll
        /// Out of the plan reading on screen: the reader leaves plan mode
        /// for it, as a passage picked there does (found by Codex).
        case leavePlan
    }

    static func destination(inPlanReading: Bool, withinReading: Bool) -> Destination {
        inPlanReading && !withinReading ? .leavePlan : .scroll
    }

    /// The preview a passage row opens: every passage of the entry, the one
    /// tapped shown, each named by its own translation.
    static func previewState(for passages: [LampTranslationPassage], opening index: Int) -> PreviewSheetState? {
        let items = passages.enumerated().map { offset, passage in
            PreviewItem.verse(
                index: offset,
                verseId: passage.startReference,
                endVerseId: passage.endReference,
                displayText: passage.displayDescription,
                translationId: passage.translationID
            )
        }
        guard items.indices.contains(index) else { return nil }
        return PreviewSheetState(currentItem: items[index], allItems: items)
    }

    private var kindTitle: String {
        switch note.content {
        case .footnote: return "Footnote"
        case .crossReference: return "Cross-References"
        }
    }

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: 14) {
                    Text(kindTitle.uppercased())
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(.secondary)
                    ReaderNoteContent(note: note, translationId: translationId,
                                      onNavigateToVerse: onNavigateToVerse, toolText: .current)
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding()
            }
            .navigationTitle(LampBibleReferenceFormatter.describeRange(from: note.id.verse, to: note.id.verse))
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button {
                        dismiss()
                    } label: {
                        Image(systemName: "xmark")
                    }
                    .accessibilityLabel("Close")
                }
            }
        }
    }
}

/// Shared by the reader's sheet and the Verse tool, including the destinations
/// of links inside a translation note.
struct ReaderNoteContent: View {
    let note: ReaderNoteSheet.Item
    let translationId: String?
    let onNavigateToVerse: ((Int) -> Void)?
    let toolText: LampToolText
    @State private var previewState: PreviewSheetState?
    /// The modules a footnote's links open places in that are installed,
    /// once read, for the note it was read for; until then its links are
    /// drawn plain.
    @State private var installed: (note: LampReaderNoteLink, modules: Set<ReaderFootnoteText.LinkedModule>)?
    @State private var commentaryLinks = CommentaryLinkOpener()
    @State private var bookPlaces = BookPlaceOpener()
    /// A commentary's note or front matter a link opened, over the sheet.
    @State private var linkPage: CommentaryLinkPage?
    @State private var articlePlace: DictionaryArticlePlace?
    /// A book a link opened.
    @State private var linkedBook: BookLinkedBook?
    /// A link's place that isn't here.
    @State private var placeAlert: BookPlaceAlert?
    @ScaledMetric private var bodySize: Double = 17

    var body: some View {
        VStack(alignment: .leading, spacing: 14) { content }
        .environment(\.openURL, OpenURLAction(handler: open))
        .task(id: note.id) { await loadInstalled() }
        .lampSheet(item: $previewState) { _ in
            // Lamp's numbering only for a commentary's passage, which names
            // no translation: every passage of the note names its own.
            PreviewSheet(
                state: $previewState, translationId: translationId, onNavigateToVerse: onNavigateToVerse,
                namedByLamp: true
            )
        }
        .dictionaryArticleSheet(
            $articlePlace, translationID: translationId, readerTranslationID: translationId, onNavigateToVerse: onNavigateToVerse
        )
        .lampSheet(item: $linkPage) { page in
            CommentaryLinkSheet(
                root: page, translationID: translationId ?? "", readerTranslationID: translationId,
                onNavigateToVerse: onNavigateToVerse
            )
        }
        .lampCover(item: $linkedBook) { linked in
            BookModuleView(moduleId: linked.moduleID, initialPlace: linked.place)
        }
        .bookPlaceAlert($placeAlert)
        .onDisappear {
            commentaryLinks.cancel()
            bookPlaces.cancel()
        }
    }

    /// The footnote's words as drawn, its links to modules not installed
    /// plain.
    private var footnoteText: AttributedString {
        note.footnoteText(
            fontSize: Double(toolText.size),
            installed: installed.flatMap { $0.note == note.id ? $0.modules : nil } ?? []
        ) ?? AttributedString()
    }

    /// Reads which of the footnote's linked modules are installed, off
    /// main, as a child of the view's task; nothing for a note with no
    /// links.
    private func loadInstalled() async {
        guard case .footnote(_, let footnote) = note.content else { return }
        let id = note.id
        let modules = ReaderFootnoteText.linkedModules(in: footnote.resolvedContent)
        guard !modules.isEmpty else { return }
        guard let found = await ReaderFootnoteText.installed(modules), !Task.isCancelled, id == note.id else { return }
        installed = (id, found)
    }

    /// A link tapped in the footnote, read as every module's text reads one
    /// (`ModuleTextLink`): only a web link leaves the app.
    private func open(_ url: URL) -> OpenURLAction.Result {
        // The latest tap wins: a read still running for an earlier link,
        // of either kind, hands nothing back (found by Codex).
        commentaryLinks.cancel()
        bookPlaces.cancel()
        switch ModuleTextLink(url) {
        case .passage(let reference, let endReference, let translationID):
            // The preview resolves renamed translations with its off-main read.
            let item = PreviewItem.verse(
                index: 0, verseId: reference, endVerseId: endReference, displayText: "",
                translationId: translationID
            )
            previewState = PreviewSheetState(currentItem: item, allItems: [item])
        case .dictionaryPlace(let link):
            articlePlace = DictionaryArticlePlace(link)
        case .commentaryPlace(let link):
            commentaryLinks.open(link, fontSize: Double(toolText.size)) { opening in
                if let page = opening.page {
                    linkPage = page
                } else if let alert = opening.alert {
                    placeAlert = alert
                } else if case .passage(let reference, let endReference) = opening {
                    previewState = CommentaryLinkOpening.passagePreview(reference, through: endReference)
                }
            }
        case .bookPlace(let place):
            bookPlaces.open(place) { opening in
                switch opening {
                case .book(let linked): linkedBook = linked
                case .alert(let alert): placeAlert = alert
                }
            }
        case .strongs, .footnote, .writing, .nothing:
            // A translation's note names none of these.
            break
        case .web:
            return .systemAction
        }
        return .handled
    }

    @ViewBuilder
    private var content: some View {
        switch note.content {
        case .footnote:
            BookInlineText(text: footnoteText, bodySize: bodySize)
                .tint(.lampLink)
                .textSelection(.enabled)
        case .crossReference(_, let crossReference):
            if let text = crossReference.text, !text.isEmpty {
                Text(text)
                    .font(.body)
                    .textSelection(.enabled)
            }
            if !crossReference.references.isEmpty {
                ReaderPassageRows(passages: crossReference.references, previewState: $previewState)
            } else if crossReference.text?.isEmpty ?? true {
                Text("No passages are given.")
                    .foregroundStyle(.secondary)
            }
        }
    }
}

struct ReaderPassageRows: View {
    let passages: [LampTranslationPassage]
    @Binding var previewState: PreviewSheetState?

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            ForEach(Array(passages.enumerated()), id: \.offset) { index, passage in
                if index > 0 { Divider() }
                Button {
                    previewState = ReaderNoteSheet.previewState(for: passages, opening: index)
                } label: {
                    HStack {
                        Text(passage.displayDescription)
                            .foregroundStyle(Color.lampLink)
                        Spacer(minLength: 8)
                        Image(systemName: "chevron.right")
                            .font(.system(size: 13, weight: .semibold))
                            .foregroundStyle(.tertiary)
                            .accessibilityHidden(true)
                    }
                    .padding(.vertical, 12)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
            }
        }
    }
}

/// A translation footnote's words as the note sheet draws them: core's
/// resolved text (`LampVerseFootnote.resolvedContent`: italic, bold, small
/// capitals, passages and links) set by the book styler, its passages
/// opening in the translation unmapped, and a link whose module isn't
/// installed drawn as plain words.
enum ReaderFootnoteText {
    /// The module a link in a note opens a place in, as far as installing
    /// goes: a book, or a commentary's volume for a Bible book.
    struct LinkedModule: Hashable, Sendable {
        enum Kind: Hashable, Sendable {
            case book
            case commentary(bookNumber: Int)
        }

        let kind: Kind
        /// Compared by its bytes, as SQLite's `BINARY` compares the ids
        /// read: two that differ only in their Unicode form are two
        /// modules (found by Codex).
        let moduleID: LampExactID

        /// The module `link` opens a place in; nil for a link to no module.
        init?(_ link: LampApplicationLink) {
            switch link {
            case .book(let moduleID?, _, _):
                self.init(kind: .book, moduleID: moduleID)
            case .commentaryPassage(let moduleID, let reference, _, _, _, _):
                self.init(kind: .commentary(bookNumber: reference / 1_000_000), moduleID: moduleID)
            case .commentaryFrontMatter(let moduleID, let book, _, _):
                self.init(kind: .commentary(bookNumber: book), moduleID: moduleID)
            default:
                return nil
            }
        }

        init(kind: Kind, moduleID: String) {
            self.kind = kind
            self.moduleID = LampExactID(moduleID)
        }
    }

    /// The styler a translation's note is set by: its links read as a
    /// translation's (`LampTranslationNoteText.containingKind`), so only a
    /// target naming its module's kind and the module opens, and its
    /// passages named by the translation.
    static func styler(translationID: String, fontSize: Double) -> BookTextStyler {
        BookTextStyler(
            footnoteNumbers: [:], fontSize: fontSize, moduleID: translationID,
            containingKind: LampTranslationNoteText.containingKind, scriptureTranslationID: translationID
        )
    }

    /// The modules `resolved`'s links open places in.
    static func linkedModules(in resolved: AttributedString) -> Set<LinkedModule> {
        Set(resolved.runs[LampBookTextAttributes.LinkTarget.self].compactMap { target, _ in
            target.flatMap(linkedModule(of:))
        })
    }

    private static func linkedModule(of target: LampLinkTarget) -> LinkedModule? {
        LampApplicationLink(
            target: target, containingKind: LampTranslationNoteText.containingKind, containingModuleID: ""
        ).flatMap(LinkedModule.init)
    }

    /// `footnote` as the sheet draws it, a link opening only where its
    /// module is among `installed`: elsewhere its words are kept, plain.
    static func styled(
        _ footnote: LampVerseFootnote, translationID: String, fontSize: Double, installed: Set<LinkedModule>
    ) -> AttributedString {
        var resolved = footnote.resolvedContent
        let absent = resolved.runs[LampBookTextAttributes.LinkTarget.self].compactMap { target, range -> Range<AttributedString.Index>? in
            guard let target else { return nil }
            guard let module = linkedModule(of: target), installed.contains(module) else { return range }
            return nil
        }
        for range in absent {
            resolved[range].bookLinkTarget = nil
            resolved[range].link = nil
        }
        return styler(translationID: translationID, fontSize: fontSize).styled(resolved)
    }

    /// Which of `modules` are installed, checking the bundle first.
    /// Off the main actor; nil once cancelled, which
    /// is never taken for "not installed". A database that can't be read
    /// holds none.
    @concurrent nonisolated static func installed(
        _ modules: Set<LinkedModule>,
        bundled: BundledModuleDatabase = .shared,
        user: ModuleDatabase = .shared
    ) async -> Set<LinkedModule>? {
        guard !modules.isEmpty else { return [] }
        let books = user.books
        var found: Set<LinkedModule> = []
        for module in modules where module.kind == .book {
            if Task.isCancelled { return nil }
            let id = module.moduleID.string
            guard !id.utf8.contains(0) else { continue }
            if (bundled.isReady && (try? bundled.getBookModule(id: id)) != nil)
                || (try? books.getBookModule(id: id)) != nil {
                found.insert(module)
            }
        }
        let reads = user.commentaries
        for module in modules {
            if Task.isCancelled { return nil }
            guard case .commentary(let number) = module.kind else { continue }
            let id = module.moduleID.string
            if bundled.isReady, (try? CommentaryReadRetry.once("bundled footnote commentary", {
                try bundled.read { try BundledModuleDatabase.commentaryBook(moduleID: id, bookNumber: number, in: $0) }
            })) != nil {
                found.insert(module)
            } else if (try? CommentaryReadRetry.once("footnote commentary", {
                try reads.getCommentaryBook(moduleId: id, bookNumber: number)
            })) != nil {
                found.insert(module)
            }
        }
        if Task.isCancelled { return nil }
        return found
    }
}

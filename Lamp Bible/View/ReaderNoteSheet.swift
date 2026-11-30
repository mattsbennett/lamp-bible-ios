//
//  ReaderNoteSheet.swift
//  Lamp Bible
//
//  The note a footnote's or cross-reference's marker opens in the reader,
//  and what the reader holds to find it (Documentation/TranslationApparatusPlan.md).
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

/// What the reader holds of a reading's footnotes and cross-references:
/// each verse's apparatus, by verse ref, and the markers drawn from it.
/// Decoded with the reading's verses, off main, by `decoding(_:translationID:)`.
struct ReaderChapterApparatus: Equatable {
    var apparatus: [Int: LampVerseApparatus] = [:]
    var markers: [Int: [ReaderMarker]] = [:]

    static let none = ReaderChapterApparatus()

    /// The note a marker tapped opens, or nil where none is held.
    func note(for id: ReaderNoteID) -> ReaderNote? {
        ReaderNote.lookUp(id, in: apparatus)
    }

    /// A reading's apparatus, from the columns its verses were read with:
    /// the one place both of the reader's loads (a chapter, a plan reading)
    /// decode them. Reads nothing; runs where the load does, off main.
    ///
    /// Each verse through core: `LampVerseApparatus.decode`, which reads a
    /// missing or malformed column as none and places a footnote no
    /// reference names at the verse's end; then its markers from
    /// `LampVerseLayout.runs`, which holds each inside the line it belongs
    /// to and moves one inside a Character to its end.
    static func decoding(_ verses: [TranslationVerse], translationID: String) -> ReaderChapterApparatus {
        var held = ReaderChapterApparatus()
        for verse in verses {
            guard let (apparatus, markers) = decoding(verse, translationID: translationID) else { continue }
            held.apparatus[verse.ref] = apparatus
            if !markers.isEmpty { held.markers[verse.ref] = markers }
        }
        return held
    }

    /// One verse's apparatus and the markers drawn from it; nil for a verse
    /// with none.
    static func decoding(_ verse: TranslationVerse, translationID: String) -> (LampVerseApparatus, [ReaderMarker])? {
        // Most verses have no column at all: nothing to decode.
        guard verse.footnotesJson != nil || verse.footnoteRefsJson != nil || verse.crossReferencesJson != nil
        else { return nil }
        let apparatus = LampVerseApparatus.decode(
            footnotesJSON: verse.footnotesJson,
            footnoteRefsJSON: verse.footnoteRefsJson,
            // As stored as text, or nil (`TranslationVerse.storedCrossReferences`)
            crossReferencesJSON: verse.crossReferencesJson,
            verseText: verse.text,
            translationID: translationID,
            reference: verse.ref
        )
        guard !apparatus.isEmpty else { return nil }
        let offsets = LampVerseOffsets(verse.text)
        let poetry = verse.poetry
        let runs = LampVerseLayout.runs(
            offsets, lines: verse.poetryLines,
            indent: poetry?.indent ?? 0, stanzaBreak: poetry?.stanzaBreak ?? false,
            apparatus: apparatus
        )
        let markers = runs.flatMap(\.marks).compactMap { mark -> ReaderMarker? in
            guard let utf16Offset = offsets.utf16Offset(ofScalar: mark.offset) else { return nil }
            switch mark.kind {
            case .footnote:
                // A reference naming no footnote the verse has opens
                // nothing: not drawn, nor counted in the numbering. Its
                // index is kept, so the others still name theirs (found
                // by Codex).
                guard ReaderNote.footnote(at: mark.index, in: apparatus) != nil else { return nil }
                return ReaderMarker(kind: .footnote, index: mark.index, utf16Offset: utf16Offset)
            case .crossReference:
                guard apparatus.crossReferences.indices.contains(mark.index) else { return nil }
                return ReaderMarker(
                    kind: .crossReference, index: mark.index, utf16Offset: utf16Offset,
                    label: apparatus.crossReferences[mark.index].label
                )
            }
        }
        return (apparatus, markers)
    }
}

/// A footnote or cross-reference a marker opens.
struct ReaderNote: Identifiable, Equatable {
    enum Content: Equatable {
        case footnote(LampVerseFootnote)
        case crossReference(LampVerseCrossReference)
    }

    let id: ReaderNoteID
    let content: Content
    /// The translation whose apparatus it is: the numbering its passages
    /// are in. Not the reader's, which a translation switch changes before
    /// the old verses' markers are gone (found by Codex).
    let translationID: String

    /// The note `id` names in `apparatus`: a footnote through its
    /// reference's footnote id, a cross-reference by its place in the
    /// verse's. Nil for a verse not held, an index past its notes, or a
    /// reference naming no footnote.
    static func lookUp(_ id: ReaderNoteID, in apparatus: [Int: LampVerseApparatus]) -> ReaderNote? {
        guard let verse = apparatus[id.ref], id.index >= 0 else { return nil }
        switch id.kind {
        case .footnote:
            guard let footnote = footnote(at: id.index, in: verse) else { return nil }
            return ReaderNote(id: id, content: .footnote(footnote), translationID: verse.translationID)
        case .crossReference:
            guard id.index < verse.crossReferences.count else { return nil }
            return ReaderNote(
                id: id, content: .crossReference(verse.crossReferences[id.index]), translationID: verse.translationID
            )
        }
    }

    /// The footnote the verse's reference at `index` names, by its id as
    /// core matches them; nil past the references, or for one naming no
    /// footnote the verse has.
    static func footnote(at index: Int, in verse: LampVerseApparatus) -> LampVerseFootnote? {
        guard verse.footnoteReferences.indices.contains(index) else { return nil }
        let footnoteID = verse.footnoteReferences[index].footnoteID
        return verse.footnotes.first { $0.id == footnoteID }
    }

    /// A footnote's words as the sheet draws them, its passages in the
    /// apparatus's own translation; nil for a cross-reference.
    func footnoteText(fontSize: Double, installed: Set<ReaderFootnoteText.LinkedModule>) -> AttributedString? {
        guard case .footnote(let footnote) = content else { return nil }
        return ReaderFootnoteText.styled(footnote, translationID: translationID, fontSize: fontSize, installed: installed)
    }

    /// The verse it is printed beside.
    var verseDescription: String {
        LampBibleReferenceFormatter.describeRange(from: id.ref, to: id.ref)
    }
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
    let note: ReaderNote
    /// The reader's translation: the preview's own where a passage names
    /// none.
    let translationId: String?
    /// The preview's arrow: the reader moves to the verse.
    var onNavigateToVerse: ((Int) -> Void)?

    @Environment(\.dismiss) private var dismiss
    @State private var previewState: PreviewSheetState?
    /// The modules a footnote's links open places in that are installed,
    /// once read, for the note it was read for; until then its links are
    /// drawn plain.
    @State private var installed: (note: ReaderNoteID, modules: Set<ReaderFootnoteText.LinkedModule>)?
    @State private var commentaryLinks = CommentaryLinkOpener()
    @State private var bookPlaces = BookPlaceOpener()
    /// A commentary's note or front matter a link opened, over the sheet.
    @State private var linkPage: CommentaryLinkPage?
    /// A book a link opened.
    @State private var linkedBook: BookLinkedBook?
    /// A link's place that isn't here.
    @State private var placeAlert: BookPlaceAlert?
    /// Read once: the settings can't be changed under a sheet.
    private let toolText = LampToolText.current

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
                    content
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding()
            }
            .navigationTitle(note.verseDescription)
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
        .environment(\.openURL, OpenURLAction(handler: open))
        .task(id: note.id) { await loadInstalled() }
        .sheet(item: $previewState) { _ in
            // Lamp's numbering only for a commentary's passage, which names
            // no translation: every passage of the note names its own.
            PreviewSheet(
                state: $previewState, translationId: translationId, onNavigateToVerse: onNavigateToVerse,
                namedByLamp: true
            )
        }
        .sheet(item: $linkPage) { page in
            CommentaryLinkSheet(
                root: page, translationID: translationId ?? "", readerTranslationID: translationId,
                onNavigateToVerse: onNavigateToVerse
            )
        }
        .fullScreenCover(item: $linkedBook) { linked in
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
        guard case .footnote(let footnote) = note.content else { return }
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
            let item = PreviewItem.verse(
                index: 0, verseId: reference, endVerseId: endReference, displayText: "",
                translationId: translationID.map(TranslationDatabase.shared.held)
            )
            previewState = PreviewSheetState(currentItem: item, allItems: [item])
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
            BookInlineText(text: footnoteText, font: .body)
                .tint(.lampLink)
                .textSelection(.enabled)
        case .crossReference(let crossReference):
            if let text = crossReference.text, !text.isEmpty {
                Text(text)
                    .font(.body)
                    .textSelection(.enabled)
            }
            if !crossReference.references.isEmpty {
                VStack(alignment: .leading, spacing: 0) {
                    ForEach(Array(crossReference.references.enumerated()), id: \.offset) { index, passage in
                        if index > 0 { Divider() }
                        Button {
                            previewState = Self.previewState(for: crossReference.references, opening: index)
                        } label: {
                            HStack {
                                Text(passage.displayDescription)
                                    .foregroundStyle(Color.lampLink)
                                Spacer(minLength: 8)
                                Image(systemName: "chevron.right")
                                    .font(.system(size: 13, weight: .semibold))
                                    .foregroundStyle(.tertiary)
                            }
                            .padding(.vertical, 12)
                            .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                    }
                }
            } else if crossReference.text?.isEmpty ?? true {
                Text("No passages are given.")
                    .foregroundStyle(.secondary)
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

    /// Which of `modules` are installed, the bundled database and then the
    /// user's each read once. Off the main actor; nil once cancelled, which
    /// is never taken for "not installed". A database that can't be read
    /// holds none.
    @concurrent nonisolated static func installed(
        _ modules: Set<LinkedModule>,
        bundled: BundledModuleDatabase = .shared,
        user: ModuleDatabase = .shared
    ) async -> Set<LinkedModule>? {
        guard !modules.isEmpty else { return [] }
        func held(_ modules: Set<LinkedModule>, in db: Database, bundled isBundled: Bool) -> Set<LinkedModule> {
            modules.filter { module in
                switch module.kind {
                case .book:
                    // Bound, an id holding a NUL would end at it.
                    guard !module.moduleID.string.utf8.contains(0) else { return false }
                    return (try? Bool.fetchOne(db, sql: """
                        SELECT 1 FROM book_modules WHERE id = ? COLLATE BINARY
                        """, arguments: [module.moduleID.string])) == true
                case .commentary(let bookNumber):
                    let book = isBundled
                        ? try? BundledModuleDatabase.commentaryBook(moduleID: module.moduleID.string, bookNumber: bookNumber, in: db)
                        : try? ModuleDatabase.commentaryBook(moduleID: module.moduleID.string, bookNumber: bookNumber, in: db)
                    return book != nil
                }
            }
        }
        var found: Set<LinkedModule> = bundled.isReady
            ? ((try? bundled.read { held(modules, in: $0, bundled: true) }) ?? []) : []
        if Task.isCancelled { return nil }
        let rest = modules.subtracting(found)
        if !rest.isEmpty {
            found.formUnion((try? user.read { held(rest, in: $0, bundled: false) }) ?? [])
        }
        if Task.isCancelled { return nil }
        return found
    }
}

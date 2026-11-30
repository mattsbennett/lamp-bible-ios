//
//  ReaderNoteSheet.swift
//  Lamp Bible
//
//  The note a footnote's or cross-reference's marker opens in the reader,
//  and what the reader holds to find it (Documentation/TranslationApparatusPlan.md).
//

import SwiftUI
import LampCore

enum ReaderMarkerSettings {
    /// Whether the reader leaves cross-reference markers out, footnotes
    /// still drawn. On until turned off: a phone's line is short.
    static let hidesCrossReferencesKey = "reader.hidesCrossReferenceMarkers"

    /// Whether View Options shows the cross-references toggle: not until
    /// the reader decodes markers (the plan's item 4), so it never offers a
    /// switch that changes nothing (found by Codex).
    static let offersCrossReferenceToggle = false
}

/// What the reader holds of a reading's footnotes and cross-references:
/// each verse's apparatus, by verse ref, and the markers drawn from it.
/// Empty until the reader decodes them (the plan's item 4).
struct ReaderChapterApparatus: Equatable {
    var apparatus: [Int: LampVerseApparatus] = [:]
    var markers: [Int: [ReaderMarker]] = [:]

    static let none = ReaderChapterApparatus()

    /// The note a marker tapped opens, or nil where none is held.
    func note(for id: ReaderNoteID) -> ReaderNote? {
        ReaderNote.lookUp(id, in: apparatus)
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

    /// The note `id` names in `apparatus`: a footnote through its
    /// reference's footnote id, a cross-reference by its place in the
    /// verse's. Nil for a verse not held, an index past its notes, or a
    /// reference naming no footnote.
    static func lookUp(_ id: ReaderNoteID, in apparatus: [Int: LampVerseApparatus]) -> ReaderNote? {
        guard let verse = apparatus[id.ref], id.index >= 0 else { return nil }
        switch id.kind {
        case .footnote:
            guard id.index < verse.footnoteReferences.count else { return nil }
            let footnoteID = verse.footnoteReferences[id.index].footnoteID
            guard let footnote = verse.footnotes.first(where: { $0.id == footnoteID }) else { return nil }
            return ReaderNote(id: id, content: .footnote(footnote))
        case .crossReference:
            guard id.index < verse.crossReferences.count else { return nil }
            return ReaderNote(id: id, content: .crossReference(verse.crossReferences[id.index]))
        }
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
struct ReaderNoteSheet: View {
    let note: ReaderNote
    /// The reader's translation: the preview's own where a passage names
    /// none.
    let translationId: String?
    /// The preview's arrow: the reader moves to the verse.
    var onNavigateToVerse: ((Int) -> Void)?

    @Environment(\.dismiss) private var dismiss
    @State private var previewState: PreviewSheetState?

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
        .sheet(item: $previewState) { _ in
            PreviewSheet(state: $previewState, translationId: translationId, onNavigateToVerse: onNavigateToVerse)
        }
    }

    @ViewBuilder
    private var content: some View {
        switch note.content {
        case .footnote(let footnote):
            Text(footnote.content)
                .font(.body)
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

import XCTest
import LampCore
@testable import Lamp_Bible

/// The note a marker opens, found from what the reader holds, and the
/// preview a cross-reference's passage opens.
final class ReaderNoteSheetTests: XCTestCase {
    private static let ref = 43_001_001

    /// Two footnotes stored in the other order from their references, a
    /// reference naming no footnote, and two cross-references.
    private static let apparatus: [Int: LampVerseApparatus] = [
        ref: LampVerseApparatus(
            translationID: "TEST",
            reference: ref,
            footnotes: [
                LampVerseFootnote(id: "b", content: "Or the Word"),
                LampVerseFootnote(id: "a", content: "Greek logos"),
            ],
            footnoteReferences: [
                LampVerseFootnoteReference(footnoteID: "a", offset: 3),
                LampVerseFootnoteReference(footnoteID: "b", offset: 9),
                LampVerseFootnoteReference(footnoteID: "missing", offset: 12),
            ],
            crossReferences: [
                LampVerseCrossReference(label: "a", offset: 3, references: [
                    LampTranslationPassage(translationID: "TEST", startReference: 1_001_001),
                ]),
                LampVerseCrossReference(offset: 9, references: [], text: "See Gen 1:1"),
            ]
        ),
    ]

    func testANoteIsFoundByItsVerseKindAndIndex() {
        let held = ReaderChapterApparatus(apparatus: Self.apparatus)
        // A footnote through its reference's id, not its place among the footnotes
        XCTAssertEqual(held.note(for: ReaderNoteID(ref: Self.ref, kind: .footnote, index: 0))?.content,
                       .footnote(LampVerseFootnote(id: "a", content: "Greek logos")))
        XCTAssertEqual(held.note(for: ReaderNoteID(ref: Self.ref, kind: .footnote, index: 1))?.content,
                       .footnote(LampVerseFootnote(id: "b", content: "Or the Word")))
        XCTAssertEqual(held.note(for: ReaderNoteID(ref: Self.ref, kind: .crossReference, index: 1))?.content,
                       .crossReference(LampVerseCrossReference(offset: 9, references: [], text: "See Gen 1:1")))
    }

    func testAReferenceNamingNoNoteFindsNone() {
        let held = ReaderChapterApparatus(apparatus: Self.apparatus)
        XCTAssertNil(held.note(for: ReaderNoteID(ref: Self.ref, kind: .footnote, index: 2)), "names no footnote")
        XCTAssertNil(held.note(for: ReaderNoteID(ref: Self.ref, kind: .footnote, index: 3)), "past the references")
        XCTAssertNil(held.note(for: ReaderNoteID(ref: Self.ref, kind: .crossReference, index: 2)), "past the cross-references")
        XCTAssertNil(held.note(for: ReaderNoteID(ref: Self.ref, kind: .footnote, index: -1)))
        XCTAssertNil(held.note(for: ReaderNoteID(ref: Self.ref + 1, kind: .footnote, index: 0)), "a verse not held")
        XCTAssertNil(ReaderChapterApparatus.none.note(for: ReaderNoteID(ref: Self.ref, kind: .footnote, index: 0)))
    }

    /// Each passage is previewed in the translation it names, unmapped, the
    /// one tapped shown and the others a step away.
    func testThePreviewCarriesEachPassagesTranslation() throws {
        let passages = [
            LampTranslationPassage(translationID: "LXX", startReference: 19_022_001),
            LampTranslationPassage(translationID: "ESV", startReference: 43_003_016, endReference: 43_003_017),
        ]
        let state = try XCTUnwrap(ReaderNoteSheet.previewState(for: passages, opening: 1))
        XCTAssertEqual(state.allItems.map(\.translationId), ["LXX", "ESV"])
        XCTAssertEqual(state.allItems.map(\.verseId), [19_022_001, 43_003_016])
        XCTAssertEqual(state.allItems.map(\.endVerseId), [nil, 43_003_017])
        XCTAssertEqual(state.currentItem.verseId, 43_003_016)
        XCTAssertEqual(state.currentIndex, 1)
        // Named by their translation, so the preview shows them as they are
        XCTAssertFalse(PreviewSheet.isNamedByLamp(state.currentItem, hostNamesByLamp: true))
        XCTAssertNil(ReaderNoteSheet.previewState(for: passages, opening: 2))
    }

    /// Cross-reference markers are shown until turned off (the owner's
    /// call), under the key the reader and its View Options share: the
    /// setting's default, and the chapter view's when it is given none.
    @MainActor func testCrossReferenceMarkersAreShownByDefault() {
        XCTAssertEqual(ReaderMarkerSettings.showsCrossReferencesKey, "reader.showsCrossReferenceMarkers")
        XCTAssertTrue(ReaderMarkerSettings.showsCrossReferencesByDefault)
        let reader = ChapterTextView(
            verses: [], headings: [], fontSize: 17, bookName: "John", chapter: 1,
            showBookTitle: false, showStrongsHints: false, highlightsByVerse: [:],
            onAddNote: { _ in }, onShowStrongs: { _ in },
            scrollToVerseId: .constant(nil), positionTracker: VersePositionTracker(),
            onScrollToPosition: nil, onPositionsCalculated: nil, isUserScrolling: false
        )
        XCTAssertTrue(reader.showsCrossReferenceMarkers)
        // and View Options offers the switch, now markers arrive
        XCTAssertTrue(ReaderMarkerSettings.offersCrossReferenceToggle)
    }

    /// The preview's arrow leaves a plan reading for a passage outside it,
    /// and scrolls to one inside it or in the ordinary reader (found by Codex).
    func testTheArrowLeavesAPlanReadingForAPassageOutsideIt() {
        XCTAssertEqual(ReaderNoteSheet.destination(inPlanReading: true, withinReading: false), .leavePlan)
        XCTAssertEqual(ReaderNoteSheet.destination(inPlanReading: true, withinReading: true), .scroll)
        XCTAssertEqual(ReaderNoteSheet.destination(inPlanReading: false, withinReading: false), .scroll)
    }
}

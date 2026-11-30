import XCTest
import SwiftUI
import LampCore
import LampModuleKit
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

/// A translation footnote's words as the note sheet sets them: core's
/// resolved styles, passages named by the translation, and links only to
/// installed modules.
final class ReaderFootnoteTextTests: XCTestCase {
    /// A note given as annotated text, as a module stores it.
    private func footnote(_ text: String, _ annotations: [[String: Any]]) throws -> LampVerseFootnote {
        let annotated = try XCTUnwrap(LampTranslationNoteText.annotatedText(from: ["text": text, "annotations": annotations]))
        return LampVerseFootnote(id: "a", content: text, annotatedContent: annotated)
    }

    private func range(of words: String, in text: AttributedString) throws -> Range<AttributedString.Index> {
        try XCTUnwrap(text.range(of: words), "no \(words)")
    }

    private func links(in text: AttributedString) -> [ModuleTextLink] {
        text.runs[AttributeScopes.FoundationAttributes.LinkAttribute.self].compactMap { url, _ in url.map(ModuleTextLink.init) }
    }

    /// A passage opens in the note's translation, unmapped: its link names
    /// the translation, as a verse link `ModuleTextLink` reads with it.
    func testScriptureLinksNameTheTranslation() throws {
        let note = try footnote("See Psalm 34:1 and 1 Kings 2:39-40.", [
            ["type": "scripture", "start": 4, "end": 14, "data": ["sv": 19_034_001]],
            ["type": "scripture", "start": 19, "end": 34, "data": ["sv": 11_002_039, "ev": 11_002_040]],
        ])
        let styled = ReaderFootnoteText.styled(note, translationID: "BSB", fontSize: 17, installed: [])
        XCTAssertEqual(String(styled.characters), "See Psalm 34:1 and 1 Kings 2:39-40.")
        XCTAssertEqual(styled[try range(of: "Psalm 34:1", in: styled)].link.map(ModuleTextLink.init),
                       .passage(reference: 19_034_001, endReference: nil, translationID: "BSB"))
        XCTAssertEqual(styled[try range(of: "1 Kings 2:39-40", in: styled)].link.map(ModuleTextLink.init),
                       .passage(reference: 11_002_039, endReference: 11_002_040, translationID: "BSB"))
    }

    /// A link to a module that isn't installed is plain words: no link, the
    /// words kept. Installed, it opens its place.
    func testALinkToAnUninstalledModuleIsPlainWords() throws {
        let text = "Compare the introduction and the note on the verse."
        let note = try footnote(text, [
            ["type": "link", "start": 12, "end": 24, "data": ["target": ["kind": "book", "module": "nosuchbook", "section": "intro"]]],
            ["type": "link", "start": 33, "end": 37, "data": ["target": ["kind": "commentary", "module": "tske", "sv": 19_034_001]]],
        ])
        let book = ReaderFootnoteText.LinkedModule(kind: .book, moduleID: "nosuchbook")
        let commentary = ReaderFootnoteText.LinkedModule(kind: .commentary(bookNumber: 19), moduleID: "tske")
        XCTAssertEqual(ReaderFootnoteText.linkedModules(in: note.resolvedContent), [book, commentary])

        let plain = ReaderFootnoteText.styled(note, translationID: "BSB", fontSize: 17, installed: [commentary])
        XCTAssertEqual(String(plain.characters), text)
        XCTAssertNil(plain[try range(of: "introduction", in: plain)].link)
        XCTAssertTrue(plain.runs[LampBookTextAttributes.LinkTarget.self].allSatisfy { target, range in
            target == nil || String(plain[range].characters) == "note"
        })
        guard case .commentaryPlace(.commentaryPassage(let moduleID, let reference, _, _, _, _))? =
                plain[try range(of: "note", in: plain)].link.map(ModuleTextLink.init) else {
            return XCTFail("the installed commentary's link opens its note")
        }
        XCTAssertEqual(moduleID, "tske")
        XCTAssertEqual(reference, 19_034_001)

        let both = ReaderFootnoteText.styled(note, translationID: "BSB", fontSize: 17, installed: [book, commentary])
        XCTAssertEqual(both[try range(of: "introduction", in: both)].link.map(ModuleTextLink.init),
                       .bookPlace(BookPlaceLink(moduleID: "nosuchbook", sectionID: "intro", blockID: nil)))
        XCTAssertEqual(links(in: ReaderFootnoteText.styled(note, translationID: "BSB", fontSize: 17, installed: [])), [])
    }

    /// Small capitals and italic come through from core's resolved text.
    func testSmallCapsAndItalicSurvive() throws {
        let note = try footnote("Or the LORD my Shepherd", [
            ["type": "italic", "start": 0, "end": 2],
            ["type": "smallcaps", "start": 7, "end": 11],
            ["type": "bold", "start": 15, "end": 23],
        ])
        let styled = ReaderFootnoteText.styled(note, translationID: "BSB", fontSize: 17, installed: [])
        XCTAssertEqual(String(styled.characters), "Or the LORD my Shepherd")
        XCTAssertEqual(styled[try range(of: "Or", in: styled)].inlinePresentationIntent, .emphasized)
        XCTAssertEqual(styled[try range(of: "LORD", in: styled)].bookSmallCaps, true)
        XCTAssertNil(styled[try range(of: "the ", in: styled)].bookSmallCaps)
        XCTAssertEqual(styled[try range(of: "Shepherd", in: styled)].inlinePresentationIntent, .stronglyEmphasized)
        // drawn in small capitals of the sheet's face
        let drawn = BookTextStyler.settingSmallCaps(in: styled, font: .body)
        XCTAssertEqual(drawn[try range(of: "LORD", in: drawn)].font, Font.body.smallCaps())
    }

    /// Which linked modules are installed, read from the databases: the
    /// bundled TSKe has Psalms; no book is called nosuchbook.
    func testTheReadFindsOnlyInstalledModules() async throws {
        try XCTSkipUnless(BundledModuleDatabase.shared.available, "No bundled database in this build")
        let commentary = ReaderFootnoteText.LinkedModule(kind: .commentary(bookNumber: 19), moduleID: "tske")
        let book = ReaderFootnoteText.LinkedModule(kind: .book, moduleID: "nosuchbook")
        let found = await ReaderFootnoteText.installed([commentary, book])
        XCTAssertEqual(found, [commentary])
        let none = await ReaderFootnoteText.installed([])
        XCTAssertEqual(none, [])
    }

    /// A note's passages are in the translation whose apparatus it is, not
    /// the reader's, which a switch changes before the old markers go
    /// (found by Codex).
    func testANotesPassagesAreInItsOwnTranslation() throws {
        let note = try footnote("See Psalm 21:1.", [
            ["type": "scripture", "start": 4, "end": 14, "data": ["sv": 19_021_001]],
        ])
        let ref = 19_022_001
        let apparatus = LampVerseApparatus(
            translationID: "LXX", reference: ref, footnotes: [note],
            footnoteReferences: [LampVerseFootnoteReference(footnoteID: "a", offset: 0)], crossReferences: []
        )
        let found = try XCTUnwrap(ReaderNote.lookUp(ReaderNoteID(ref: ref, kind: .footnote, index: 0), in: [ref: apparatus]))
        XCTAssertEqual(found.translationID, "LXX")
        let text = try XCTUnwrap(found.footnoteText(fontSize: 17, installed: []))
        XCTAssertEqual(text[try range(of: "Psalm 21:1", in: text)].link.map(ModuleTextLink.init),
                       .passage(reference: 19_021_001, endReference: nil, translationID: "LXX"))
    }

    /// Two module ids that differ only in their Unicode form are two
    /// modules, as SQLite compares them: one installed opens only its own
    /// link (found by Codex).
    func testModuleIDsAreComparedByTheirBytes() throws {
        let composed = "caf\u{E9}", decomposed = "cafe\u{301}"
        let note = try footnote("one and two", [
            ["type": "link", "start": 0, "end": 3, "data": ["target": ["kind": "book", "module": composed, "section": "s"]]],
            ["type": "link", "start": 8, "end": 11, "data": ["target": ["kind": "book", "module": decomposed, "section": "s"]]],
        ])
        XCTAssertEqual(ReaderFootnoteText.linkedModules(in: note.resolvedContent).count, 2)
        let styled = ReaderFootnoteText.styled(
            note, translationID: "BSB", fontSize: 17,
            installed: [ReaderFootnoteText.LinkedModule(kind: .book, moduleID: composed)]
        )
        XCTAssertNotNil(styled[try range(of: "one", in: styled)].link)
        XCTAssertNil(styled[try range(of: "two", in: styled)].link)
    }
}

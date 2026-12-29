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
    fileprivate static func firstVerse() -> TranslationVerse {
        var row = TranslationVerse(
            translationId: "TEST", ref: ref, book: 43, chapter: 1, verse: 1, text: "In the beginning was the Word"
        )
        row.footnotesJson = #"[{"id":"b","content":"Or the Word"},{"id":"a","content":"Greek logos"}]"#
        row.footnoteRefsJson = #"[{"id":"a","offset":3},{"id":"b","offset":9},{"id":"missing","offset":12}]"#
        row.crossReferencesJson = #"""
            [{"label":"a","offset":3,"refs":[{"sv":1001001},{"sv":62001001,"ev":62001002}]},
             {"offset":9,"refs":[],"text":"See Gen 1:1"}]
            """#
        return row
    }

    func testANoteIsFoundByItsVerseKindAndIndex() async throws {
        let held = try await ReaderView.LoadedVerses([Self.firstVerse()], translationId: "TEST")
        // A footnote through its reference's id, not its place among the footnotes
        let first = LampReaderNoteLink(verse: Self.ref, kind: .footnote, index: 0)
        let opened = try XCTUnwrap(held.openedNote(first, showsCrossReferences: true))
        XCTAssertEqual(opened.id, first)
        XCTAssertEqual(opened.content, .footnote(number: 1, LampVerseFootnote(id: "a", content: "Greek logos")))
        let text = try XCTUnwrap(opened.footnoteText(fontSize: 17, installed: []))
        XCTAssertEqual(String(text.characters), "Greek logos")
        let second = LampReaderNoteLink(verse: Self.ref, kind: .footnote, index: 1)
        XCTAssertEqual(held.openedNote(second, showsCrossReferences: true)?.content,
                       .footnote(number: 2, LampVerseFootnote(id: "b", content: "Or the Word")))
        let printed = LampReaderNoteLink(verse: Self.ref, kind: .crossReference, index: 1)
        XCTAssertEqual(held.openedNote(printed, showsCrossReferences: true)?.content,
                       .crossReference(label: "†", LampVerseCrossReference(offset: 9, references: [], text: "See Gen 1:1")))
    }

    func testACrossReferenceOpensItsPassagesOnlyWhileShown() async throws {
        let held = try await ReaderView.LoadedVerses([Self.firstVerse()], translationId: "TEST")
        let link = LampReaderNoteLink(verse: Self.ref, kind: .crossReference, index: 0)
        let passages = [
            LampTranslationPassage(translationID: "TEST", startReference: 1_001_001),
            LampTranslationPassage(translationID: "TEST", startReference: 62_001_001, endReference: 62_001_002),
        ]
        XCTAssertEqual(held.openedNote(link, showsCrossReferences: true)?.content,
                       .crossReference(label: "a", LampVerseCrossReference(label: "a", offset: 3, references: passages)))
        XCTAssertNil(held.openedNote(link, showsCrossReferences: false))
        XCTAssertNil(held.openedNote(.init(verse: Self.ref, kind: .crossReference, index: 1), showsCrossReferences: false))
        XCTAssertNotNil(held.openedNote(.init(verse: Self.ref, kind: .footnote, index: 0), showsCrossReferences: false))
    }

    func testAReferenceNamingNoNoteFindsNone() async throws {
        let held = try await ReaderView.LoadedVerses([Self.firstVerse()], translationId: "TEST")
        for index in [2, 3, -1] { // missing id, past the references, negative
            XCTAssertNil(held.openedNote(.init(verse: Self.ref, kind: .footnote, index: index), showsCrossReferences: true))
        }
        XCTAssertNil(held.openedNote(.init(verse: Self.ref, kind: .crossReference, index: 2), showsCrossReferences: true))
        XCTAssertNil(held.openedNote(.init(verse: Self.ref + 1, kind: .footnote, index: 0), showsCrossReferences: true))
        let first = LampReaderNoteLink(verse: Self.ref, kind: .footnote, index: 0)
        XCTAssertNil(ReaderView.LoadedVerses.empty.openedNote(first, showsCrossReferences: true))
    }

    func testNotesAcrossAReadingStayWithTheirVerses() async throws {
        var last = TranslationVerse(
            translationId: "TEST", ref: 43_002_001, book: 43, chapter: 2, verse: 1, text: "On the third day"
        )
        last.footnotesJson = #"[{"id":"a","content":"That is, the Tuesday"}]"#
        let held = try await ReaderView.LoadedVerses([Self.firstVerse(), last], translationId: "TEST")
        for (ref, words) in [(Self.ref, "Greek logos"), (last.ref, "That is, the Tuesday")] {
            let link = LampReaderNoteLink(verse: ref, kind: .footnote, index: 0)
            XCTAssertEqual(held.openedNote(link, showsCrossReferences: true)?.content,
                           .footnote(number: 1, LampVerseFootnote(id: "a", content: words)))
        }
    }

    func testReplacingATranslationUnderItsIDChangesWhatTheSameMarkerOpens() async throws {
        var row = Self.firstVerse()
        let before = try await ReaderView.LoadedVerses([row], translationId: "TEST")
        row.footnotesJson = #"[{"id":"b","content":"Or the Word"},{"id":"a","content":"Or the Logos"}]"#
        let after = try await ReaderView.LoadedVerses([row], translationId: "TEST")
        XCTAssertEqual(before.markers, after.markers)
        let link = LampReaderNoteLink(verse: row.ref, kind: .footnote, index: 0)
        XCTAssertEqual(before.openedNote(link, showsCrossReferences: true)?.content,
                       .footnote(number: 1, LampVerseFootnote(id: "a", content: "Greek logos")))
        XCTAssertEqual(after.openedNote(link, showsCrossReferences: true)?.content,
                       .footnote(number: 1, LampVerseFootnote(id: "a", content: "Or the Logos")))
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

/// Drive the reader's state directly, choosing when each read finishes.
@MainActor
final class ReaderLoadTests: XCTestCase {
    func testReloadOnlyForTheFetchedTranslationWhileStillSelected() {
        let fetch = ReaderView.VerseFetch.chapter(translationId: "BSB", book: 1, chapter: 2)
        XCTAssertTrue(fetch.shouldReload(for: "BSB", translationId: "BSB"))
        XCTAssertTrue(fetch.shouldReload(for: nil, translationId: "BSB"))
        XCTAssertTrue(fetch.shouldReload(for: "BSBs", translationId: "BSB"))
        XCTAssertFalse(fetch.shouldReload(for: "KJV", translationId: "BSB"))
        // The picker changed the selection before the new fetch began.
        XCTAssertFalse(fetch.shouldReload(for: "BSB", translationId: "KJV"))
        XCTAssertFalse(fetch.shouldReload(for: nil, translationId: "KJV"))
        XCTAssertFalse(fetch.shouldReload(for: "BSB", translationId: "BSBs"))
    }

    func testInvalidationNamesTheChangedTranslation() async {
        let id = UUID().uuidString
        let posted = expectation(forNotification: .translationsDidChange, object: nil) { notice in
            notice.object as? String == id
        }
        PlanMetaDataCache.shared.invalidate(translationID: id)
        await fulfillment(of: [posted], timeout: 5)
    }

    func testUnavailableReadRepeatsNavigationUntilItLands() {
        let fetch = ReaderView.VerseFetch.chapter(translationId: "TEST", book: 1, chapter: 2)
        for navigation in [ReaderView.Navigation.chapterOrRange("history", 1_002_007),
                           .chapterOrRange("next_chapter", nil), .plan(scrollToEnd: true)] {
            var state = ReaderView.LoadState()
            guard case let .read(_, first) = state.begin(fetch, navigation: navigation) else { return XCTFail() }
            XCTAssertTrue(state.finish(.unavailable, generation: first, translationId: "TEST"))
            XCTAssertEqual(state.reloadNavigation, navigation)
            guard case let .read(_, retry) = state.begin(fetch, navigation: state.reloadNavigation) else { return XCTFail() }
            XCTAssertTrue(state.isNavigating)
            XCTAssertTrue(state.finish(.passage(.empty, missingBook: nil, translation: nil),
                                       generation: retry, translationId: "TEST"))
            XCTAssertEqual(state.reloadNavigation, .refresh)
        }
    }

    func testNavigationWithoutADestinationLetsThePendingChapterLand() async throws {
        var state = ReaderView.LoadState()
        let fetch = ReaderView.VerseFetch.chapter(translationId: "TEST", book: 1, chapter: 2)
        guard case let .read(_, generation) = state.begin(fetch, navigation: .chapterOrRange("next_chapter", nil))
        else { return XCTFail("Expected a chapter read") }

        // There is no previous book before Genesis.
        guard case .ignore = state.begin(nil, navigation: .chapterOrRange("prev_book", nil))
        else { return XCTFail("A missing destination interrupted the read") }
        XCTAssertTrue(state.isNavigating)
        let row = TranslationVerse(translationId: "TEST", ref: 1_002_001, book: 1, chapter: 2, verse: 1, text: "Thus")
        let chapter = try await ReaderView.LoadedVerses([row], translationId: "TEST")
        XCTAssertTrue(state.finish(.passage(chapter, missingBook: nil, translation: nil),
                                   generation: generation, translationId: "TEST"))
        XCTAssertEqual(state.passage(for: "TEST").verses.first?.ref, row.ref)
        XCTAssertFalse(state.isNavigating)
        guard case .finish = state.begin(nil, navigation: .chapterOrRange("prev_book", nil))
        else { return XCTFail("An idle reader should finish navigation") }
    }

    func testTranslationNoticeKeepsThePassageAndScrollButClosesAndDisablesItsOldNotes() async throws {
        var state = ReaderView.LoadState()
        let row = ReaderNoteSheetTests.firstVerse()
        let fetch = ReaderView.VerseFetch.chapter(translationId: "TEST", book: row.book, chapter: row.chapter)
        let chapter = try await ReaderView.LoadedVerses([row], translationId: "TEST")
        let result = ReaderView.VerseFetch.Read.passage(chapter, missingBook: nil, translation: nil)
        guard case let .read(_, original) = state.begin(fetch, navigation: .chapterOrRange("current", nil))
        else { return XCTFail("Expected the initial read") }
        XCTAssertTrue(state.finish(result, generation: original, translationId: "TEST"))
        let link = LampReaderNoteLink(verse: row.ref, kind: .footnote, index: 0)
        XCTAssertTrue(state.showNote(link, generation: original, translationId: "TEST", showsCrossReferences: true))
        XCTAssertEqual(state.shownNote?.id, link)
        state.scrollTargetY = 73
        state.pendingScrollVerseId = row.ref

        guard case let .read(_, refresh) = state.begin(fetch, navigation: state.reloadNavigation)
        else { return XCTFail("Expected a refresh") }
        XCTAssertFalse(state.isNavigating)
        XCTAssertEqual(state.passage(for: "TEST").verses.first?.ref, row.ref)
        XCTAssertEqual(state.contentGeneration, original)
        XCTAssertNil(state.shownNote)
        XCTAssertFalse(state.showNote(link, generation: original, translationId: "TEST", showsCrossReferences: true))
        XCTAssertEqual(state.scrollTargetY, 73)
        XCTAssertEqual(state.pendingScrollVerseId, row.ref)

        // A scroll that finishes during the refresh must not be requested again.
        state.pendingScrollVerseId = nil
        XCTAssertTrue(state.finish(result, generation: refresh, translationId: "TEST"))
        XCTAssertEqual(state.contentGeneration, refresh)
        XCTAssertFalse(state.showNote(link, generation: original, translationId: "TEST", showsCrossReferences: true))
        XCTAssertTrue(state.showNote(link, generation: refresh, translationId: "TEST", showsCrossReferences: true))
        XCTAssertEqual(state.scrollTargetY, 73)
        XCTAssertNil(state.pendingScrollVerseId)
    }

    func testRefreshReloadsTheSelectedTranslationWithoutConsultingDefaults() {
        let selected = TranslationModule(id: "TEST", name: "Updated", abbreviation: "T", language: "en")
        let fetch = ReaderView.VerseFetch.chapter(translationId: selected.id, book: 1, chapter: 1)
        let change = fetch.translationAfterChange(preferred: "SAVED", defaultID: "BUNDLED") { id in
            XCTAssertEqual(id, selected.id)
            return selected
        }
        guard case .reload(let translation) = change else { return XCTFail("Switched away from the selection") }
        XCTAssertEqual(translation?.id, selected.id)
        XCTAssertEqual(translation?.name, selected.name)
    }

    func testRefreshWithNoTranslationAvailableReloadsWithoutMetadata() {
        let fetch = ReaderView.VerseFetch.chapter(translationId: "REMOVED", book: 1, chapter: 1)
        var lookedUp: [String] = []
        let change = fetch.translationAfterChange(preferred: "SAVED", defaultID: "BUNDLED") { id in
            lookedUp.append(id)
            return nil
        }
        guard case .reload(nil) = change else { return XCTFail("Found a translation in an empty library") }
        XCTAssertEqual(lookedUp, ["REMOVED", "SAVED", "BUNDLED"])
    }

    func testResetWithTheSelectedTranslationGoneLoadsTheSettingsDefault() {
        let fetch = ReaderView.VerseFetch.chapter(translationId: "REMOVED", book: 1, chapter: 1)
        let saved = TranslationModule(id: "SAVED", name: "Saved", abbreviation: "S", language: "en")
        let bundled = TranslationModule(id: "BUNDLED", name: "Bundled", abbreviation: "B", language: "en")
        for (installed, expected) in [([bundled, saved], saved.id), ([bundled], bundled.id)] {
            let change = fetch.translationAfterChange(preferred: saved.id, defaultID: bundled.id) { id in
                installed.first { $0.id == id }
            }
            guard case .switchTo(let fallback) = change else { return XCTFail("Reloaded the removed translation") }
            XCTAssertEqual(fallback.id, expected)
        }
    }

    func testLookupErrorDoesNotMeanTheTranslationWasRemoved() {
        let fetch = ReaderView.VerseFetch.chapter(translationId: "TEST", book: 1, chapter: 1)
        let ids = ["TEST", "SAVED", "BUNDLED"]
        for index in ids.indices {
            var lookedUp: [String] = []
            let change = fetch.translationAfterChange(preferred: ids[1], defaultID: ids[2]) { id in
                lookedUp.append(id)
                if id == ids[index] { throw CocoaError(.fileReadUnknown) }
                return nil
            }
            guard case .reload(nil) = change else { return XCTFail("Switched on a lookup error") }
            XCTAssertEqual(lookedUp, Array(ids[...index]))
        }
    }

    func testLookupErrorDuringRefreshStillReadsThePassage() async throws {
        try XCTSkipUnless(BundledModuleDatabase.shared.available, "No bundled database in this build")
        let fetch = ReaderView.VerseFetch.chapter(translationId: "BSB", book: 19, chapter: 34)
        let result = await fetch.read(refreshTranslation: true) { _ in throw CocoaError(.fileReadUnknown) }
        guard case let .passage(loaded, missing, translation) = result else { return XCTFail("Switched translations") }
        XCTAssertNil(translation)
        XCTAssertNil(missing)
        XCTAssertTrue(loaded.verses.contains { $0.ref == 19_034_001 })
    }

    func testRemovalInTheSameChapterKeepsTheCurrentVerseOrPendingTarget() {
        let fetch = ReaderView.VerseFetch.chapter(translationId: "OLD", book: 43, chapter: 3)
        let next = ReaderView.VerseFetch.chapter(translationId: "NEW", book: 43, chapter: 3)
        XCTAssertEqual(fetch.navigationAfterRemoval(to: next, pending: .refresh, currentVerseId: 43_003_016),
                       .chapterOrRange("history", 43_003_016))
        let pending = ReaderView.Navigation.chapterOrRange("history", 43_003_018)
        XCTAssertEqual(fetch.navigationAfterRemoval(to: next, pending: pending, currentVerseId: 43_003_016), pending)
    }

    func testRemovalDropsTheVerseWhenTheLandingMoves() {
        let fetch = ReaderView.VerseFetch.chapter(translationId: "OLD", book: 43, chapter: 3)
        for (book, chapter) in [(1, 3), (43, 1)] {
            let next = ReaderView.VerseFetch.chapter(translationId: "NEW", book: book, chapter: chapter)
            for pending in [ReaderView.Navigation.refresh, .chapterOrRange("history", 43_003_018)] {
                XCTAssertEqual(fetch.navigationAfterRemoval(to: next, pending: pending, currentVerseId: 43_003_016),
                               .chapterOrRange("translation", nil))
            }
        }
    }

    func testRemovalReloadsARangeAsAReading() {
        let fetch = ReaderView.VerseFetch.range(translationId: "OLD", startRef: 43_003_014, endRef: 43_003_018)
        XCTAssertEqual(fetch.navigationAfterRemoval(to: fetch.switching(to: "NEW"), pending: .refresh,
                                                    currentVerseId: 43_003_016), .chapterOrRange("reading", nil))
    }

    func testRemovalReloadsAPlanReadingFromTheStart() {
        let fetch = ReaderView.VerseFetch.planReading(translationId: "OLD", startRef: 43_003_014, endRef: 43_003_018)
        XCTAssertEqual(fetch.navigationAfterRemoval(to: fetch.switching(to: "NEW"), pending: .refresh,
                                                    currentVerseId: 43_003_016), .plan(scrollToEnd: false))
    }

    func testTheTranslationWaitedForKeepsThePlaceInAPlanReading() {
        let fetch = ReaderView.VerseFetch.planReading(translationId: "OLD", startRef: 43_003_014, endRef: 43_004_002)
        let next = fetch.switching(to: "NEW")
        XCTAssertEqual(fetch.navigationOnReturn(to: next, pending: .refresh, currentVerseId: 43_004_001),
                       .plan(scrollToEnd: false, verse: 43_004_001))
        let pending = ReaderView.Navigation.plan(scrollToEnd: true)
        XCTAssertEqual(fetch.navigationOnReturn(to: next, pending: pending, currentVerseId: 43_003_014), pending)
        let chapter = ReaderView.VerseFetch.chapter(translationId: "OLD", book: 43, chapter: 3)
        XCTAssertEqual(chapter.navigationOnReturn(to: chapter.switching(to: "NEW", chapterCounts: [43: 21]),
                                                  pending: .refresh, currentVerseId: 43_003_016),
                       .chapterOrRange("history", 43_003_016))
    }

    /// A jump to a verse of the same chapter leaves the reader there. A
    /// scroll to anywhere else, or one overtaken, names no verse.
    func testAFinishedVerseJumpIsThePlace() {
        var state = ReaderView.LoadState()
        state.scroll(to: 43_003_016, at: 300)
        XCTAssertEqual(state.scrollTargetY, 300)
        XCTAssertEqual(state.scrollVerseId, 43_003_016)
        XCTAssertEqual(state.finishScroll(), 43_003_016)
        XCTAssertNil(state.scrollTargetY)
        XCTAssertNil(state.finishScroll(), "Once")

        state.scroll(to: 43_003_016, at: 300)
        state.scrollTargetY = 500
        XCTAssertNil(state.finishScroll(), "Following the spoken verse since")
        state.scroll(to: 43_003_016, at: 300)
        _ = state.begin(.chapter(translationId: "BSB", book: 43, chapter: 4), navigation: .chapterOrRange("next_chapter", nil))
        XCTAssertNil(state.finishScroll(), "Another chapter since")
    }

    /// A verse the translation leaves out is looked for in its own chapter,
    /// though a plan reading, here John 3:14–4:2, holds two.
    func testAMissingVerseIsLookedForInItsOwnChapter() {
        let reading: [Int: CGFloat] = [43_003_014: 0, 43_003_015: 40, 43_003_017: 80, 43_004_001: 120, 43_004_002: 160]
        XCTAssertEqual(ReaderView.nearestVerse(to: 43_003_016, in: reading)?.verse, 43_003_015)
        XCTAssertEqual(ReaderView.nearestVerse(to: 43_003_016, in: reading)?.y, 40)
        XCTAssertEqual(ReaderView.nearestVerse(to: 43_003_002, in: reading)?.verse, 43_003_014, "None before it")
        XCTAssertEqual(ReaderView.nearestVerse(to: 43_004_009, in: reading)?.verse, 43_004_002)
        XCTAssertNil(ReaderView.nearestVerse(to: 43_005_001, in: reading), "Not here at all")
        XCTAssertNil(ReaderView.nearestVerse(to: 43_003_016, in: [:]))
    }

    /// Where a scroll by hand comes to rest is kept only while the passage on
    /// screen has that verse.
    func testOnlyAVerseOfThePassageShownIsKept() async throws {
        var state = ReaderView.LoadState()
        let row = TranslationVerse(translationId: "TEST", ref: 43_003_016, book: 43, chapter: 3, verse: 16, text: "For")
        let fetch = ReaderView.VerseFetch.chapter(translationId: "TEST", book: 43, chapter: 3)
        let chapter = try await ReaderView.LoadedVerses([row], translationId: "TEST")
        guard case let .read(_, generation) = state.begin(fetch, navigation: .chapterOrRange("current", nil))
        else { return XCTFail("Expected a chapter read") }
        XCTAssertFalse(state.isPlace(row.ref, translationId: "TEST"), "Not here yet")
        XCTAssertTrue(state.finish(.passage(chapter, missingBook: nil, translation: nil),
                                   generation: generation, translationId: "TEST"))
        XCTAssertTrue(state.isPlace(row.ref, translationId: "TEST"))
        XCTAssertFalse(state.isPlace(1_001_016, translationId: "TEST"), "Another window's")
        XCTAssertFalse(state.isPlace(row.ref, translationId: "OTHER"))
        _ = state.begin(fetch, navigation: .refresh)
        XCTAssertTrue(state.isPlace(row.ref, translationId: "TEST"), "Read again in place")
        _ = state.begin(.chapter(translationId: "TEST", book: 43, chapter: 4), navigation: .chapterOrRange("next_chapter", nil))
        XCTAssertFalse(state.isPlace(row.ref, translationId: "TEST"), "On the way to another chapter")
    }

    func testRemovalKeepsAPendingScrollToTheEndOfAPlanReading() {
        let fetch = ReaderView.VerseFetch.planReading(translationId: "OLD", startRef: 43_003_014, endRef: 43_003_018)
        let pending = ReaderView.Navigation.plan(scrollToEnd: true)
        XCTAssertEqual(fetch.navigationAfterRemoval(to: fetch.switching(to: "NEW"), pending: pending,
                                                    currentVerseId: 43_003_016), pending)
    }

    /// A reading counts as read once its verses are on the page: not when
    /// the read fails, nor when the reader has gone on before it lands.
    func testAReadingIsMarkedReadOnlyWhenItsVersesAreIn() async throws {
        let manager = HighlightManager(database: try UserModulesFixture.empty(in: self))
        let row = TranslationVerse(translationId: "TEST", ref: 1_001_001, book: 1, chapter: 1, verse: 1, text: "In the beginning")
        let passage = ReaderView.VerseFetch.Read.passage(
            try await ReaderView.LoadedVerses([row], translationId: "TEST"), missingBook: nil, translation: nil
        )
        let empty = ReaderView.VerseFetch.Read.passage(.empty, missingBook: 1, translation: nil)
        let end = 1_002_003
        let plan = ReaderView.VerseFetch.planReading(translationId: "TEST", startRef: row.ref, endRef: end)
        let range = ReaderView.VerseFetch.range(translationId: "TEST", startRef: row.ref, endRef: end)
        let chapter = ReaderView.VerseFetch.chapter(translationId: "TEST", book: 1, chapter: 1)
        var state = ReaderView.LoadState(), read: [String] = [], shown = "TEST"

        func begin(_ fetch: ReaderView.VerseFetch, _ navigation: ReaderView.Navigation, opening: String? = nil) throws -> Int {
            guard case let .read(fetch, generation) = state.begin(fetch, navigation: navigation, opening: opening)
            else { throw CocoaError(.featureUnsupported) }
            shown = fetch.place.translationId
            return generation
        }
        func land(_ result: ReaderView.VerseFetch.Read, _ generation: Int, _ navigation: ReaderView.Navigation) async {
            _ = await ReaderView.publish(
                result, generation: generation, navigation: navigation,
                state: Binding(get: { state }, set: { state = $0 }), translationId: shown,
                currentVerseId: row.ref, highlightManager: manager, markRead: {
                    XCTAssertFalse(state.isNavigating, "Marked before its verses are shown")
                    read.append($0)
                }
            )
        }

        for (fetch, navigation) in [(plan, ReaderView.Navigation.plan(scrollToEnd: false)), (range, .chapterOrRange("reading", nil))] {
            for landing in [passage, empty] {
                read = []
                await land(.unavailable, try begin(fetch, navigation, opening: "first"), navigation)
                XCTAssertEqual(read, [], "The read failed")
                // The library lists its translations again, which retries it.
                await land(landing, try begin(fetch, state.reloadNavigation), navigation)
                XCTAssertEqual(read, ["first"])
                // A reader who has since unticked it isn't overruled.
                await land(landing, try begin(fetch, .refresh), .refresh)
                await land(landing, try begin(fetch.switching(to: "OTHER"), navigation), navigation)
                XCTAssertEqual(read, ["first"])
            }

            // Failed in one translation, read in another.
            read = []
            await land(.unavailable, try begin(fetch, navigation, opening: "first"), navigation)
            await land(passage, try begin(fetch.switching(to: "OTHER"), navigation), navigation)
            XCTAssertEqual(read, ["first"])

            // Another reading, even of the same passage, or a chapter, overtakes it.
            read = []
            let overtaken = try begin(fetch, navigation, opening: "first")
            let second = try begin(fetch, navigation, opening: "second")
            await land(passage, overtaken, navigation)
            XCTAssertEqual(read, [])
            await land(passage, second, navigation)
            XCTAssertEqual(read, ["second"])
            await land(.unavailable, try begin(fetch, navigation, opening: "third"), navigation)
            let current = ReaderView.Navigation.chapterOrRange("current", nil)
            await land(passage, try begin(chapter, current), current)
            XCTAssertEqual(read, ["second"])
        }
    }

    func testAReferenceNamesAVerseOnlyInItsOwnChapter() {
        let genesis = NotesScope(moduleId: "notes", book: 1, chapter: 2)
        XCTAssertEqual(genesis.verse(1_002_001), 1)
        XCTAssertNil(genesis.verse(1_001_001), "Another chapter")
        XCTAssertNil(genesis.verse(2_002_001), "Another book's second chapter")
    }

    func testAddNoteInAnotherChapterMovesThePlaceThere() {
        func place(_ verse: Int) -> Int { SplitReaderView.place(addingNoteTo: verse, reading: 31_001_005) }
        XCTAssertEqual(place(31_001_020), 31_001_005, "The same chapter: the reader stays")
        XCTAssertEqual(place(31_002_001), 31_002_001)
        XCTAssertEqual(place(32_001_005), 32_001_005, "Jonah 1 follows Obadiah 1")
    }

    @Observable @MainActor fileprivate final class Request {
        var place = 0
        var note: Int?
        var isPanelVisible = true
        @ObservationIgnored var isReplaced = false
        @ObservationIgnored let source = PhoneVerseSource()
        @ObservationIgnored let notes = NotesPane()
        @ObservationIgnored let editor = NoteEditorHandle()
        @ObservationIgnored let store: NotesStore
        @ObservationIgnored let highlights: HighlightManager
        /// The panel is beside the passage, not below it: another, with
        /// notes of its own.
        var isBeside = false
        @ObservationIgnored let notesBeside = NotesPane()

        init(_ store: NotesStore) { (self.store, highlights) = (store, HighlightManager(database: store.database)) }
    }

    fileprivate struct Panel: View {
        @Bindable var request: Request
        let pane: PhoneStudyPane

        var body: some View {
            if request.isPanelVisible {
                if request.isBeside {
                    HStack { panel(request.notesBeside, NoteEditorHandle()) }
                } else {
                    panel(request.notes, request.editor)
                }
            }
        }

        private func panel(_ notes: NotesPane, _ editor: NoteEditorHandle) -> some View {
            ToolPanelView(
                verseSource: request.source, highlightManager: request.highlights,
                book: request.place / 1_000_000, chapter: request.place / 1_000 % 1_000,
                currentVerse: request.place % 1_000, readerTranslationId: "BSB",
                toolbarsHidden: .constant(false), toolbarsCollapsed: .constant(false),
                requestAddNoteForVerse: $request.note, pane: pane, notesPane: notes, panelNoteEditor: editor,
                notesStore: request.store
            )
            .environment(\.openingNotesModule, .constant("notes"))
            .modifier(PlaceAfterNote(
                source: request.source, place: { request.place }, isReplaced: { request.isReplaced },
                take: { request.place = $0 }, leave: { request.place = $0 }
            ))
        }
    }

    fileprivate struct Requests: View {
        @Bindable var request: Request

        var body: some View {
            Color.clear.modifier(AddNoteRequest(
                verse: $request.note, place: request.place, isPanelVisible: request.isPanelVisible
            ))
        }
    }

    /// A library of its own, with nothing in My Notes.
    private func notesStore() async throws -> NotesStore {
        let database = try UserModulesFixture.empty(in: self)
        try database.saveModule(Module(id: "notes", type: .notes, name: "Notes", filePath: "notes.lamp", isEditable: true))
        let manager = ModuleSyncManager(database: database)
        await manager.initialConflictLoad?.value
        return NotesStore(database: database, manager: manager)
    }

    private func show(_ view: some View) -> UIWindow {
        let scene = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first
        let window = scene.map { UIWindow(windowScene: $0) } ?? UIWindow(frame: UIScreen.main.bounds)
        window.rootViewController = UIHostingController(rootView: view)
        window.makeKeyAndVisible()
        return window
    }

    private func settle() async throws { try await Task.sleep(for: .milliseconds(300)) }

    /// A request the panel hasn't opened is let go once the reader is in
    /// another chapter, and not by a move to its own.
    func testARequestedNoteIsLetGoWhenTheReaderMovesOn() async throws {
        let request = Request(try await notesStore())
        request.place = 1_001_031
        let window = show(Requests(request: request))
        defer {
            window.isHidden = true
            window.rootViewController = nil
        }
        try await settle()
        // Asked for in the next chapter, which moves the place there.
        request.place = 1_002_001
        request.note = 1_002_001
        try await settle()
        XCTAssertEqual(request.note, 1_002_001)
        request.place = 1_002_009
        try await settle()
        XCTAssertEqual(request.note, 1_002_001, "The same chapter")
        request.place = 2_002_001
        try await settle()
        XCTAssertNil(request.note, "Another book")
    }

    /// A request left when the panel closes would turn it to Notes the next
    /// time it opened. One that opens the panel stands.
    func testARequestedNoteIsLetGoWhenThePanelCloses() async throws {
        let request = Request(try await notesStore())
        request.place = 1_002_001
        request.isPanelVisible = false
        let window = show(Requests(request: request))
        defer {
            window.isHidden = true
            window.rootViewController = nil
        }
        try await settle()
        request.isPanelVisible = true
        request.note = 1_002_001
        try await settle()
        XCTAssertEqual(request.note, 1_002_001)
        request.isPanelVisible = false
        try await settle()
        XCTAssertNil(request.note)
    }

    private func editorKeys(in view: UIView) -> [String] {
        [(view as? NoteEditorHostView)?.page?.documentKey].compactMap(\.self) + view.subviews.flatMap(editorKeys)
    }

    private func editorKey(in window: UIWindow) -> String? { editorKeys(in: window).first }

    /// As long as `Hosted.eventually`, for a window without one.
    private func wait(_ seconds: Double = 60, for condition: () -> Bool) async throws {
        let deadline = Date().addingTimeInterval(seconds)
        while !condition(), Date() < deadline { try await Task.sleep(for: .milliseconds(50)) }
    }

    /// With the page left at another chapter, the place stays while a note is
    /// open or a sheet asks about one, though the note under the sheet loses
    /// the focus and closes.
    func testThePlaceStaysUntilTheNoteAndItsSheetsClose() async throws {
        let suite = TemporaryDefaults()
        defer { withExtendedLifetime(suite) {} }
        let place = 1_002_005, left = 1_003_001
        let scope = { (notes: NotesPane) in notes.load.scope }
        let sheets: [(String, ((NotesPane) -> Void)?)] = [
            ("none", nil),
            ("Change Verses", { $0.versesAsked = scope($0).map { NoteTarget(scope: $0, sectionID: "v5") } }),
            ("Note on Verses", { $0.addAsked = scope($0) }),
            ("Delete", { $0.deletionAsked = scope($0).map { NoteDeletion(scope: $0, sectionID: "v5", maximized: false) } })
        ]
        let focus = NoteEditorFocus.shared
        for (name, ask) in sheets {
            let pane = PhoneStudyPane(defaults: suite.defaults, aiEnabled: false)
            pane.mode = .notes
            let request = Request(try await notesStore())
            request.place = place
            request.note = place
            request.source.publish(.empty, translationID: "BSB")
            let window = show(Panel(request: request, pane: pane))
            defer {
                window.isHidden = true
                window.rootViewController = nil
            }
            try await wait { editorKey(in: window)?.hasSuffix("|2|v5") == true && request.source.isNoteOpen }
            XCTAssertTrue(request.source.isNoteOpen, name)
            XCTAssertTrue(request.source.keepsPlace(place, from: left), name)

            ask?(request.notes)
            try await settle()
            // The note loses the focus, to the sheet if there is one.
            focus.typing = .note
            try await settle()
            focus.lastBlurredKey = scope(request.notes)?.editorKey("v5")
            focus.typing = nil
            try await wait { editorKey(in: window) == nil }
            XCTAssertNil(editorKey(in: window), "\(name): the note is still open")
            if ask != nil {
                try await settle()
                XCTAssertTrue(request.source.isNoteOpen, name)
                XCTAssertEqual(request.place, place, name)
                XCTAssertEqual(scope(request.notes)?.chapter, 2, name)
                XCTAssertTrue(request.notes.isAsking, name)
                (request.notes.versesAsked, request.notes.addAsked, request.notes.deletionAsked) = (nil, nil, nil)
            }
            try await wait { scope(request.notes)?.chapter == 3 }
            XCTAssertFalse(request.source.isNoteOpen, name)
            XCTAssertEqual(request.place, left, name)
            XCTAssertEqual(scope(request.notes)?.chapter, 3, name)
        }
    }

    /// A panel with the note on Genesis 2:5 open, and the page left at
    /// Genesis 3.
    private func holding(
        in store: NotesStore? = nil, _ body: (Hosted, Request, PhoneStudyPane) async throws -> Void
    ) async throws {
        let suite = TemporaryDefaults()
        defer { withExtendedLifetime(suite) {} }
        let pane = PhoneStudyPane(defaults: suite.defaults, aiEnabled: false)
        pane.mode = .notes
        let fixture = store == nil ? try await notesStore() : nil
        let request = Request(try XCTUnwrap(store ?? fixture))
        request.place = 1_002_005
        request.note = 1_002_005
        request.source.publish(.empty, translationID: "BSB")
        let shown = Hosted(Panel(request: request, pane: pane))
        defer { shown.close() }
        try await shown.eventually("the note") {
            editorKey(in: shown.window)?.hasSuffix("|2|v5") == true && request.source.isNoteOpen
        }
        XCTAssertTrue(request.source.keepsPlace(request.place, from: 1_003_001))
        try await body(shown, request, pane)
    }

    /// The note open loses the focus, which closes it.
    private func blur(_ request: Request) async throws {
        NoteEditorFocus.shared.typing = .note
        try await settle()
        NoteEditorFocus.shared.lastBlurredKey = request.notes.load.scope?.editorKey("v5")
        NoteEditorFocus.shared.typing = nil
    }

    private func isUp(_ shown: Hosted) -> Bool { shown.window.rootViewController?.presentedViewController != nil }

    /// Its verses changed, the note open under the sheet has another name:
    /// the panel closes it and lets the place go.
    func testChangingTheVersesOfAnOpenNoteLetsThePlaceGo() async throws {
        try await holding { shown, request, _ in
            request.notes.versesAsked = request.notes.load.scope.map { NoteTarget(scope: $0, sectionID: "v5") }
            try await shown.eventually("the sheet") { isUp(shown) }
            // The sheet was asked for without its verses, so they are verse 1.
            try await shown.press("Save")
            XCTAssertEqual(request.notes.sections.map(\.id), ["general", "v1"])
            try await shown.eventually("the place to be let go") { !request.source.isNoteOpen }
            try await shown.eventually("the next chapter") { request.notes.load.scope?.chapter == 3 }
            XCTAssertEqual(request.place, 1_003_001)
        }
    }

    /// The page has been scrolled to another chapter, and the note closes with
    /// its panel: the panel beside the passage has that chapter's notes, and
    /// the words once the reader is back.
    func testAPanelMovedWithThePageAtAnotherChapterShowsTheNotesThere() async throws {
        let store = try await notesStore()
        try await holding(in: store) { shown, request, _ in
            request.notes.debounce = { try await Task.sleep(for: .seconds(3_600)) }
            try await shown.eventually("the editor") { shown.find(NoteEditorHostView.self)?.isShowingDocument == true }
            request.editor.run("insertScriptureQuote('Genesis 2:5', 'Just typed')")
            request.isBeside = true
            try await shown.eventually("the notes of the page's chapter") { request.notesBeside.load.scope?.chapter == 3 }
            XCTAssertEqual(request.place, 1_003_001)
            try await shown.eventually("the words in the store") {
                try await store.all(moduleId: "notes").contains { $0.content.contains("Just typed") }
            }
            request.place = 1_002_005
            try await shown.eventually("the words in the other panel") {
                request.notesBeside.sections.contains { $0.content.contains("Just typed") }
            }
        }
    }

    /// Split Right and Split Below put another panel in this one's place. It
    /// has the words just typed, whether or not the editor has reported them.
    /// A panel that closes, with none in its place, stores them too.
    func testAPanelThatGoesKeepsTheWordsJustTyped() async throws {
        for (isMoved, isReported) in [(true, false), (true, true), (false, false), (false, true)] {
            let name = "moved: \(isMoved), reported: \(isReported)"
            let store = try await notesStore()
            try await holding(in: store) { shown, request, _ in
                // Nothing is saved for having waited.
                request.notes.debounce = { try await Task.sleep(for: .seconds(3_600)) }
                try await shown.eventually("the editor") { shown.find(NoteEditorHostView.self)?.isShowingDocument == true }
                request.editor.run("insertScriptureQuote('Genesis 2:5', 'Just typed')")
                if isReported {
                    try await shown.eventually("the words, \(name)") {
                        request.notes.sections.contains { $0.content.contains("Just typed") }
                    }
                    XCTAssertTrue(request.notes.hasUnsavedNotes, name)
                }
                // The page is at the note's own chapter.
                if isMoved { XCTAssertFalse(request.source.keepsPlace(request.place, from: 1_002_001), name) }
                if isMoved { request.isBeside = true } else { request.isPanelVisible = false }
                try await shown.eventually("the words in the store, \(name)") {
                    try await store.all(moduleId: "notes").contains { $0.content.contains("Just typed") }
                }
                if isMoved {
                    try await shown.eventually("the words in the other panel, \(name)") {
                        request.notesBeside.sections.contains { $0.content.contains("Just typed") }
                    }
                    XCTAssertEqual(request.place, 1_002_005, name)
                } else {
                    XCTAssertTrue(request.notes.isClosed, name)
                    request.isPanelVisible = true
                    try await shown.eventually("the panel again, \(name)") { !request.notes.isClosed }
                }
            }
        }
    }

    /// A reader left with a note open reopens at the verse its page was at.
    /// One a link has replaced leaves the place to the link's, even where
    /// that is the verse it kept.
    func testAReaderLeftWithANoteOpenLeavesThePagesVerse() async throws {
        for link in [nil, 43_003_016, 1_002_005] {
            try await holding { shown, request, _ in
                if let link {
                    request.place = link
                    request.isReplaced = true
                }
                request.isPanelVisible = false
                try await shown.eventually("the panel to go") { !request.source.isNoteOpen }
                try await settle()
                XCTAssertEqual(request.place, link ?? 1_003_001)
            }
        }
    }

    /// The footnote sheet keeps the place by itself, whatever tool shows.
    func testTheFootnoteSheetKeepsThePlaceUntilItCloses() async throws {
        try await holding { shown, request, pane in
            request.editor.onFootnote?()
            try await shown.eventually("the sheet") { isUp(shown) }
            pane.mode = .verse
            try await settle()
            XCTAssertTrue(request.source.isNoteOpen)
            XCTAssertEqual(request.place, 1_002_005)
            try await shown.press("Cancel")
            try await shown.eventually("the place to be let go") { !request.source.isNoteOpen }
            try await shown.eventually("the page's place") { request.place == 1_003_001 }
        }
    }

    /// Notes shown over the reader stay in their chapter as a note closes,
    /// go to one the reader is sent to, and let the place go however they
    /// are left.
    func testNotesShownOverTheReaderKeepThePlaceUntilTheyAreLeft() async throws {
        let ways: [(String, (Hosted, Request) -> Void)] = [
            ("put back", { $1.notes.isMaximized = false }),
            ("swiped away", { shown, _ in
                guard let sheet = shown.window.rootViewController?.presentedViewController,
                      let presentation = sheet.presentationController else { return XCTFail("No sheet") }
                sheet.dismiss(animated: false) { presentation.delegate?.presentationControllerDidDismiss?(presentation) }
            })
        ]
        for (name, leave) in ways {
            for isSent in [false, true] {
                try await holding { shown, request, _ in
                    request.notes.isMaximized = true
                    try await shown.eventually("the sheet") { isUp(shown) }
                    try await blur(request)
                    try await settle()
                    XCTAssertTrue(request.source.isNoteOpen, name)
                    XCTAssertEqual(request.place, 1_002_005, name)
                    XCTAssertEqual(request.notes.load.scope?.chapter, 2, name)
                    if isSent {
                        request.place = 1_004_001
                        try await shown.eventually("the chapter sent to") { request.notes.load.scope?.chapter == 4 }
                        XCTAssertTrue(request.notes.isMaximized, name)
                    }
                    leave(shown, request)
                    try await shown.eventually("the place to be let go") { !request.source.isNoteOpen }
                    XCTAssertFalse(request.notes.isMaximized, name)
                    try await settle()
                    XCTAssertEqual(request.place, isSent ? 1_004_001 : 1_003_001, name)
                }
            }
        }
        // The panel closed under them.
        try await holding { shown, request, _ in
            request.notes.isMaximized = true
            try await shown.eventually("the sheet") { isUp(shown) }
            request.isPanelVisible = false
            try await shown.eventually("the place to be let go") { !request.source.isNoteOpen }
        }
    }

    /// The note a sheet's verses overlap opens as the sheet closes, scrolled
    /// to, in the chapter the place has stayed at.
    func testEditingTheNoteInTheWayOpensIt() async throws {
        let watchdog = VerseListFocusTests.Watchdog()
        defer { withExtendedLifetime(watchdog) {} }
        for changing in [false, true] {
            watchdog.now("the sheet asked for to change the verses: \(changing)")
            try await holding { shown, request, _ in
                ScrollSyncCoordinator.shared.readerDidScrollToVerse(1_002_002)
                if changing {
                    request.notes.versesAsked = request.notes.load.scope.map { NoteTarget(scope: $0, sectionID: "v5") }
                } else {
                    request.notes.addAsked = request.notes.load.scope
                }
                // Out of order, the note on verse 1 is far out of sight.
                request.notes.sections = (2...40).map { .verse($0, content: "") } + [.verse(1, content: "")]
                try await shown.eventually("the sheet") { isUp(shown) }
                request.notes.editInstead(.verse(1, content: ""))
                try await shown.eventually("the note") { editorKeys(in: shown.window).contains { $0.hasSuffix("|2|v1") } }
                try await shown.eventually("the sheet to close") { !isUp(shown) }
                XCTAssertTrue(request.source.isNoteOpen)
                XCTAssertEqual(request.place, 1_002_005)
            }
        }
    }

    /// Another tool over an open note lets the place go.
    func testANoteUnderAnotherToolDoesNotKeepThePlace() async throws {
        let suite = TemporaryDefaults()
        defer { withExtendedLifetime(suite) {} }
        let pane = PhoneStudyPane(defaults: suite.defaults, aiEnabled: false)
        pane.mode = .notes
        let request = Request(try await notesStore())
        request.place = 1_002_005
        request.note = 1_002_005
        let window = show(Panel(request: request, pane: pane))
        defer {
            window.isHidden = true
            window.rootViewController = nil
        }
        try await wait { request.source.isNoteOpen }
        XCTAssertTrue(request.source.isNoteOpen)
        pane.mode = .verse
        try await wait { !request.source.isNoteOpen }
        XCTAssertFalse(request.source.isNoteOpen)
    }

    /// The panel holds a request until it has the notes of that verse's
    /// chapter, whether the chapter or only the book is another.
    func testThePanelOpensARequestedNoteOnlyInItsOwnChapter() async throws {
        let suite = TemporaryDefaults()
        defer { withExtendedLifetime(suite) {} }
        for (first, asked, note) in [(1_001_001, 1_002_001, "|1|2|v1"), (31_001_001, 32_001_002, "|32|1|v2"),
                                    (19_002_001, 19_003_000, "|19|3|general")] {
            let pane = PhoneStudyPane(defaults: suite.defaults, aiEnabled: false)
            pane.mode = .notes
            let request = Request(try await notesStore())
            request.place = first
            let otherWindow = PhoneVerseSource()
            let window = show(Panel(request: request, pane: pane))
            defer {
                window.isHidden = true
                window.rootViewController = nil
            }
            func key() -> String? { editorKey(in: window) }

            // Its own chapter's notes are in once a note there opens.
            request.note = first
            try await wait { key() != nil && request.note == nil }
            XCTAssertNil(request.note)
            XCTAssertTrue(try XCTUnwrap(key()).hasSuffix("|v1"))
            XCTAssertTrue(request.source.isNoteOpen)

            request.note = asked
            try await wait(0.5) { request.note == nil }
            XCTAssertEqual(request.note, asked, "Opened on another chapter's notes")

            request.place = asked
            try await wait { key()?.hasSuffix(note) == true }
            XCTAssertNil(request.note)
            XCTAssertTrue(try XCTUnwrap(key()).hasSuffix(note), "\(asked) opened \(key() ?? "none")")
            XCTAssertTrue(request.source.isNoteOpen)
            XCTAssertFalse(otherWindow.isNoteOpen)

            // Closing the panel closes its note.
            request.isPanelVisible = false
            try await wait { !request.source.isNoteOpen }
            XCTAssertFalse(request.source.isNoteOpen)
        }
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
    func testANotesPassagesAreInItsOwnTranslation() async throws {
        let ref = 19_022_001
        var row = TranslationVerse(translationId: "LXX", ref: ref, book: 19, chapter: 22, verse: 1, text: "The Lord")
        row.footnotesJson = #"""
            [{"id":"a","content":{"text":"See Psalm 21:1.","annotations":[
                {"type":"scripture","start":4,"end":14,"data":{"sv":19021001}}
            ]}}]
            """#
        row.footnoteRefsJson = #"[{"id":"a","offset":0}]"#
        let held = try await ReaderView.LoadedVerses([row], translationId: "LXX")
        let link = LampReaderNoteLink(verse: ref, kind: .footnote, index: 0)
        let found = try XCTUnwrap(held.openedNote(link, showsCrossReferences: true))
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

@MainActor
final class PhoneVerseToolTests: XCTestCase {
    func testVerseFollowsSelectionThenReadingLineAcrossChapters() throws {
        let source = PhoneVerseSource()
        source.publish(.empty, translationID: "TEST")
        let first = try XCTUnwrap(source.request(visible: 19_003_000, canonical: false))
        XCTAssertEqual(first.reference, 19_003_000)
        source.selected = 19_003_004
        let chosen = try XCTUnwrap(source.request(visible: 19_003_000, canonical: false))
        XCTAssertEqual(chosen.reference, 19_003_004)
        XCTAssertNotEqual(chosen, first)
        source.selected = nil
        let next = try XCTUnwrap(source.request(visible: 19_004_004, canonical: false))
        XCTAssertEqual(next.reference, 19_004_004)
        XCTAssertNotEqual(chosen, next)
        source.selected = 19_004_002
        source.begin(translationID: "TEST", refreshing: false)
        XCTAssertNil(source.request(visible: 19_004_001, canonical: false))
        XCTAssertNil(source.selected)
        source.failed()
        guard case .unavailable = source.content else { return XCTFail("A failed read left the pane loading") }
    }

    func testVerseFollowsProgrammaticAndLinkedScrollAfterSelection() {
        let source = PhoneVerseSource()
        source.publish(.empty, translationID: "TEST")
        source.selected = 1_001_019
        source.read(1_001_017, linked: false)
        XCTAssertEqual(source.request(visible: 1_001_001, canonical: false)?.reference, 1_001_019)
        source.selected = nil
        XCTAssertEqual(source.request(visible: 1_001_001, canonical: false)?.reference, 1_001_017)
        source.selected = 1_001_019
        source.read(1_001_003, linked: true)
        XCTAssertEqual(source.request(visible: 1_001_001, canonical: false)?.reference, 1_001_003)
        source.settled()
        XCTAssertEqual(source.request(visible: 1_001_007, canonical: false)?.reference, 1_001_007)
        source.read(1_001_008, linked: false)
        source.begin(translationID: "TEST", refreshing: false)
        source.publish(.empty, translationID: "TEST")
        XCTAssertEqual(source.request(visible: 1_002_001, canonical: false)?.reference, 1_002_001)
    }

    /// While a note is open, a page left at another chapter doesn't take the
    /// place, and with it the panel, there until the note closes.
    func testThePlaceStaysWithAnOpenNoteUntilItCloses() {
        let source = PhoneVerseSource(), place = 1_002_001
        func open() { source.isNoteOpen = true }
        func close(at place: Int) -> Int? {
            source.isNoteOpen = false
            return source.verseWaiting(at: place)
        }
        source.publish(.empty, translationID: "TEST")
        XCTAssertFalse(source.keepsPlace(place, from: 1_001_030), "No note is open")
        XCTAssertNil(close(at: place))

        open()
        XCTAssertFalse(source.keepsPlace(place, from: 1_002_009), "An ordinary scroll in the note's chapter")
        XCTAssertNil(close(at: place))

        open()
        XCTAssertTrue(source.keepsPlace(place, from: 1_001_030))
        XCTAssertTrue(source.keepsPlace(place, from: 1_001_031))
        XCTAssertEqual(source.request(visible: place, canonical: false)?.reference, 1_001_031, "Verse follows the page")
        XCTAssertEqual(close(at: place), 1_001_031, "The page's verse is the place now")
        XCTAssertNil(close(at: place))

        // Another verse was scrolled to meanwhile, by a link perhaps.
        open()
        XCTAssertTrue(source.keepsPlace(place, from: 1_001_030))
        source.read(1_002_002, linked: false)
        XCTAssertEqual(close(at: place), 1_002_002)

        // Back in the note's chapter by hand, which is an ordinary scroll.
        open()
        XCTAssertTrue(source.keepsPlace(place, from: 1_001_030))
        XCTAssertFalse(source.keepsPlace(place, from: place))
        XCTAssertNil(close(at: place))

        // The note closed because the reader went elsewhere, or the text changed.
        open()
        XCTAssertTrue(source.keepsPlace(place, from: 1_001_030))
        XCTAssertNil(close(at: 1_003_001))
        open()
        XCTAssertTrue(source.keepsPlace(place, from: 1_001_030))
        source.begin(translationID: "OTHER", refreshing: true)
        XCTAssertNil(close(at: place))
    }

    func testVerseWordColorForSurfaceFormsAndLexiconLinks() {
        for word in ["בְּרֵאשִׁ֖ית", "ἀρχῇ"] {
            XCTAssertEqual(PhoneVerseTool.wordColor(word), .lampOriginalLanguage)
        }
        XCTAssertEqual(PhoneVerseTool.wordColor("beginning"), .primary)
    }

    func testVerseRefreshAndTranslationChangeRetireOldFootnotes() throws {
        let source = PhoneVerseSource()
        let original = "caf\u{e9}", other = "cafe\u{301}"
        source.publish(.empty, translationID: original)
        source.selected = 43_001_001
        let first = try XCTUnwrap(source.request(visible: 43_001_002, canonical: false))
        source.begin(translationID: original, refreshing: true)
        source.failed()
        XCTAssertEqual(source.request(visible: 43_001_002, canonical: false), first)
        source.publish(.empty, translationID: original)
        XCTAssertNotEqual(source.request(visible: 43_001_002, canonical: false), first)
        source.begin(translationID: other, refreshing: true)
        XCTAssertNil(source.request(visible: 43_001_001, canonical: false))
        source.publish(.empty, translationID: other)
        let second = try XCTUnwrap(source.request(visible: 43_001_001, canonical: false))
        XCTAssertNotEqual(first.translation, second.translation)
    }

    func testVerseChangeShowsWordsAndPassagesWhileNotesArePending() async throws {
        let first = ReaderNoteSheetTests.firstVerse()
        var next = first
        next.ref = 43_001_002
        next.verse = 2
        next.text = "He was with God"
        next.annotationsJson = #"[{"type":"strongs","start":12,"end":15,"data":{"strongs":"G2316","sv":1001001}}]"#
        let passage = try await ReaderView.LoadedVerses([first, next], translationId: "TEST", bookNames: [43: "Jean"])
        let source = PhoneVerseSource()
        source.publish(passage, translationID: "TEST")
        let original = try XCTUnwrap(source.request(visible: first.ref, canonical: false))
        let loaded = original.notes(in: passage)
        XCTAssertFalse(loaded.footnotes.isEmpty)

        source.read(next.ref, linked: false)
        let request = try XCTUnwrap(source.request(visible: first.ref, canonical: false))
        let display = try XCTUnwrap(request.display(in: passage, loaded: loaded))
        XCTAssertFalse(display.loading)
        XCTAssertEqual(display.noteRequest, request)
        let group = try XCTUnwrap(display.groups.first)
        XCTAssertEqual(group.title, "Jean 1:2")
        XCTAssertEqual(group.lexical.map(\.text), ["God"])
        XCTAssertEqual(group.scripture.map(\.startReference), [1_001_001])
        XCTAssertTrue(group.footnotes.isEmpty)
    }

    func testVerseGroupsMatchCoreBeforeAndAfterNotes() async throws {
        var row = ReaderNoteSheetTests.firstVerse()
        row.annotationsJson = #"""
            [{"type":"scripture","start":0,"end":2,"data":{"sv":62001001}},
             {"type":"strongs","start":7,"end":16,"data":{"strongs":"G746","lemma":"ἀρχή","sv":1001001,"ev":1001003}},
             {"type":"word","start":21,"end":24,"data":{"gloss":"the"}}]
            """#
        var other = row
        other.ref = 43_002_001
        other.chapter = 2
        other.footnotesJson = #"[{"id":"a","content":"Other chapter"}]"#
        let passage = try await ReaderView.LoadedVerses([other, row], translationId: "TEST", bookNames: [43: "John"])
        for canonical in [true, false] {
            let request = PhoneVerseRequest(translation: LampExactID("TEST"), reference: row.ref,
                                            revision: 1, canonical: canonical)
            let initial = try XCTUnwrap(request.display(in: passage, loaded: nil))
            let verse = LampVerse(id: row.ref, number: 1, text: row.text, beginsParagraph: false,
                                  annotations: LampVerseAnnotation.decode(annotationsJSON: row.annotationsJson,
                                                                         verseText: row.text), hasFootnotes: true)
            let core = LampVerseStudy(bookName: "John", chapterNumber: 1, verse: verse,
                                      canonicalCrossReferenceOrder: canonical)
            XCTAssertEqual(initial.groups, core.annotationGroups)
            let groups = try XCTUnwrap(request.display(in: passage, loaded: request.notes(in: passage))).groups
            XCTAssertEqual(groups, core.groups(footnotes: [
                LampVerseFootnote(id: "b", content: "Or the Word"),
                LampVerseFootnote(id: "a", content: "Greek logos")
            ]))
            let group = try XCTUnwrap(groups.first)
            XCTAssertEqual(group.title, "John 1:1")
            XCTAssertEqual(group.lexical.map(\.text), ["beginning", "the"])
            let range = LampTranslationPassage(translationID: "TEST", startReference: 1_001_001, endReference: 1_001_003)
            let later = LampTranslationPassage(translationID: "TEST", startReference: 62_001_001)
            XCTAssertEqual(request.passages(group), canonical ? [range, later] : [later, range])
        }
    }

    func testVerseOmitsEmptyGroupsAndKeepsNotesAlone() async throws {
        var row = ReaderNoteSheetTests.firstVerse()
        let request = PhoneVerseRequest(translation: LampExactID("TEST"), reference: row.ref, revision: 1, canonical: false)
        for notes in [true, false] {
            if !notes { row.footnotesJson = "[]" }
            let passage = try await ReaderView.LoadedVerses([row], translationId: "TEST")
            let initial = try XCTUnwrap(request.display(in: passage, loaded: nil))
            XCTAssertTrue(initial.loading)
            let groups = try XCTUnwrap(request.display(in: passage, loaded: request.notes(in: passage))).groups
            XCTAssertEqual(groups.count, notes ? 1 : 0)
            if notes { XCTAssertEqual(groups.first?.footnotes.count, 2) }
        }
    }

    func testVerseWordCarriesReaderKeysGlossAndLetteredSense() throws {
        let tag = LampVerseAnnotation(kind: "strongs", startOffset: 0, endOffset: 7, text: "created",
                                      strongs: "H853,H01254", morphology: "V", lemma: "בָּרָא",
                                      gloss: "create", subKey: "H853,H1254a")
        let word = try XCTUnwrap(PhoneVerseRequest.word(tag))
        XCTAssertEqual(word.text, "created")
        XCTAssertEqual(word.strongs, ["H1254"])
        XCTAssertEqual(word.subKeys, ["H1254a"])
        XCTAssertEqual(word.morphology, "V")
        XCTAssertEqual(word.gloss, "create")
        XCTAssertNil(PhoneVerseRequest.word(.init(kind: "word", startOffset: 0, endOffset: 1, gloss: "a")))
    }
}

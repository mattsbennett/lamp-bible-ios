import LampCore
import LampModuleKit
import XCTest
@testable import Lamp_Bible

@MainActor
final class LampScreenHeaderTests: XCTestCase {
    func testPresentationHeaderOnlyOffersEndPresentationEvenInASheet() {
        for inSheet in [false, true] {
            XCTAssertEqual(WritingHeader(mode: .present, inSheet: inSheet), .endPresentation)
            for mode in [DevotionalViewMode.read, .edit] {
                XCTAssertEqual(WritingHeader(mode: mode, inSheet: inSheet), inSheet ? .sheet : .screen)
            }
        }
    }

    func testTitleStaysCentredBetweenUnequalEnds() {
        for (left, right) in [(44, 0), (44, 96), (120, 96), (0, 0)] {
            let frame = LampHeaderGeometry.titleFrame(width: 393, leading: CGFloat(left),
                                                      trailing: CGFloat(right), ideal: 71)
            XCTAssertEqual(frame.midX, 196.5)
            XCTAssertEqual(frame.width, 71)
        }
    }

    func testLongTitleTruncatesBeforeItCanMove() {
        let frame = LampHeaderGeometry.titleFrame(width: 393, leading: 44, trailing: 44, ideal: 400)
        XCTAssertEqual(frame.width, 257)
        XCTAssertEqual(frame.midX, 196.5)
        XCTAssertEqual(frame.minX, 16 + 44 + 8)
    }

    func testPlanTitleClearsReadAloudAndMore() {
        let frame = LampHeaderGeometry.titleFrame(width: 393, leading: 44, trailing: 44 + 8 + 44, ideal: 400)
        XCTAssertEqual(frame.width, 153)
        XCTAssertEqual(frame.midX, 196.5)
        XCTAssertEqual(frame.maxX, 281 - 8)
    }

    func testBackNamesTheNearestDestination() {
        let nav = AppNavigator()
        nav.open(.passage(.init(verseID: 43_011_035)))
        XCTAssertEqual(LampHeaderHistory(nav).backLabel, "Back to Today")
        nav.open(.search)
        XCTAssertEqual(LampHeaderHistory(nav).backLabel, "Back to John 11")
        nav.updatePassage(at: 43_012_001)
        XCTAssertEqual(LampHeaderHistory(nav).backLabel, "Back to John 12")
    }

    func testLongPressListsTheNavigatorsStepsNearestFirst() throws {
        let nav = AppNavigator()
        let reader = AppNavigator.Screen.passage(.init(verseID: 43_011_001))
        nav.open(reader)
        nav.open(.books)
        nav.open(.book(LampExactID("book")))
        XCTAssertEqual(nav.currentPlace, .books)
        let menu = LampHeaderHistory(nav)
        XCTAssertEqual(menu.steps.map(\.displayName), nav.backList.map(\.displayName))
        XCTAssertEqual(menu.steps.map(\.displayName), ["Books", "John 11", "Today"])
        nav.pop(to: menu.steps[1])
        XCTAssertEqual(nav.path, [reader])
        XCTAssertEqual(LampHeaderHistory(nav).steps.map(\.displayName), ["Today"])
        nav.pop(to: try XCTUnwrap(menu.steps.last))
        XCTAssertTrue(nav.path.isEmpty)
    }

    func testReturningToTheReaderDoesNotRestartItsPlan() {
        let date = Date(timeIntervalSince1970: 1_700_000_000)
        XCTAssertEqual(ReaderAppearance.action(openedFor: nil, date: date), .opening)
        XCTAssertEqual(ReaderAppearance.action(openedFor: date, date: date), .resume)
        XCTAssertEqual(ReaderAppearance.action(openedFor: date, date: date.addingTimeInterval(86_400)), .changedDay)
    }

    func testReturningToSearchKeepsTheHitsTranslationOrClearsThem() {
        let state = SearchStateManager()
        state.bibleTranslationID = "KJV"
        state.bibleResultsVisible = true
        XCTAssertEqual(state.resumeTranslation(host: nil, installed: ["BSB", "KJV"]), "KJV")
        XCTAssertTrue(state.bibleResultsVisible)
        XCTAssertNil(state.resumeTranslation(host: "BSB", installed: ["BSB", "KJV"]))
        XCTAssertFalse(state.bibleResultsVisible)
        state.bibleTranslationID = "KJV"
        state.bibleResultsVisible = true
        XCTAssertNil(state.resumeTranslation(host: nil, installed: ["BSB"]))
        XCTAssertFalse(state.bibleResultsVisible)
    }

    /// A search made in a translation not here is read in another, and kept
    /// as its own until the reader chooses what to search.
    func testAReplayedSearchIsKeptUnderTheTranslationItWasMadeIn() {
        let state = SearchStateManager()
        XCTAssertEqual(state.replay("KJV") { _ in "BSB" }, "BSB")
        XCTAssertEqual(state.asked(for: "BSB"), "KJV")
        XCTAssertEqual(state.asked(for: "ASV"), "ASV")
        state.bibleTranslationID = "BSB"
        state.bibleResultsVisible = true
        XCTAssertEqual(state.resumeTranslation(host: nil, installed: ["BSB"]), "BSB")
        XCTAssertEqual(state.asked(for: "BSB"), "KJV", "Coming back to its results")
        state.endStandIn()
        XCTAssertEqual(state.asked(for: "BSB"), "BSB")
        XCTAssertEqual(state.replay("KJV") { _ in "BSB" }, "BSB")
        XCTAssertEqual(state.replay("KJV") { $0 }, "KJV", "It has come")
        XCTAssertEqual(state.asked(for: "BSB"), "BSB")
        for words in ["", "love"] {
            XCTAssertEqual(state.replay("KJV") { _ in "BSB" }, "BSB")
            state.bibleSearchText = "faith"
            state.typeBibleSearch("faith")
            XCTAssertEqual(state.asked(for: "BSB"), "KJV", "The field gave back the replay's words")
            state.typeBibleSearch(words)
            XCTAssertEqual(state.bibleSearchText, words)
            XCTAssertEqual(state.asked(for: "BSB"), "BSB", "A search of its own")
        }
        XCTAssertEqual(state.replay("BSBs") { _ in "BSB" }, "BSB")
        XCTAssertEqual(state.asked(for: "BSB"), "BSB", "A renamed one is itself")
    }

    func testLeavingSearchDoesNotLeaveTheSpinnerOrStaleHits() {
        let state = SearchStateManager()
        state.bibleResultsVisible = true
        state.cancelPendingSearch()
        XCTAssertTrue(state.bibleResultsVisible)
        state.isSearching = true
        state.cancelPendingSearch()
        XCTAssertFalse(state.isSearching)
        XCTAssertFalse(state.bibleResultsVisible)
    }

    func testAWritingOpenedAsAScreenKeepsSearchBeneath() async {
        let nav = AppNavigator()
        let reader = AppNavigator.Screen.passage(.init(verseID: 43_011_001))
        nav.open(reader)
        nav.open(.search)
        let writing = Devotional(meta: .init(id: "piece", title: "A writing", created: 1, lastModified: 1))
        await nav.openWriting(asScreen: true) {
            LinkedWriting(devotional: writing, moduleId: "test")
        }.value
        XCTAssertNil(nav.presented)
        XCTAssertEqual(nav.currentPlace, .writing)
        XCTAssertEqual(nav.path.count, 3)
        nav.pop()
        XCTAssertEqual(nav.path, [reader, .search])
    }
}

import XCTest
import LampModuleKit
@testable import Lamp_Bible

@MainActor
final class AppNavigatorTests: XCTestCase {
    func testOpeningReplacesTheItemWithOrWithoutAReader() {
        let nav = AppNavigator()
        nav.open(.books)
        nav.open(.writings)
        XCTAssertEqual(nav.path, [.writings])

        let reader = AppNavigator.Screen.passage(.init(verseID: 43_011_001))
        nav.open(reader)
        nav.open(.decks)
        nav.stack.append(.books)
        XCTAssertEqual(nav.path, [reader, .books])
        var closed = false
        nav.present(.importedDecks) { closed = true }
        XCTAssertEqual(nav.path, [reader])
        let sheet = nav.presentation(fullScreen: false)
        XCTAssertNotNil(sheet.wrappedValue)
        nav.present(.book(BookLinkedBook(
            moduleID: "book", place: BookPlaceLink(moduleID: "book", sectionID: "one", blockID: nil)
        )))
        XCTAssertTrue(closed)
        sheet.wrappedValue = nil
        nav.presentation(fullScreen: false).wrappedValue = nil
        XCTAssertNotNil(nav.presentation(fullScreen: true).wrappedValue)
        XCTAssertEqual(nav.path, [reader])
        nav.open(.search)
        XCTAssertNil(nav.presented)
        XCTAssertEqual(nav.path, [reader, .search])
    }

    func testBackListNamesTheCurrentChapterThenToday() {
        let nav = AppNavigator()
        XCTAssertTrue(nav.backList.isEmpty)
        nav.open(.passage(.init(verseID: 43_010_001)))
        XCTAssertEqual(nav.backList.map(\.displayName), ["Today"])
        nav.updatePassage(at: 43_011_035)
        nav.open(.books)
        XCTAssertEqual(nav.backList.map(\.displayName), ["John 11", "Today"])
    }

    func testPopAndBackMenuKeepTheOriginalReaderOrReturnHome() {
        let nav = AppNavigator()
        let reader = AppNavigator.Screen.passage(.init(
            verseID: 43_011_001, planMode: true, planID: LampExactID("plan")
        ))
        nav.open(reader)
        nav.open(.books)
        nav.pop()
        XCTAssertEqual(nav.path, [reader])
        nav.present(.importedDecks)
        nav.pop(to: .passage("John 11"))
        XCTAssertNil(nav.presented)
        XCTAssertEqual(nav.path, [reader])
        nav.open(.search)
        nav.pop(to: .today)
        XCTAssertTrue(nav.path.isEmpty)
        nav.open(.settings)
        nav.stack = []
        XCTAssertTrue(nav.backList.isEmpty)
        nav.pop()
        XCTAssertTrue(nav.path.isEmpty)
    }
}

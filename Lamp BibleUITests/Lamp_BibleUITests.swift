import XCTest

final class Lamp_BibleUITests: XCTestCase {
    override func setUpWithError() throws {
        continueAfterFailure = false
    }

    func testLaunchOffersNavigationAndCanOpenSettings() {
        let app = XCUIApplication()
        app.launch()
        let settings = app.buttons["Settings"]
        XCTAssertTrue(settings.waitForExistence(timeout: 15))
        XCTAssertTrue(app.buttons["Read"].exists)
        XCTAssertTrue(app.buttons["Search"].exists)
        settings.tap()
        XCTAssertTrue(app.navigationBars["Settings"].waitForExistence(timeout: 5))
    }

    // Each screen below is pushed onto Today's stack. A screen that wraps
    // itself in a NavigationStack of its own appears and is taken away at
    // once, leaving Today in front.

    func testReadOpensTheReader() {
        let app = launchOnToday()
        app.buttons["Read"].firstMatch.tap()
        XCTAssertTrue(readerTitle(containing: "Genesis 1", in: app).waitForExistence(timeout: 10))
        XCTAssertFalse(app.buttons["Reading Plan"].exists, "Today is still in front")
        keepScreenshot("reader-from-read")
    }

    func testSettingsOpensTheModuleManager() {
        let app = launchOnToday()
        app.buttons["Settings"].tap()
        XCTAssertTrue(app.navigationBars["Settings"].waitForExistence(timeout: 5))
        keepScreenshot("settings")
        app.buttons["Manager"].tap()
        XCTAssertTrue(app.navigationBars["Modules"].waitForExistence(timeout: 10))
        keepScreenshot("module-manager")
    }

    func testVerseLinkOpensTheReader() {
        let app = launchOnToday()
        app.open(URL(string: "lampbible://verse/43011001?translation=BSB")!)
        let prompt = XCUIApplication(bundleIdentifier: "com.apple.springboard").buttons["Open"]
        if prompt.waitForExistence(timeout: 5) { prompt.tap() }
        XCTAssertTrue(readerTitle(containing: "John 11", in: app).waitForExistence(timeout: 10))
        XCTAssertFalse(app.buttons["Reading Plan"].exists, "Today is still in front")
        keepScreenshot("reader-from-link")
    }

    func testLibraryOpensSearch() { assertLibraryPush("search") }
    func testLibraryOpensBooks() { assertLibraryPush("books") }
    func testLibraryOpensWriting() { assertLibraryPush("writing") }
    func testLibraryOpensDecks() { assertLibraryPush("decks") }
    func testLibraryOpensReadingPlans() { assertLibraryPush("plans") }

    private func assertLibraryPush(_ place: String) {
        let app = launchOnToday()
        let library = app.buttons["Library"]
        XCTAssertTrue(library.waitForExistence(timeout: 5))
        library.tap()
        let sheet = app.navigationBars["Library"]
        XCTAssertTrue(sheet.waitForExistence(timeout: 5))
        let row = app.buttons["lamp.library.\(place)"].firstMatch
        let list = app.scrollViews.firstMatch
        let top = app.buttons["lamp.library.today"].firstMatch
        for _ in 0..<4 where !row.isHittable && !top.isHittable {
            list.swipeDown(velocity: .slow)
        }
        for _ in 0..<5 where !row.isHittable {
            list.swipeUp(velocity: .slow)
        }
        XCTAssertTrue(row.waitForExistence(timeout: 10))
        row.tap()
        XCTAssertTrue(sheet.waitForNonExistence(timeout: 10))

        let title = app.descendants(matching: .any)["lamp.header.title"].firstMatch
        XCTAssertTrue(title.waitForExistence(timeout: 10))
        XCTAssertFalse(app.buttons["Reading Plan"].exists, "Today is still in front")
        XCTAssertTrue(title.exists, "The Library destination disappeared")
    }

    private func launchOnToday() -> XCUIApplication {
        let app = XCUIApplication()
        app.launchArguments += ["-library.showUpgradeNote", "NO"]
        app.launch()
        XCTAssertTrue(app.buttons["Read"].waitForExistence(timeout: 30))
        XCTAssertTrue(app.buttons["Reading Plan"].waitForExistence(timeout: 10))
        return app
    }

    /// The reader's header names its translation and chapter.
    private func readerTitle(containing chapter: String, in app: XCUIApplication) -> XCUIElement {
        app.buttons.matching(NSPredicate(format: "label CONTAINS %@", chapter)).firstMatch
    }

    private func keepScreenshot(_ name: String) {
        let shot = XCTAttachment(screenshot: XCUIScreen.main.screenshot())
        shot.name = name
        shot.lifetime = .keepAlways
        add(shot)
    }
}

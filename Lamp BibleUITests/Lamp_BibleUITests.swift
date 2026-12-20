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
        XCTAssertTrue(app.staticTexts["Settings"].waitForExistence(timeout: 5))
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

    func testStudyHeaderChoosesAndPinsAnEntryBesideTheReader() {
        let app = XCUIApplication()
        app.launchArguments += ["-library.showUpgradeNote", "NO", "-notesPanelVisible", "YES"]
        app.launch()
        XCTAssertTrue(app.buttons["Read"].firstMatch.waitForExistence(timeout: 30))
        app.buttons["Read"].firstMatch.tap()
        let tools = app.buttons["lamp.study.tools"].firstMatch
        let pin = app.buttons["lamp.study.pinMenu"].firstMatch
        XCTAssertTrue(tools.waitForExistence(timeout: 15))
        XCTAssertEqual(tools.label, "Reader Tools")
        XCTAssertTrue(pin.waitForExistence(timeout: 5))
        if app.buttons["lamp.study.pinned"].firstMatch.exists {
            pin.tap()
            app.buttons["Unpin"].firstMatch.tap()
        }
        XCTAssertTrue(pin.wait(for: \.label, toEqual: "Pin", timeout: 5))
        pin.tap()
        let chooseEntry = app.buttons["Choose…"].firstMatch
        XCTAssertTrue(chooseEntry.waitForExistence(timeout: 5))
        chooseEntry.tap()
        choose("Strong's Greek", in: app)
        let entry = app.buttons.matching(NSPredicate(format: "identifier BEGINSWITH %@",
                                                      "lamp.dictionary.entry.strongs_greek.")).firstMatch
        XCTAssertTrue(entry.waitForExistence(timeout: 15))
        entry.tap()
        let beside = app.buttons["lamp.study.pin"].firstMatch
        XCTAssertTrue(beside.waitForExistence(timeout: 10))
        beside.tap()
        XCTAssertTrue(app.buttons["lamp.study.pinned"].firstMatch.waitForExistence(timeout: 10))
        XCTAssertTrue(tools.exists)
        XCTAssertFalse(app.buttons["lamp.dictionary.browse"].exists)
        pin.tap()
        XCTAssertTrue(app.buttons["Open in Dictionaries"].firstMatch.waitForExistence(timeout: 5))
        app.buttons["Unpin"].firstMatch.tap()
        XCTAssertTrue(pin.wait(for: \.label, toEqual: "Pin", timeout: 5))
    }

    func testSettingsOpensTheModuleManager() {
        let app = launchOnToday()
        app.buttons["Settings"].tap()
        XCTAssertTrue(app.staticTexts["Settings"].waitForExistence(timeout: 5))
        keepScreenshot("settings")
        let manager = app.buttons["Manager"]
        XCTAssertTrue(manager.waitForExistence(timeout: 5))
        manager.tap()
        let title = app.descendants(matching: .any)["lamp.header.title"].firstMatch
        XCTAssertTrue(title.wait(for: \.label, toEqual: "Modules", timeout: 10))
        Thread.sleep(forTimeInterval: 0.5)
        XCTAssertEqual(title.label, "Modules")
        XCTAssertFalse(manager.exists, "Settings is still in front")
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

    func testLibraryOpensDictionariesAndSwitchesSource() {
        let app = assertLibraryPush("dictionaries")
        choose("Strong's Greek", in: app)
        let greek = app.buttons.matching(NSPredicate(format: "identifier BEGINSWITH %@", "lamp.dictionary.entry.strongs_greek.")).firstMatch
        XCTAssertTrue(greek.waitForExistence(timeout: 15))
        choose("BDB", in: app)
        let row = app.buttons.matching(NSPredicate(format: "identifier BEGINSWITH %@", "lamp.dictionary.entry.bdb.")).firstMatch
        XCTAssertTrue(row.waitForExistence(timeout: 15))
        row.tap()
        XCTAssertTrue(app.staticTexts["BROWN-DRIVER-BRIGGS"].waitForExistence(timeout: 10))
        XCTAssertTrue(app.buttons["lamp.dictionary.browse"].exists)
    }

    func testDictionaryPushOpensG26OverTheList() {
        let app = assertLibraryPush("dictionaries")
        choose("Strong's Greek", in: app)
        let search = app.textFields.firstMatch
        XCTAssertTrue(search.waitForExistence(timeout: 10))
        search.tap()
        search.typeText("G26")
        let entry = app.buttons["lamp.dictionary.entry.strongs_greek.G26"]
        XCTAssertTrue(entry.waitForExistence(timeout: 15))
        entry.tap()
        let lemma = app.staticTexts["ἀγάπη"].firstMatch
        XCTAssertTrue(lemma.waitForExistence(timeout: 10))
        Thread.sleep(forTimeInterval: 0.5)
        XCTAssertTrue(lemma.exists)
        XCTAssertFalse(search.exists)
        XCTAssertTrue(app.buttons["lamp.header.library"].exists)
        XCTAssertTrue(app.buttons["lamp.dictionary.browse"].exists)
    }

    private func choose(_ source: String, in app: XCUIApplication) {
        let menu = app.buttons.matching(NSPredicate(format: "label BEGINSWITH %@", "Source, ")).firstMatch
        XCTAssertTrue(menu.waitForExistence(timeout: 10))
        menu.tap()
        // A menu drops the identifiers of the items inside its sections, so
        // a source is found by the short name it shows.
        let item = app.buttons[source].firstMatch
        XCTAssertTrue(item.waitForExistence(timeout: 5))
        item.tap()
    }

    @discardableResult
    private func assertLibraryPush(_ place: String) -> XCUIApplication {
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
        Thread.sleep(forTimeInterval: 0.5)
        XCTAssertTrue(title.exists, "The Library destination disappeared")
        return app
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

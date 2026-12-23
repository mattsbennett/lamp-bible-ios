import XCTest
import UIKit

// The app launches outside the XCTest host and shares the simulator's container.
private func lampApplication() -> XCUIApplication {
    let app = XCUIApplication()
    app.launchEnvironment["LAMP_UI_TEST"] = "1"
    return app
}

final class Lamp_BibleUITests: XCTestCase {
    override func setUpWithError() throws {
        continueAfterFailure = false
    }

    private func assertBar(_ app: XCUIApplication, selected: String) {
        var trailing: CGFloat = 0
        for title in ["Today", "Read", "Library", "Search", "Settings"] {
            let item = app.buttons["lamp.bar.\(title)"]
            XCTAssertTrue(item.wait(for: \.isHittable, toEqual: true, timeout: 5), title)
            XCTAssertEqual(item.isSelected, title == selected, "Selected tab should be \(selected)")
            XCTAssertGreaterThan(item.frame.midY, app.frame.midY)
            XCTAssertGreaterThan(item.frame.midX, trailing)
            trailing = item.frame.midX
        }
    }

    func testLaunchOffersNavigationAndCanOpenSettings() {
        let app = launchOnToday()
        assertBar(app, selected: "Today")
        app.buttons["lamp.bar.Settings"].tap()
        XCTAssertTrue(app.staticTexts["lamp.header.title"].firstMatch.wait(for: \.label, toEqual: "Settings", timeout: 5))
        assertBar(app, selected: "Settings")
        XCTAssertFalse(app.buttons["lamp.header.back"].exists)
        XCTAssertEqual(app.buttons.matching(NSPredicate(format: "label == 'Library'")).count, 1)
    }

    private struct DrawnTitle {
        let center: CGPoint
        let selected: Bool
    }

    /// Find the line of five labels between the taller symbols and the home
    /// indicator. The labels' ink supplies both coordinates of each tap.
    private static func drawnTitles(in crop: CGImage, scale: CGFloat) throws -> [DrawnTitle] {
        let width = crop.width, height = crop.height
        let context = try XCTUnwrap(CGContext(
            data: nil, width: width, height: height, bitsPerComponent: 8,
            bytesPerRow: width * 4, space: CGColorSpaceCreateDeviceRGB(),
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
        context.draw(crop, in: CGRect(x: 0, y: 0, width: width, height: height))
        let bytes = try XCTUnwrap(context.data).assumingMemoryBound(to: UInt8.self)
        defer { withExtendedLifetime(context) {} }
        let darkBackground = bytes[1] < 128
        var ink = [(x: Int, red: Bool)]()
        var top = 0
        for y in 0...height {
            let before = ink.count
            if y < height {
                for x in 0..<width {
                    let i = (y * width + x) * 4
                    let (r, g, b) = (Int(bytes[i]), Int(bytes[i + 1]), Int(bytes[i + 2]))
                    let red = r > 150 && r - g > 80 && r - b > 80
                    let label = darkBackground ? min(r, g, b) > 170 : max(r, g, b) < 90
                    if red || label { ink.append((x, red)) }
                }
            }
            if ink.count > before {
                if before == 0 { top = y }
                continue
            }
            guard !ink.isEmpty else { continue }
            defer { ink.removeAll(keepingCapacity: true) }
            guard (5...15).contains(CGFloat(y - top) / scale) else { continue }
            ink.sort { $0.x < $1.x }
            var titles: [DrawnTitle] = []
            var start = 0
            for i in 1...ink.count where i == ink.count || CGFloat(ink[i].x - ink[i - 1].x) > 5 * scale {
                let left = ink[start].x, right = ink[i - 1].x
                if CGFloat(right - left) > 12 * scale {
                    let red = ink[start..<i].filter(\.red).count
                    let center = CGPoint(x: CGFloat(left + right) / (2 * scale), y: CGFloat(top + y) / (2 * scale))
                    titles.append(DrawnTitle(center: center, selected: red * 2 > i - start))
                }
                start = i
            }
            if titles.count == 5 { return titles }
        }
        return []
    }

    /// UIKit draws the bar, and its accessibility state is Lamp's own, so
    /// only the pixels show a title left out or a lens left on an action.
    @MainActor func testTheBarDrawsEveryTitleAndKeepsItsLensOnTheTab() throws {
        try checkTheBar(launchOnToday())
    }

    @MainActor func testTheBarMirrorsItsDrawnTitlesWithTheButtons() throws {
        let app = launchOnToday(rightToLeft: true)
        XCTAssertGreaterThan(app.buttons["lamp.bar.Today"].frame.midX, app.buttons["lamp.bar.Settings"].frame.midX)
        try checkTheBar(app)
    }

    @MainActor func testTheBarMatchesItsTitlesAcrossAWideIPad() throws {
        try XCTSkipUnless(UIDevice.current.userInterfaceIdiom == .pad, "The phone stays in portrait")
        XCUIDevice.shared.orientation = .landscapeLeft
        defer { XCUIDevice.shared.orientation = .portrait }
        let app = launchOnToday()
        XCTAssertGreaterThan(app.frame.width, app.frame.height)
        try checkTheBar(app)
    }

    @MainActor private func checkTheBar(_ app: XCUIApplication) throws {
        let titles = ["Today", "Read", "Library", "Search", "Settings"]
        func bar(_ title: String) -> XCUIElement { app.buttons["lamp.bar.\(title)"] }
        func drawn() throws -> [String: DrawnTitle] {
            let today = bar("Today").frame, settings = bar("Settings").frame
            let region = today.union(settings)
            let screen = XCUIScreen.main.screenshot().image
            // A rotated screen's pixels are still in portrait order.
            let format = UIGraphicsImageRendererFormat()
            format.scale = screen.scale
            let shot = UIGraphicsImageRenderer(size: screen.size, format: format).image { _ in screen.draw(at: .zero) }
            let rect = region.applying(CGAffineTransform(scaleX: shot.scale, y: shot.scale)).integral
            let crop = try XCTUnwrap(shot.cgImage?.cropping(to: rect))
            let labels = try Self.drawnTitles(in: crop, scale: shot.scale).map { label in
                DrawnTitle(center: CGPoint(x: rect.minX / shot.scale + label.center.x,
                                           y: rect.minY / shot.scale + label.center.y),
                           selected: label.selected)
            }
            let order = today.midX < settings.midX ? titles : Array(titles.reversed())
            return Dictionary(uniqueKeysWithValues: zip(order, labels))
        }
        func tapTitle(_ title: String) throws {
            let label = try XCTUnwrap(drawn()[title])
            let point = CGVector(dx: label.center.x - app.frame.minX, dy: label.center.y - app.frame.minY)
            app.coordinate(withNormalizedOffset: .zero).withOffset(point).tap()
        }
        func check(_ selected: String, _ when: String, line: UInt = #line) throws {
            XCTAssertTrue(bar(selected).wait(for: \.isHittable, toEqual: true, timeout: 10), line: line)
            let expected = Dictionary(uniqueKeysWithValues: titles.map { ($0, $0 == selected) })
            let settled = expectation(for: NSPredicate { _, _ in (try? drawn().mapValues(\.selected)) == expected },
                                      evaluatedWith: nil)
            let result = XCTWaiter.wait(for: [settled], timeout: 10)
            keepScreenshot("bar-\(when)")
            let labels = try drawn()
            XCTAssertEqual(result, .completed, "\(when): \(labels)", line: line)
            for title in titles {
                let label = try XCTUnwrap(labels[title])
                XCTAssertTrue(bar(title).frame.contains(label.center), title, line: line)
            }
        }

        XCTAssertTrue(bar("Today").waitForExistence(timeout: 20))
        try check("Today", "launch")
        bar("Library").tap()
        XCTAssertTrue(app.navigationBars["Library"].waitForExistence(timeout: 10))
        app.buttons["Close"].firstMatch.tap()
        try check("Today", "library")
        try tapTitle("Settings")
        XCTAssertTrue(app.buttons["Manager"].waitForExistence(timeout: 10))
        try check("Settings", "settings")
        try tapTitle("Today")
        XCTAssertTrue(app.buttons["Reading Plan"].waitForExistence(timeout: 10))
        try check("Today", "today")
        try tapTitle("Read")
        XCTAssertTrue(readerTitle(containing: "Genesis 1", in: app).waitForExistence(timeout: 10))
        let back = app.buttons["lamp.header.back"].firstMatch
        XCTAssertTrue(back.waitForExistence(timeout: 10))
        XCTAssertEqual(back.label, "Back to Today")
        XCTAssertFalse(bar("Read").exists)
        back.tap()
        try check("Today", "read")
        let center = CGVector(dx: 0.5, dy: 0.5)
        bar("Today").coordinate(withNormalizedOffset: center).press(
            forDuration: 0.15, thenDragTo: bar("Library").coordinate(withNormalizedOffset: center),
            withVelocity: 300, thenHoldForDuration: 0.2)
        XCTAssertTrue(app.navigationBars["Library"].waitForExistence(timeout: 10))
        app.buttons["Close"].firstMatch.tap()
        try check("Today", "drag")
    }

    func testOnlyOneBarOnEachTab() {
        let app = launchOnToday()
        let today = app.buttons.matching(identifier: "lamp.bar.Today")
        XCTAssertEqual(today.count, 1, "Expected one Today button at launch")
        app.buttons["lamp.bar.Settings"].tap()
        XCTAssertTrue(app.buttons["Manager"].waitForExistence(timeout: 5))
        XCTAssertEqual(today.count, 1, "Expected one Today button on Settings")
        app.buttons["lamp.bar.Today"].tap()
        XCTAssertTrue(app.buttons["Reading Plan"].waitForExistence(timeout: 5))
        XCTAssertEqual(today.count, 1, "Expected one Today button on return")
    }

    func testInactiveTabIsAbsentFromAccessibility() {
        let app = launchOnToday()
        let today = app.buttons["lamp.bar.Today"]
        let settings = app.buttons["lamp.bar.Settings"]
        let manager = app.buttons["Manager"]
        let previous = app.buttons["Previous day"]
        let readingPlan = app.buttons["Reading Plan"]
        let header = app.descendants(matching: .any)["lamp.header.title"].firstMatch
        let translations = app.descendants(matching: .any)
            .matching(NSPredicate(format: "label CONTAINS %@", "Translations & Lexicons")).firstMatch

        settings.tap()
        XCTAssertTrue(manager.wait(for: \.isHittable, toEqual: true, timeout: 5))
        XCTAssertTrue(translations.exists)
        today.tap()
        XCTAssertTrue(previous.wait(for: \.isHittable, toEqual: true, timeout: 5))
        XCTAssertTrue(readingPlan.exists)
        XCTAssertTrue(manager.wait(for: \.exists, toEqual: false, timeout: 5), "Inactive Settings still exposes Manager")
        XCTAssertFalse(translations.exists)
        XCTAssertFalse(app.cells.firstMatch.exists, "Settings rows are accessible on Today")
        XCTAssertFalse(header.exists)

        settings.tap()
        XCTAssertTrue(manager.wait(for: \.isHittable, toEqual: true, timeout: 5))
        XCTAssertFalse(previous.exists, "Today's date bar is accessible in Settings")
        XCTAssertFalse(readingPlan.exists, "Today's content is accessible in Settings")

        manager.tap()
        XCTAssertTrue(header.wait(for: \.label, toEqual: "Modules", timeout: 10))
        today.tap()
        XCTAssertTrue(previous.wait(for: \.isHittable, toEqual: true, timeout: 5))
        XCTAssertFalse(header.exists, "The pushed Settings page is accessible on Today")
        XCTAssertFalse(app.buttons["lamp.header.back"].exists)
        XCTAssertFalse(app.cells.firstMatch.exists)
    }

    func testTodayHasTheFullDateBarWithoutSettings() {
        let app = launchOnToday()
        XCTAssertFalse(app.navigationBars.buttons["Settings"].exists, "Settings belongs only in the bottom bar")
        let previous = app.buttons["Previous day"]
        let next = app.buttons["Next day"]
        XCTAssertTrue(previous.waitForExistence(timeout: 5))
        XCTAssertTrue(next.exists)
        let width = next.frame.maxX - previous.frame.minX
        XCTAssertEqual(width, min(app.frame.width - 32, 520), accuracy: 2)
        XCTAssertEqual((previous.frame.minX + next.frame.maxX) / 2, app.frame.midX, accuracy: 2)
    }

#if DEBUG && targetEnvironment(simulator)
    @MainActor
    func testSwitchingTabsKeepsTodayAndSettingsPage() {
        let study = StudyReaderUI()
        let app = study.app
        app.launchArguments += ["-lamp-study-today", "-lamp-today-plans", "-library.showUpgradeNote", "NO"]
        study.launch()
        let first = app.staticTexts["The Bible Companion"].firstMatch
        XCTAssertTrue(first.wait(for: \.isHittable, toEqual: true, timeout: 30))
        let marker = app.staticTexts["The Children's Bible Companion: Intermediate (10-12 yrs)"].firstMatch
        let start = app.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.7))
        let end = app.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.36))
        for _ in 0..<12 {
            if marker.isHittable && !first.isHittable { break }
            start.press(forDuration: 0.1, thenDragTo: end, withVelocity: .slow, thenHoldForDuration: 0.2)
        }
        XCTAssertTrue(marker.isHittable, "The plans must scroll to the intermediate plan")
        XCTAssertFalse(first.isHittable, "The first plan must have scrolled off screen")
        let position = marker.frame.midY
        let moved = XCTNSPredicateExpectation(predicate: NSPredicate { object, _ in
            guard let heading = object as? XCUIElement, heading.isHittable else { return true }
            return abs(heading.frame.midY - position) > 1
        }, object: marker)
        moved.isInverted = true
        XCTAssertEqual(XCTWaiter.wait(for: [moved], timeout: 1), .completed, "Today moved after the drag settled")
        XCTAssertEqual(marker.frame.midY, position, accuracy: 1, "Today moved after the drag settled")

        app.buttons["lamp.bar.Settings"].tap()
        XCTAssertTrue(app.buttons["Manager"].waitForExistence(timeout: 10))
        app.buttons["lamp.bar.Today"].tap()
        XCTAssertTrue(marker.wait(for: \.isHittable, toEqual: true, timeout: 10), "Tab switch lost Today's scroll")
        XCTAssertEqual(marker.frame.midY, position, accuracy: 8, "Tab switch lost Today's scroll")

        let date = app.buttons["lamp.plan.date"]
        XCTAssertTrue(date.waitForExistence(timeout: 5))
        let original = date.label
        app.buttons["Next day"].tap()
        let changed = NSPredicate(format: "label != %@ AND label != ''", original)
        XCTAssertTrue(app.buttons.matching(identifier: "lamp.plan.date").matching(changed)
            .firstMatch.waitForExistence(timeout: 5))
        let tomorrow = date.label
        app.buttons["lamp.bar.Settings"].tap()
        let manager = app.buttons["Manager"]
        XCTAssertTrue(manager.waitForExistence(timeout: 5))
        manager.tap()
        let title = app.descendants(matching: .any)["lamp.header.title"].firstMatch
        XCTAssertTrue(title.wait(for: \.label, toEqual: "Modules", timeout: 10))
        assertBar(app, selected: "Settings")
        app.buttons["lamp.bar.Read"].tap()
        let back = app.buttons["lamp.header.back"].firstMatch
        XCTAssertTrue(back.waitForExistence(timeout: 15))
        back.tap()
        XCTAssertTrue(title.wait(for: \.label, toEqual: "Modules", timeout: 10))
        app.buttons["lamp.bar.Today"].tap()
        XCTAssertTrue(date.waitForExistence(timeout: 5))
        XCTAssertEqual(date.label, tomorrow, "Tab switch lost the selected date")
        assertBar(app, selected: "Today")
        app.buttons["lamp.bar.Settings"].tap()
        XCTAssertTrue(title.wait(for: \.label, toEqual: "Modules", timeout: 5))
        app.buttons["lamp.header.back"].tap()
        XCTAssertTrue(manager.waitForExistence(timeout: 5))
        assertBar(app, selected: "Settings")
    }
#endif

    func testReadAndSearchReturnToSettings() {
        let app = launchOnToday()
        app.buttons["lamp.bar.Settings"].tap()
        XCTAssertTrue(app.buttons["Manager"].waitForExistence(timeout: 5))
        for action in ["Read", "Search"] {
            app.buttons["lamp.bar.\(action)"].tap()
            let back = app.buttons["lamp.header.back"].firstMatch
            XCTAssertTrue(back.waitForExistence(timeout: 15))
            XCTAssertEqual(back.label, "Back to Settings")
            XCTAssertFalse(app.buttons["lamp.bar.Settings"].exists)
            back.tap()
            XCTAssertTrue(app.buttons["Manager"].wait(for: \.isHittable, toEqual: true, timeout: 5),
                          "Back should restore Settings")
            assertBar(app, selected: "Settings")
        }
    }

    func testReadOpensTheReader() {
        let app = launchOnToday()
        app.buttons["lamp.bar.Read"].tap()
        XCTAssertTrue(readerTitle(containing: "Genesis 1", in: app).waitForExistence(timeout: 10))
        XCTAssertFalse(app.buttons["Reading Plan"].exists, "Today is still in front")
        keepScreenshot("reader-from-read")
    }

    func testStudyHeaderChoosesAndPinsAnEntryBesideTheReader() {
        let app = lampApplication()
        app.launchArguments += ["-library.showUpgradeNote", "NO", "-notesPanelVisible", "YES"]
        app.launch()
        XCTAssertTrue(app.buttons["lamp.bar.Read"].waitForExistence(timeout: 30))
        app.buttons["lamp.bar.Read"].tap()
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
        let dictionaries = app.buttons["Dictionaries & Lexicons"].firstMatch
        XCTAssertTrue(dictionaries.waitForExistence(timeout: 5))
        dictionaries.tap()
        choose("Strong's Greek Dictionary", in: app)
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

    #if DEBUG && targetEnvironment(simulator)
    @MainActor
    func testEntryChipsSwapInPlace() {
        let study = StudyReaderUI()
        study.openMary()
        study.maryChip(2).tap()
        XCTAssertNotNil(study.hittableText("Mary Magdalene went to the tomb.", timeout: 8), "Chip must swap the article")
        XCTAssertTrue(study.maryChip(2).isSelected, "Mark the chosen entry")
        XCTAssertFalse(study.maryChip(1).isSelected)
        study.maryChip(1).tap()
        XCTAssertNotNil(study.hittableText("Mary was the mother of Jesus.", timeout: 8))
        study.app.buttons["lamp.header.back"].firstMatch.tap()
        XCTAssertTrue(study.app.buttons["lamp.bar.Today"].wait(for: \.isHittable, toEqual: true, timeout: 10), "One Back returns to Today")
    }

    @MainActor
    func testArticleSwipeMovesBetweenEntries() {
        let study = StudyReaderUI()
        study.openMary()
        study.dragArticle(from: 0.82, to: 0.18)
        XCTAssertTrue(study.maryChip(2).wait(for: \.isSelected, toEqual: true, timeout: 8), "Swipe left advances")
        XCTAssertNotNil(study.hittableText("Mary Magdalene went to the tomb.", timeout: 8))
        study.dragArticle(from: 0.18, to: 0.82)
        XCTAssertTrue(study.maryChip(1).wait(for: \.isSelected, toEqual: true, timeout: 8), "Swipe right goes back one entry")
    }

    @MainActor
    func testEntryRowScrollKeepsTheArticle() {
        let study = StudyReaderUI()
        study.openMary()
        study.scrollToLastChip()
        XCTAssertNotNil(study.hittableText("Mary was the mother of Jesus.", timeout: 5), "Scrolling chips must keep the article")
        study.maryChip(6).tap()
        XCTAssertTrue(study.maryChip(6).wait(for: \.isSelected, toEqual: true, timeout: 8))
        XCTAssertNotNil(study.hittableText("Paul greeted Mary in his letter to the Romans.", timeout: 8))
        XCTAssertTrue(study.maryChip(6).isHittable)
        for _ in 0..<4 {
            study.dragChipRow(at: study.maryChip(6), from: 0.15, to: 0.85)
            XCTAssertNotNil(study.hittableText("Paul greeted Mary in his letter to the Romans.", timeout: 5),
                            "Dragging the swapped row must keep the article")
            if study.maryChip(1).isHittable { break }
        }
        XCTAssertTrue(study.maryChip(6).isSelected)
        XCTAssertTrue(study.maryChip(1).wait(for: \.isHittable, toEqual: true, timeout: 5))
    }

    @MainActor
    func testEntryChipCompactFallback() {
        StudyReaderUI().openJohn(largeText: true)
    }

    @MainActor
    func testEntrySurvivesDictionaryRefresh() {
        let study = StudyReaderUI()
        study.app.launchArguments.append("-lamp-refresh-dictionary")
        study.openMary()
        study.maryChip(2).tap()
        XCTAssertNotNil(study.hittableText("Mary Magdalene went to the tomb.", timeout: 8))
        study.scrollDownArticle()
        XCTAssertFalse(study.secondChipVisible)

        // The fixture posts a dictionary change while Library covers the article.
        study.openAndCloseLibraryAfterScrolling()
        XCTAssertTrue(study.maryChip(2).wait(for: \.isHittable, toEqual: true, timeout: 10),
                      "The remounted article must start at the top")
        XCTAssertTrue(study.maryChip(2).isSelected, "Restore the chosen entry after refresh")
        XCTAssertNotNil(study.hittableText("Mary Magdalene went to the tomb.", timeout: 8))
        study.tap("lamp.header.back")
        XCTAssertTrue(study.app.buttons["lamp.bar.Today"].wait(for: \.isHittable, toEqual: true, timeout: 10))
    }

    @MainActor
    func testVerticalScrollKeepsTheArticle() {
        let study = StudyReaderUI()
        study.openMary()
        study.maryChip(2).tap()
        XCTAssertNotNil(study.hittableText("Mary Magdalene went to the tomb.", timeout: 8))
        study.scrollDownArticle()
        study.openAndCloseLibraryAfterScrolling()
        XCTAssertFalse(study.secondChipVisible, "Library must preserve the article scroll position")

        study.tapHeader("lamp.header.title")
        let allSources = study.app.buttons["All Dictionaries"].firstMatch
        XCTAssertTrue(allSources.waitForExistence(timeout: 5), "Title must open the source menu")
        study.app.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.9)).tap()
        XCTAssertTrue(allSources.waitForNonExistence(timeout: 5))

        for _ in 0..<4 where !study.secondChipVisible {
            study.dragArticleVertically(from: 0.25, to: 0.85)
        }
        XCTAssertTrue(study.maryChip(2).isHittable && study.maryChip(2).isSelected)
        XCTAssertNotNil(study.hittableText("Mary Magdalene went to the tomb.", timeout: 5))

        study.scrollDownArticle()
        study.tapHeader("lamp.header.back")
        XCTAssertTrue(study.app.buttons["lamp.bar.Today"].wait(for: \.isHittable, toEqual: true, timeout: 10),
                      "Back must return to Today after scrolling")
    }

    @MainActor
    func testBrowseAfterScrollingArticle() {
        let study = StudyReaderUI()
        study.openMary()
        study.maryChip(2).tap()
        XCTAssertNotNil(study.hittableText("Mary Magdalene went to the tomb.", timeout: 8))
        study.scrollDownArticle()
        study.tapHeader("lamp.dictionary.browse")
        XCTAssertTrue(study.maryRow.waitForExistence(timeout: 10), "A–Z must open the dictionary index")
    }

    @MainActor
    func testArticleEdgeSwipeGoesBack() {
        let study = StudyReaderUI()
        study.openMary()
        study.maryChip(2).tap()
        XCTAssertTrue(study.maryChip(2).wait(for: \.isSelected, toEqual: true, timeout: 8))
        study.dragArticle(from: 0.005, to: 0.91)
        XCTAssertTrue(study.app.buttons["lamp.bar.Today"].wait(for: \.isHittable, toEqual: true, timeout: 10), "Edge swipe returns to Today")
        XCTAssertFalse(study.app.buttons["lamp.dictionary.browse"].exists)
    }

    @MainActor
    func testLibraryOpensBible() {
        let study = StudyReaderUI()
        study.openBibles()
        study.chooseAmericanStandard()
    }

    @MainActor
    func testLibraryOpensCommentary() {
        let study = StudyReaderUI()
        study.openCommentaries()
        study.chooseCommentary()
    }

    @MainActor
    func testLibraryOpensReaderChat() {
        let study = StudyReaderUI()
        study.openChats()
        XCTAssertFalse(study.app.buttons["lamp.chats.draft"].exists)
        study.tap("lamp.chats.light")
        XCTAssertTrue(study.app.buttons["lamp.study.chatBack"].firstMatch.waitForExistence(timeout: 15),
                      "Chat did not cover the pane")
        XCTAssertTrue(study.app.staticTexts["The first day"].firstMatch.waitForExistence(timeout: 10))
    }

    @MainActor
    func testLibraryFiltersMarksAndOpensNote() {
        let study = StudyReaderUI()
        study.openMarks()
        study.filterNotes()
        study.openListedNote()
    }

    @MainActor
    func testLibraryOpensInstalledQuiz() {
        let study = StudyReaderUI()
        study.openQuizzes()
        study.openCreationQuiz()
    }

    @MainActor
    func testEmptyQuizLibraryOffersImport() {
        let study = StudyReaderUI()
        study.openQuizzes(withQuiz: false)
        XCTAssertTrue(study.app.staticTexts["No Quizzes Yet"].firstMatch.waitForExistence(timeout: 10))
        let button = study.app.buttons["lamp.quizzes.empty.import"].firstMatch
        XCTAssertTrue(button.wait(for: \.isHittable, toEqual: true, timeout: 5), "Missing empty quiz import button")
        XCTAssertEqual(button.label, "Import Quiz…")
        keepScreenshot("03 Empty quizzes")
    }

    @MainActor
    func testBookDictionaryWordReturnsToReaderPane() {
        let study = StudyReaderUI()
        study.openPeek(fromBook: true)
        study.open.tap()
        let browse = study.app.buttons["lamp.dictionary.browse"].firstMatch
        XCTAssertTrue(browse.waitForExistence(timeout: 12))
        study.tapLink("God in Genesis")
        study.moveWordToPane("H430")
        XCTAssertTrue(browse.waitForNonExistence(timeout: 10), "Local dictionary stayed open")
        study.checkLexiconPane("H430")
        study.tap("Back")
        XCTAssertNotNil(study.hittableText("Genesis 1:1", timeout: 10))
    }

    @MainActor
    func testReaderWordOpensLexiconInPane() {
        let study = StudyReaderUI()
        study.launchWithWords()
        let references = "OpenBible.info Bible Cross References"
        study.tap("lamp.study.tools")
        study.tap(references)
        XCTAssertTrue(study.showsCommentary(references))
        keepScreenshot("refine-1-commentary")
        study.tapReaderWord("H430")
        study.checkWordSheet("H430")
        keepScreenshot("refine-1-word-sheet")
        study.tap("lamp.lexicon.close")
        XCTAssertTrue(study.showsCommentary(references))
        study.tapReaderWord("H430")
        study.checkWordSheet("H430")
        study.tap("lamp.lexicon.more")
        XCTAssertTrue(study.app.buttons["Open in Tool Pane"].waitForExistence(timeout: 5))
        keepScreenshot("refine-1-word-menu")
        study.tap("Open in Tool Pane")
        study.checkLexiconPane("H430")
        keepScreenshot("refine-1-lexicon-pane")
        XCTAssertTrue(study.readerWordIsMarked("H430"))
        study.tapReaderWord("H7225")
        study.checkLexiconPane("H7225")
        XCTAssertFalse(study.readerWordIsMarked("H430"))
        XCTAssertTrue(study.readerWordIsMarked("H7225"))
        XCTAssertTrue(study.app.staticTexts["lamp.lexicon.key.H430"].firstMatch.waitForNonExistence(timeout: 6))
    }

    @MainActor
    func testLexiconPaneRestoresSwipedPageAfterChangingTools() {
        let study = StudyReaderUI()
        study.launchWithWords()
        study.tapReaderWord("H430")
        study.moveWordToPane("H430")
        study.checkLexiconPane("H430")

        let heading = study.app.staticTexts["BROWN-DRIVER-BRIGGS HEBREW AND ENGLISH LEXICON"].firstMatch
        XCTAssertFalse(heading.isHittable)
        let chip = study.app.staticTexts["lamp.lexicon.key.H430"].firstMatch
        let start = study.app.coordinate(withNormalizedOffset: .zero)
        let width = study.app.frame.width
        start.withOffset(CGVector(dx: width * 0.8, dy: chip.frame.midY))
            .press(forDuration: 0.05, thenDragTo: start.withOffset(CGVector(dx: width * 0.2, dy: chip.frame.midY)))
        XCTAssertTrue(heading.wait(for: \.isHittable, toEqual: true, timeout: 10))
        study.tap("lamp.study.tools")
        study.tap("Verse")
        XCTAssertTrue(heading.waitForNonExistence(timeout: 10))
        study.tap("lamp.study.tools")
        study.tap("Lexicon")
        study.checkLexiconPane("H430")
        XCTAssertTrue(heading.wait(for: \.isHittable, toEqual: true, timeout: 10))
    }

    @MainActor
    func testReaderWordOpensSheetWithToolsHidden() {
        let study = StudyReaderUI()
        study.launchWithWords()
        study.hideToolsAndOpenWord()
        study.moveWordToPane("H430")
        study.checkLexiconPane("H430")
    }

    @MainActor
    func testVerseWordOpensLexiconInPane() {
        let study = StudyReaderUI()
        study.openVerseMenu()
        XCTAssertTrue(study.app.buttons["Lexicon"].firstMatch.exists)
        study.chooseVerse()
        study.tap("lamp.verse.word.0")
        study.moveWordToPane("H7225")
        study.checkLexiconPane("H7225")
    }

    @MainActor
    func testReaderToolsOpensVerseWithAIOff() {
        let study = StudyReaderUI()
        study.openVerseMenu()
        study.chooseVerse()
    }

    @MainActor
    func testMoreOmitsChatWithAIOff() {
        let study = StudyReaderUI()
        study.launch()
        study.openMore()
        XCTAssertFalse(study.app.buttons["Chat"].exists)
        study.tap("Study Tools")
        let notes = study.app.buttons.matching(NSPredicate(format: "label ENDSWITH %@", "Notes")).firstMatch
        XCTAssertTrue(notes.waitForExistence(timeout: 5))
        XCTAssertFalse(study.app.buttons["Chat"].exists)
        XCTAssertFalse(study.app.buttons["My Writing"].exists)
        XCTAssertFalse(study.app.buttons["Writing"].exists)
    }

    @MainActor
    func testMoreChatCoversAndReturnsToScrolledPin() {
        let study = StudyReaderUI()
        study.launch(ai: true)
        study.openNote()
        study.pinEden()
        study.scrollPinToEnd()
        let link = study.app.links["Explore the rivers"].firstMatch
        XCTAssertTrue(link.wait(for: \.isHittable, toEqual: true, timeout: 8))
        let before = link.frame.midY
        study.openMore()
        study.tap("Chat")
        let back = study.app.buttons["lamp.study.chatBack"].firstMatch
        XCTAssertTrue(back.wait(for: \.label, toEqual: "Back to Eden", timeout: 8))
        XCTAssertFalse(link.exists && link.isHittable)
        back.tap()
        XCTAssertTrue(link.wait(for: \.isHittable, toEqual: true, timeout: 10))
        XCTAssertEqual(link.frame.midY, before, accuracy: 3)
    }

    @MainActor
    func testChooseWritingAndOpenItsOnlyEditor() {
        let study = StudyReaderUI()
        study.launch()
        study.chooseWriting()
        study.tap("lamp.study.pinMenu")
        study.tap("Open in Writing")
        XCTAssertTrue(study.app.buttons["Mode: Read"].firstMatch.waitForExistence(timeout: 12))
        study.tap("More")
        study.tap("lamp.writing.pin")
        study.checkWriting()
        XCTAssertFalse(study.app.buttons["Mode: Read"].exists)
    }

    @MainActor
    func testPinFromWritingListReturnsToReader() {
        let study = StudyReaderUI()
        study.launch(list: true)
        let row = study.app.buttons["lamp.writing.item"].firstMatch
        XCTAssertTrue(row.waitForExistence(timeout: 45))
        row.press(forDuration: 1)
        study.tap("lamp.writing.pin")
        study.checkWriting()
    }

    @MainActor
    func testNotePeekReplacesTheReadersPin() {
        let study = StudyReaderUI()
        study.openPeek()
        study.checkReplacement()
        study.pinEden()
    }

    @MainActor
    func testPinnedEntryLinkShowsBackToThePreviousEntry() {
        let study = StudyReaderUI()
        study.openPeek()
        study.pinEden()
        // The pane's scroll view runs under the floating search field; its
        // last line must not, once the article is scrolled to its end.
        study.scrollPinToEnd()
        let link = study.app.links["Explore the rivers"].firstMatch
        let search = study.app.textFields.matching(NSPredicate(format: "placeholderValue == %@", "Search BSB")).firstMatch
        XCTAssertTrue(link.waitForExistence(timeout: 10) && search.exists)
        XCTAssertLessThanOrEqual(link.frame.maxY, search.frame.minY)
        study.followRivers()
        study.back.tap()
        study.checkEden()
    }

    @MainActor
    func testBookReaderOpensDictionariesAfterDismissingMaximizedNoteAndPeek() {
        let study = StudyReaderUI()
        study.openPeek(fromBook: true)
        study.open.tap()
        let app = study.app
        XCTAssertTrue(app.buttons["lamp.dictionary.browse"].firstMatch.waitForExistence(timeout: 12))
        XCTAssertTrue(study.pin.waitForExistence(timeout: 10))
        XCTAssertTrue(app.staticTexts["Eden"].firstMatch.exists)
        XCTAssertFalse(study.open.exists)
        app.buttons["Close"].firstMatch.tap()
        XCTAssertTrue(study.pinned.wait(for: \.label, toEqual: "ἀγάπη", timeout: 10))
        XCTAssertNotNil(study.hittableText("Read about Eden", timeout: 10))
        XCTAssertFalse(app.buttons["lamp.study.minimize"].exists)
    }
    #endif

    #if DEBUG && targetEnvironment(simulator)
    @MainActor func testSettingsModuleSelectionCountStaysBesideDelete() {
        let study = StudyReaderUI()
        let app = study.app
        app.launchArguments += ["-lamp-study-today", "-library.showUpgradeNote", "NO"]
        study.launch()
        study.tap("lamp.bar.Settings")
        study.tap("Manager")
        study.tap("Source")
        study.tap("Yours")
        let places = NSPredicate(format: "label CONTAINS %@", "Places in Genesis")
        XCTAssertTrue(app.descendants(matching: .any).matching(places).firstMatch.waitForExistence(timeout: 15))
        let planButtons = app.buttons.matching(NSPredicate(format: "identifier BEGINSWITH 'lamp.bar.'"))
        func beginSelection() {
            study.tap("More")
            study.tap("Select")
            XCTAssertTrue(app.buttons["Cancel"].firstMatch.waitForExistence(timeout: 10))
            XCTAssertTrue(planButtons.firstMatch.waitForNonExistence(timeout: 5))
        }
        beginSelection()
        let row = app.buttons.matching(places).firstMatch
        XCTAssertTrue(row.wait(for: \.isHittable, toEqual: true, timeout: 10))
        row.tap()
        let count = app.staticTexts["1 Selected"].firstMatch
        XCTAssertTrue(count.waitForExistence(timeout: 10))
        study.tap("Source")
        study.tap("All")
        app.swipeUp()
        XCTAssertFalse(app.staticTexts["lamp.header.title"].firstMatch.isHittable)
        let share = app.buttons["Share"].firstMatch
        let delete = app.buttons["Delete"].firstMatch
        XCTAssertFalse(planButtons.firstMatch.exists)
        for item in [share, count, delete] {
            XCTAssertTrue(item.wait(for: \.isHittable, toEqual: true, timeout: 5))
        }
        XCTAssertLessThanOrEqual(share.frame.maxX, count.frame.minX)
        XCTAssertLessThanOrEqual(count.frame.maxX, delete.frame.minX)
        XCTAssertEqual(count.frame.midY, share.frame.midY, accuracy: 10)
        XCTAssertEqual(count.frame.midY, delete.frame.midY, accuracy: 10)
        keepScreenshot("modules-selection")

        study.tap("Cancel")
        XCTAssertTrue(count.waitForNonExistence(timeout: 5))
        assertBar(app, selected: "Settings")
        beginSelection()
        study.tap("lamp.header.back")
        XCTAssertTrue(app.buttons["Manager"].wait(for: \.isHittable, toEqual: true, timeout: 10))
        assertBar(app, selected: "Settings")
    }

    @MainActor func testRefinementsNativeBar() {
        let study = StudyReaderUI()
        let app = study.app
        app.launchArguments += ["-lamp-study-today", "-lamp-today-plans", "-lamp-continue-fixture",
                                "-library.showUpgradeNote", "NO"]
        study.launch()
        let books = app.buttons["lamp.continue.books"].firstMatch
        XCTAssertTrue(books.wait(for: \.isHittable, toEqual: true, timeout: 45))
        XCTAssertGreaterThanOrEqual(books.frame.height, 44)
        XCTAssertLessThanOrEqual(books.frame.height, 60)
        XCTAssertTrue(app.staticTexts["The Bible Companion"].firstMatch.waitForExistence(timeout: 15))
        XCTAssertFalse(app.staticTexts["Continue"].exists)
        XCTAssertFalse(app.buttons["lamp.continue.reading"].exists)
        XCTAssertEqual(books.value as? String, "Kept")
        assertBar(app, selected: "Today")
        keepScreenshot("refine-3-today")
        study.tap("lamp.bar.Library")
        XCTAssertTrue(app.navigationBars["Library"].waitForExistence(timeout: 10))
        XCTAssertTrue(app.staticTexts["Continue"].waitForExistence(timeout: 10))
        let reading = app.buttons.matching(NSPredicate(format: "label CONTAINS %@", "TODAY’S READING")).firstMatch
        XCTAssertTrue(reading.waitForExistence(timeout: 10))
        keepScreenshot("refine-3-library")
        study.tap("Close")
        XCTAssertTrue(app.navigationBars["Library"].waitForNonExistence(timeout: 10))
        assertBar(app, selected: "Today")
        keepBarCrop(app, after: "Library")
        study.tap("lamp.bar.Settings")
        let title = app.staticTexts["lamp.header.title"].firstMatch
        XCTAssertTrue(title.wait(for: \.label, toEqual: "Settings", timeout: 10))
        XCTAssertFalse(app.buttons["lamp.header.back"].exists)
        assertBar(app, selected: "Settings")
        keepScreenshot("refine-2-settings")
        app.swipeUp()
        XCTAssertFalse(title.exists && title.isHittable)
        keepScreenshot("refine-4-settings-scrolled")
        for _ in 0..<5 where !app.buttons["Manager"].isHittable { app.swipeDown() }
        study.tap("Manager")
        XCTAssertTrue(title.wait(for: \.label, toEqual: "Modules", timeout: 10))
        let back = app.buttons["lamp.header.back"].firstMatch
        XCTAssertTrue(back.wait(for: \.isHittable, toEqual: true, timeout: 10))
        XCTAssertEqual(back.label, "Back to Settings")
        XCTAssertEqual(back.frame.width, 44, accuracy: 1)
        XCTAssertGreaterThanOrEqual(title.frame.minY, back.frame.maxY)
        XCTAssertTrue(app.buttons["More"].firstMatch.isHittable)
        keepScreenshot("refine-4-modules")
        app.swipeUp()
        XCTAssertFalse(title.exists && title.isHittable)
        XCTAssertTrue(back.isHittable)
        XCTAssertTrue(app.buttons["More"].firstMatch.isHittable)
        keepScreenshot("refine-4-modules-scrolled")
        back.tap()
        XCTAssertTrue(app.buttons["Manager"].wait(for: \.isHittable, toEqual: true, timeout: 10))
        study.tap("Manager")
        XCTAssertTrue(title.wait(for: \.label, toEqual: "Modules", timeout: 10))
        study.dragArticle(from: 0.005, to: 0.91)
        XCTAssertTrue(app.buttons["Manager"].wait(for: \.isHittable, toEqual: true, timeout: 10))
        let translations = app.buttons.matching(NSPredicate(format: "label CONTAINS %@", "Translations & Lexicons")).firstMatch
        XCTAssertTrue(translations.waitForExistence(timeout: 10))
        translations.tap()
        XCTAssertTrue(title.wait(for: \.label, toEqual: "Translations & Lexicons", timeout: 10))
        app.swipeUp()
        XCTAssertFalse(title.exists && title.isHittable)
        XCTAssertTrue(back.isHittable)
        keepScreenshot("refine-4-translations-scrolled")
        back.tap()
        XCTAssertTrue(app.buttons["Manager"].wait(for: \.isHittable, toEqual: true, timeout: 10))
        study.tap("lamp.bar.Today")
        XCTAssertTrue(books.wait(for: \.isHittable, toEqual: true, timeout: 10))
        assertBar(app, selected: "Today")
        for action in ["Search", "Read"] {
            study.tap("lamp.bar.\(action)")
            XCTAssertTrue(back.wait(for: \.isHittable, toEqual: true, timeout: 15))
            XCTAssertFalse(app.buttons["lamp.bar.Today"].exists)
            XCTAssertFalse(app.buttons["Library"].exists)
            if action == "Read" {
                back.press(forDuration: 1)
                let library = app.buttons["Library"].firstMatch
                XCTAssertTrue(library.waitForExistence(timeout: 5))
                XCTAssertLessThan(app.buttons["Today"].firstMatch.frame.midY, library.frame.midY)
                keepScreenshot("refine-5-back-menu")
                library.tap()
                XCTAssertTrue(app.navigationBars["Library"].waitForExistence(timeout: 10))
                study.tap("Close")
            }
            study.tap("lamp.header.back")
            XCTAssertTrue(books.wait(for: \.isHittable, toEqual: true, timeout: 10))
            assertBar(app, selected: "Today")
            keepBarCrop(app, after: action)
        }
    }

    @MainActor private func keepBarCrop(_ app: XCUIApplication, after action: String) {
        let screenshot = XCUIScreen.main.screenshot().image
        let top = max(0, app.buttons["lamp.bar.Today"].frame.minY - 12)
        let region = CGRect(x: 0, y: top, width: screenshot.size.width, height: screenshot.size.height - top)
            .applying(CGAffineTransform(scaleX: screenshot.scale, y: screenshot.scale))
        guard let crop = screenshot.cgImage?.cropping(to: region.integral) else {
            return XCTFail("Missing bar crop after \(action)")
        }
        let shot = XCTAttachment(image: UIImage(cgImage: crop))
        shot.name = "refine-2-after-\(action.lowercased())"
        shot.lifetime = .keepAlways
        add(shot)
    }
    #endif

    func testSettingsOpensTheModuleManager() {
        let app = launchOnToday()
        app.buttons["lamp.bar.Settings"].tap()
        XCTAssertTrue(app.staticTexts["lamp.header.title"].firstMatch.wait(for: \.label, toEqual: "Settings", timeout: 5))
        keepScreenshot("settings")
        let manager = app.buttons["Manager"]
        XCTAssertTrue(manager.waitForExistence(timeout: 5))
        manager.tap()
        let title = app.descendants(matching: .any)["lamp.header.title"].firstMatch
        XCTAssertTrue(title.wait(for: \.label, toEqual: "Modules", timeout: 10))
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
        choose("Strong's Greek Dictionary", in: app)
        let greek = app.buttons.matching(NSPredicate(format: "identifier BEGINSWITH %@", "lamp.dictionary.entry.strongs_greek.")).firstMatch
        XCTAssertTrue(greek.waitForExistence(timeout: 15))
        choose("Brown-Driver-Briggs Hebrew and English Lexicon", in: app)
        let row = app.buttons.matching(NSPredicate(format: "identifier BEGINSWITH %@", "lamp.dictionary.entry.bdb.")).firstMatch
        XCTAssertTrue(row.waitForExistence(timeout: 15))
        row.tap()
        let heading = app.staticTexts["BROWN-DRIVER-BRIGGS HEBREW AND ENGLISH LEXICON"].firstMatch
        XCTAssertTrue(heading.wait(for: \.isHittable, toEqual: true, timeout: 10), "Show the full BDB article heading")
        XCTAssertTrue(app.buttons["lamp.dictionary.browse"].exists)
    }

    func testDictionaryPushOpensG26OverTheList() {
        let app = assertLibraryPush("dictionaries")
        choose("Strong's Greek Dictionary", in: app)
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
        XCTAssertTrue(app.buttons["lamp.header.back"].exists)
        XCTAssertFalse(app.buttons["Library"].exists)
        XCTAssertTrue(app.buttons["lamp.dictionary.browse"].exists)
    }

    private func choose(_ source: String, in app: XCUIApplication) {
        let menu = app.buttons.matching(NSPredicate(format: "label BEGINSWITH %@", "Source, ")).firstMatch
        XCTAssertTrue(menu.waitForExistence(timeout: 10))
        menu.tap()
        // A menu drops the identifiers of the items inside its sections, so
        // a source is found by its full name.
        let item = app.buttons[source].firstMatch
        XCTAssertTrue(item.waitForExistence(timeout: 5))
        item.tap()
    }

    @discardableResult
    private func assertLibraryPush(_ place: String) -> XCUIApplication {
        let app = launchOnToday()
        let library = app.buttons["lamp.bar.Library"]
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

    private func launchOnToday(rightToLeft: Bool = false) -> XCUIApplication {
        let app = lampApplication()
        app.launchArguments += ["-library.showUpgradeNote", "NO"]
        if rightToLeft {
            app.launchArguments += ["-AppleTextDirection", "YES", "-NSForceRightToLeftWritingDirection", "YES"]
        }
        app.launch()
        XCTAssertTrue(app.buttons["lamp.bar.Read"].waitForExistence(timeout: 30))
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

#if DEBUG && targetEnvironment(simulator)
@MainActor
struct StudyReaderUI {
    let app = lampApplication()
    var pin: XCUIElement { app.buttons["lamp.study.pin"].firstMatch }
    var open: XCUIElement { app.buttons["lamp.study.open"].firstMatch }
    var pinned: XCUIElement { app.buttons["lamp.study.pinned"].firstMatch }
    var back: XCUIElement { app.buttons["Back to Eden"].firstMatch }

    // A maximized sheet and the pane behind it can expose the same text.
    func hittableText(_ value: String, timeout: TimeInterval = 45) -> XCUIElement? {
        let matches = app.descendants(matching: .any).matching(
            NSPredicate(format: "label == %@ OR value == %@", value, value)
        )
        let deadline = Date().addingTimeInterval(timeout)
        repeat {
            if let match = matches.allElementsBoundByIndex.last(where: { $0.exists && $0.isHittable }) {
                return match
            }
            RunLoop.current.run(until: Date().addingTimeInterval(0.1))
        } while Date() < deadline
        return nil
    }

    // A note's UITextView can be wider than the link at the start of its line.
    func tapLink(_ value: String) {
        guard let element = hittableText(value) else {
            return XCTFail("No hittable link named \(value)")
        }
        element.coordinate(withNormalizedOffset: CGVector(dx: 0.15, dy: 0.5)).tap()
    }

    func tap(_ name: String, file: StaticString = #filePath, line: UInt = #line) {
        let button = app.buttons[name].firstMatch
        XCTAssertTrue(button.wait(for: \.isHittable, toEqual: true, timeout: 12), name, file: file, line: line)
        button.tap()
    }

    func launchWithWords() {
        app.launchArguments += ["-lamp-verse-fixture", "-lamp-word-targets"]
        launch()
        resizeTools(to: 0.48)
    }

    func readerWordIsMarked(_ key: String) -> Bool {
        let probe = app.descendants(matching: .any)["lamp.reader.wordFrames"].firstMatch
        guard let value = probe.value as? String,
              let frames = try? JSONDecoder().decode([String: CGRect].self, from: Data(value.utf8)),
              let frame = frames[key] else {
            XCTFail("Missing visible reader word " + key)
            return false
        }
        return frames["marked." + key] == frame
    }

    func tapReaderWord(_ key: String) {
        let probe = app.descendants(matching: .any)["lamp.reader.wordFrames"].firstMatch
        let deadline = Date().addingTimeInterval(12)
        var previous: CGRect?
        repeat {
            let value = probe.exists ? probe.value as? String : nil
            let frames = value.flatMap { try? JSONDecoder().decode([String: CGRect].self, from: Data($0.utf8)) }
            if let frame = frames?[key], frame == previous {
                app.coordinate(withNormalizedOffset: .zero)
                    .withOffset(CGVector(dx: frame.midX, dy: frame.midY)).tap()
                return
            }
            previous = frames?[key]
            RunLoop.current.run(until: Date().addingTimeInterval(0.1))
        } while Date() < deadline
        XCTFail("No stable visible frame for reader word \(key)")
    }

    func checkWordSheet(_ key: String) {
        XCTAssertTrue(app.buttons["lamp.lexicon.close"].firstMatch.wait(for: \.isHittable, toEqual: true, timeout: 10))
        XCTAssertTrue(app.staticTexts["lamp.lexicon.key.\(key)"].firstMatch.wait(for: \.isHittable, toEqual: true, timeout: 12))
    }

    func moveWordToPane(_ key: String) {
        checkWordSheet(key)
        tap("lamp.lexicon.more")
        tap("Open in Tool Pane")
        XCTAssertTrue(app.buttons["lamp.lexicon.close"].firstMatch.waitForNonExistence(timeout: 10))
    }

    func checkLexiconPane(_ key: String) {
        let tools = app.buttons["lamp.study.tools"].firstMatch
        XCTAssertTrue(tools.waitForExistence(timeout: 10), "Missing lexicon pane for \(key)")
        XCTAssertTrue(app.staticTexts["lamp.lexicon.key.\(key)"].firstMatch.wait(for: \.isHittable, toEqual: true, timeout: 12),
                      "Missing lexicon pane for \(key)")
        XCTAssertEqual(tools.value as? String, "Lexicon", "Missing lexicon pane for \(key)")
        XCTAssertFalse(app.buttons["lamp.lexicon.close"].exists)
        XCTAssertTrue(pinned.isHittable)
        XCTAssertEqual(pinned.label, "ἀγάπη")
    }

    func hideToolsAndOpenWord() {
        openMore()
        tap("Hide Tools")
        XCTAssertTrue(pinned.waitForNonExistence(timeout: 8))
        tapReaderWord("H430")
        XCTAssertTrue(app.buttons["lamp.lexicon.close"].firstMatch.wait(for: \.isHittable, toEqual: true, timeout: 10),
                      "Missing lexicon sheet for H430")
        XCTAssertTrue(app.staticTexts["lamp.lexicon.key.H430"].firstMatch.wait(for: \.isHittable, toEqual: true, timeout: 12),
                      "Missing lexicon sheet for H430")
        XCTAssertFalse(app.buttons["lamp.study.tools"].exists)
    }

    private func resizeTools(to fraction: CGFloat) {
        let divider = app.descendants(matching: .any)["Panel divider"].firstMatch
        XCTAssertTrue(divider.waitForExistence(timeout: 8))
        divider.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5)).press(
            forDuration: 0.15, thenDragTo: app.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: fraction)))
    }

    func openVerseMenu() {
        app.launchArguments.append("-lamp-verse-fixture")
        launch()
        resizeTools(to: 0.25)
        tap("lamp.study.tools")
        XCTAssertTrue(app.buttons["Verse"].firstMatch.waitForExistence(timeout: 6))
    }

    func chooseVerse() {
        tap("Verse")
        let title = app.staticTexts["lamp.verse.title"].firstMatch
        XCTAssertTrue(title.wait(for: \.label, toEqual: "Genesis 1:1", timeout: 12))
        XCTAssertTrue(app.staticTexts["Translation Notes"].firstMatch.waitForExistence(timeout: 6))
        XCTAssertTrue(app.staticTexts["Original Language"].firstMatch.exists)
        XCTAssertTrue(app.buttons["lamp.verse.word.0"].firstMatch.wait(for: \.isHittable, toEqual: true, timeout: 6))
        XCTAssertTrue(app.staticTexts["Cross-References"].firstMatch.exists)
        XCTAssertTrue(app.buttons["John 1:1–3"].firstMatch.wait(for: \.isHittable, toEqual: true, timeout: 6))
    }

    func openMore() {
        tap("lamp.study.options")
        XCTAssertTrue(app.buttons["Study Tools"].firstMatch.waitForExistence(timeout: 6))
    }

    func chooseWriting() {
        tap("lamp.study.pinMenu")
        tap("Choose…")
        tap("Writing")
        tap("lamp.writing.item")
        let alert = app.alerts.firstMatch
        XCTAssertTrue(alert.waitForExistence(timeout: 8))
        XCTAssertTrue(alert.staticTexts.matching(NSPredicate(format: "label CONTAINS %@", "Replaces ἀγάπη")).firstMatch.exists)
        alert.buttons["Pin Beside Reader"].firstMatch.tap()
        checkWriting()
    }

    func checkWriting() {
        XCTAssertTrue(pinned.wait(for: \.label, toEqual: "In the garden", timeout: 15))
        XCTAssertTrue(app.staticTexts["Writing · Read Only"].firstMatch.waitForExistence(timeout: 10))
        XCTAssertNotNil(hittableText("God planted a garden in Eden.", timeout: 15))
    }

    func openPeek(fromBook: Bool = false) {
        launch(fromBook: fromBook)
        openNote(fromBook: fromBook)
    }

    private func openLibraryPlace(_ place: String, title: String) {
        launch()
        chooseLibraryPlace(place, title: title)
    }

    var maryRow: XCUIElement { app.buttons["lamp.dictionary.entry.places.mary1"].firstMatch }

    func maryChip(_ number: Int) -> XCUIElement {
        app.buttons["Bible Names \(number)"].firstMatch
    }

    func dragArticle(from start: CGFloat, to end: CGFloat) {
        app.coordinate(withNormalizedOffset: CGVector(dx: start, dy: 0.55)).press(
            forDuration: 0.05, thenDragTo: app.coordinate(withNormalizedOffset: CGVector(dx: end, dy: 0.55))
        )
    }

    func dragChipRow(at chip: XCUIElement, from start: CGFloat, to end: CGFloat) {
        let y = (chip.frame.midY - app.frame.minY) / app.frame.height
        app.coordinate(withNormalizedOffset: CGVector(dx: start, dy: y)).press(
            forDuration: 0.05, thenDragTo: app.coordinate(withNormalizedOffset: CGVector(dx: end, dy: y))
        )
    }

    func scrollToLastChip() {
        for _ in 0..<4 where !maryChip(6).isHittable {
            dragChipRow(at: maryChip(2), from: 0.85, to: 0.15)
        }
        XCTAssertTrue(maryChip(6).wait(for: \.isHittable, toEqual: true, timeout: 5), "Scroll to the last chip")
    }

    func dragArticleVertically(from start: CGFloat, to end: CGFloat) {
        // Include sideways travel above the swipe threshold in a predominantly vertical drag.
        app.coordinate(withNormalizedOffset: CGVector(dx: 0.65, dy: start)).press(
            forDuration: 0.05, thenDragTo: app.coordinate(withNormalizedOffset: CGVector(dx: 0.4, dy: end))
        )
    }

    var secondChipVisible: Bool {
        let chip = maryChip(2)
        return chip.exists && chip.isHittable
    }

    // Test the visible tap target even when XCTest reports the bar as unhittable.
    func tapHeader(_ id: String, file: StaticString = #filePath, line: UInt = #line) {
        let button = app.buttons[id].firstMatch
        guard button.waitForExistence(timeout: 5) else {
            return XCTFail("Missing header control: \(id)", file: file, line: line)
        }
        button.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5)).tap()
    }

    func openAndCloseLibraryAfterScrolling() {
        openLibraryFromBack()
        let library = app.navigationBars["Library"].firstMatch
        XCTAssertTrue(library.waitForExistence(timeout: 10), "Library must open after scrolling")
        tap("Close")
        XCTAssertTrue(library.waitForNonExistence(timeout: 10))
    }

    func scrollDownArticle() {
        let end = "She returned to the disciples with the news."
        XCTAssertNil(hittableText(end, timeout: 0))
        for _ in 0..<4 where hittableText(end, timeout: 0) == nil {
            dragArticleVertically(from: 0.85, to: 0.25)
        }
        XCTAssertNotNil(hittableText(end, timeout: 5), "Vertical scrolling must keep the second article")
    }

    func openMary() {
        app.launchArguments += ["-lamp-study-today", "-lamp-study-ui-test", "-library.showUpgradeNote", "NO",
                                "-dictionaries.scope", "places", "-AppleLanguages", "(en)"]
        app.launchEnvironment["LAMP_TEST_DICTIONARY"] = #"""
            {"meta":{"schemaVersion":"3.1","id":"places","type":"dictionary","name":"Bible Names",
                     "keyType":"headword","language":"english"},
             "entries":[
                {"key":"mary1","lemma":"Mary","blocks":[
                    {"type":"paragraph","content":{"text":"Mary was the mother of Jesus."}},
                    {"type":"paragraph","content":{"text":"The angel Gabriel came to her in Nazareth, a town in Galilee. She was pledged to be married to Joseph, a descendant of David."}}]},
                {"key":"mary2","lemma":"Mary","blocks":[
                    {"type":"paragraph","content":{"text":"Mary Magdalene went to the tomb."}},
                    {"type":"paragraph","content":{"text":"Early on the first day of the week, while it was still dark, she saw that the stone had been removed from the entrance."}},
                    {"type":"paragraph","content":{"text":"Mary ran to Simon Peter and the disciple Jesus loved. She told them that the Lord had been taken from the tomb."}},
                    {"type":"paragraph","content":{"text":"Both disciples ran to the tomb. The other disciple reached it first, bent down and saw the linen cloths lying there."}},
                    {"type":"paragraph","content":{"text":"Simon Peter went inside. He saw the cloth that had covered the head of Jesus folded separately from the other linen."}},
                    {"type":"paragraph","content":{"text":"The other disciple also went inside. He saw and believed. The disciples then went back to their homes."}},
                    {"type":"paragraph","content":{"text":"Mary stood outside the tomb weeping. As she wept, she bent down to look inside and saw two angels dressed in white."}},
                    {"type":"paragraph","content":{"text":"One sat at the head and the other at the feet of the place where the body of Jesus had lain. They asked why she was crying."}},
                    {"type":"paragraph","content":{"text":"She told them that her Lord had been taken away and she did not know where they had put him."}},
                    {"type":"paragraph","content":{"text":"Turning around, she saw Jesus standing there, but did not recognize him. He asked whom she was looking for."}},
                    {"type":"paragraph","content":{"text":"Thinking he was the gardener, she asked where he had taken the body so she could carry it away."}},
                    {"type":"paragraph","content":{"text":"Jesus called her by name. She turned to him and answered in Aramaic, calling him Teacher."}},
                    {"type":"paragraph","content":{"text":"He sent her to his brothers with a message about his return to his Father and their Father, his God and their God."}},
                    {"type":"paragraph","content":{"text":"She returned to the disciples with the news."}}]},
                {"key":"mary3","lemma":"Mary","blocks":[{"type":"paragraph","content":{"text":"Mary of Bethany was the sister of Martha and Lazarus."}}]},
                {"key":"mary4","lemma":"Mary","blocks":[{"type":"paragraph","content":{"text":"Mary was the mother of John Mark."}}]},
                {"key":"mary5","lemma":"Mary","blocks":[{"type":"paragraph","content":{"text":"Mary was the mother of James and Joses."}}]},
                {"key":"mary6","lemma":"Mary","blocks":[{"type":"paragraph","content":{"text":"Paul greeted Mary in his letter to the Romans."}}]}]}
            """#
        app.launch()
        chooseLibraryPlace("dictionaries", title: nil)
        XCTAssertTrue(maryRow.wait(for: \.isHittable, toEqual: true, timeout: 15))
        maryRow.tap()
        XCTAssertTrue(maryChip(1).wait(for: \.isSelected, toEqual: true, timeout: 10))
        XCTAssertNotNil(hittableText("Mary was the mother of Jesus.", timeout: 8))
    }

    func openJohn(largeText: Bool = false) {
        app.launchArguments += ["-lamp-study-today", "-lamp-study-ui-test", "-library.showUpgradeNote", "NO",
                                "-dictionaries.scope", "", "-AppleLanguages", "(en)"]
        if largeText {
            app.launchArguments += ["-UIPreferredContentSizeCategoryName", "UICTContentSizeCategoryAccessibilityXXXL"]
        }
        let name = largeText ? "Bible Names and Their Meanings in the Old and New Testaments" : "Bible Names"
        app.launchEnvironment["LAMP_TEST_DICTIONARY"] = #"""
            {"meta":{"schemaVersion":"3.1","id":"places","type":"dictionary","name":"\#(name)",
                     "keyType":"headword","language":"english","seriesAbbrev":"BN"},
             "entries":[
                {"key":"john1","lemma":"John","blocks":[{"type":"paragraph","content":{"text":"John baptized in the Jordan."}}]},
                {"key":"john2","lemma":"John","blocks":[{"type":"paragraph","content":{"text":"John and James were sons of Zebedee."}}]}]}
            """#
        app.launchEnvironment["LAMP_TEST_PEOPLE"] = #"""
            {"meta":{"schemaVersion":"3.1","id":"people","type":"dictionary","name":"People","seriesAbbrev":"Ppl",
                     "keyType":"headword","language":"english"},
             "entries":[{"key":"john","lemma":"John","blocks":[
                {"type":"paragraph","content":{"text":"John was the brother of James."}}]}]}
            """#
        app.launch()
        chooseLibraryPlace("dictionaries", title: nil)
        tap("lamp.dictionary.entry.places.john1")
        let first = app.buttons[name + " 1"].firstMatch
        XCTAssertTrue(first.wait(for: \.isSelected, toEqual: true, timeout: 10))
        XCTAssertTrue(app.buttons[name + " 2"].firstMatch.exists)
        let people = app.buttons["People"].firstMatch
        XCTAssertTrue(people.exists)
        XCTAssertEqual(first.identifier, "lamp.dictionary.chip." + name + " 1")
        XCTAssertEqual(people.identifier, "lamp.dictionary.chip.People")
        XCTAssertNotNil(hittableText("John baptized in the Jordan.", timeout: 8))
        if largeText {
            XCTAssertGreaterThan(first.frame.height, 55)
            let row = app.scrollViews["Entries"].firstMatch
            XCTAssertTrue(row.waitForExistence(timeout: 5))
            XCTAssertEqual(first.value as? String, "BN 1",
                          "The long source must show its abbreviation BN 1")
            XCTAssertLessThanOrEqual(first.frame.width, row.frame.width, "The abbreviated chip must fit the row")
            XCTAssertEqual(people.value as? String, "People",
                           "A short source must keep its full name")
        }
    }

    func openLibraryFromBack() {
        let back = app.buttons["lamp.header.back"].firstMatch
        XCTAssertTrue(back.waitForExistence(timeout: 10))
        back.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5)).press(forDuration: 1)
        tap("Library")
    }

    private func chooseLibraryPlace(_ place: String, title: String?) {
        let library = app.buttons["lamp.bar.Library"].firstMatch
        if app.buttons["lamp.header.back"].firstMatch.exists {
            openLibraryFromBack()
        } else {
            XCTAssertTrue(library.waitForExistence(timeout: 45))
            library.tap()
        }
        XCTAssertTrue(app.navigationBars["Library"].waitForExistence(timeout: 10))
        let row = app.buttons["lamp.library.\(place)"].firstMatch
        for _ in 0..<5 where !row.isHittable {
            app.scrollViews.firstMatch.swipeUp(velocity: .slow)
        }
        XCTAssertTrue(row.wait(for: \.isHittable, toEqual: true, timeout: 5))
        row.tap()
        guard let title else { return }
        let heading = app.descendants(matching: .any)["lamp.header.title"].firstMatch
        XCTAssertTrue(heading.wait(for: \.label, toEqual: title, timeout: 10))
    }

    func openCommentaries() {
        app.launchArguments.append("-lamp-study-today")
        app.launchEnvironment["LAMP_TEST_COMMENTARY"] = #"""
            {"meta":{"schemaVersion":"2.3","id":"beginnings","type":"commentary","title":"Beginnings",
                     "seriesFull":"First Things","seriesAbbrev":"FT"},
             "book":"Gen","bookNumber":1,
             "frontMatter":{"sections":[{"id":"intro","title":"Introduction","blocks":[
                {"type":"paragraph","content":{"text":"Reading Genesis."}}]}]},
             "chapters":[{"chapter":1,"sections":[{"id":"light","title":"The first day","sv":1001001,"ev":1001005,
                "blocks":[{"type":"paragraph","content":{"text":"God names the light Day and the darkness Night."}}]}]}]}
            """#
        launch()
        let read = app.buttons["lamp.bar.Read"]
        XCTAssertTrue(read.waitForExistence(timeout: 45))
        read.tap()
        let references = "OpenBible.info Bible Cross References"
        tap("lamp.study.tools")
        tap(references)
        XCTAssertTrue(showsCommentary(references))
        chooseLibraryPlace("commentaries", title: "Commentaries")
        XCTAssertTrue(app.buttons["lamp.commentaries.beginnings"].firstMatch.waitForExistence(timeout: 15))
    }

    func showsCommentary(_ name: String) -> Bool {
        let selected = NSPredicate(format: "identifier == %@ AND value == %@", "lamp.study.tools", name)
        return app.buttons.matching(selected).firstMatch.waitForExistence(timeout: 15)
    }

    func chooseCommentary() {
        tap("lamp.commentaries.beginnings")
        XCTAssertTrue(showsCommentary("First Things"), "Commentary tool did not select First Things")
        XCTAssertTrue(app.buttons["lamp.study.pinned"].firstMatch.exists)
        XCTAssertNotNil(hittableText("God names the light Day and the darkness Night.", timeout: 15))
    }

    func openBibles() {
        app.launchArguments.append("-lamp-study-today")
        openLibraryPlace("bibles", title: "Bibles")
        XCTAssertTrue(app.buttons["lamp.bibles.ASV"].firstMatch.waitForExistence(timeout: 15))
    }

    func chooseAmericanStandard() {
        tap("lamp.bibles.ASV")
        let reader = app.buttons.matching(NSPredicate(format: "label CONTAINS 'ASV' AND label CONTAINS 'Genesis 1'")).firstMatch
        XCTAssertTrue(reader.waitForExistence(timeout: 15), "Reader did not open ASV at Genesis 1")
    }

    func openChats(_ demo: String = "list") {
        app.launchArguments += ["-lamp-study-today", "-AgentRemoteDemo", "library-" + demo]
        openLibraryPlace("chats", title: "Chats")
        if demo == "pair" {
            XCTAssertTrue(app.staticTexts["Not paired with your Mac"].firstMatch.waitForExistence(timeout: 10))
        } else {
            XCTAssertTrue(app.buttons["lamp.chats.light"].firstMatch.waitForExistence(timeout: 10))
            XCTAssertTrue(app.buttons["lamp.chats.parables"].firstMatch.exists)
            if demo == "stale" {
                XCTAssertTrue(app.staticTexts["Not connected to your Mac — showing the last list"].firstMatch.exists)
            }
        }
    }

    func openMarks(empty: Bool = false) {
        app.launchArguments.append("-lamp-study-today")
        app.launchEnvironment["LAMP_TEST_MARKS"] = empty ? "empty" : "both"
        openLibraryPlace("notesAndHighlights", title: "Notes & Highlights")
        if empty {
            XCTAssertTrue(app.staticTexts["No Notes or Highlights"].firstMatch.waitForExistence(timeout: 15))
        } else {
            XCTAssertTrue(app.buttons["lamp.marks.note"].firstMatch.waitForExistence(timeout: 15))
            XCTAssertTrue(app.buttons["lamp.marks.highlight"].firstMatch.waitForExistence(timeout: 10))
        }
    }

    func filterNotes() {
        app.segmentedControls.buttons["Notes"].firstMatch.tap()
        XCTAssertTrue(app.buttons["lamp.marks.highlight"].firstMatch.waitForNonExistence(timeout: 8),
                      "Highlight remained after filtering to notes")
        XCTAssertTrue(app.buttons["lamp.marks.note"].firstMatch.exists)
    }

    func openListedNote() {
        tap("lamp.marks.note")
        XCTAssertTrue(app.buttons["lamp.study.tools"].firstMatch.waitForExistence(timeout: 15))
        XCTAssertNotNil(hittableText("Read about Eden", timeout: 15), "Missing verse note in study pane")
    }

    func openQuizzes(withQuiz: Bool = true) {
        app.launchArguments.append("-lamp-study-today")
        if withQuiz {
            app.launchEnvironment["LAMP_TEST_QUIZ"] = #"""
                {"meta":{"schemaVersion":"1.0","id":"creation","type":"quiz","planId":"start","name":"Creation",
                  "description":"Questions about Genesis 1","ageGroups":[{"id":"adult","label":"Adult","ageRange":"18+"}]},
                 "days":[{"day":1,"readings":[{"sv":1001001,"ev":1001001,"quizzes":{"adult":[
                  {"question":"Who created the heavens?","answer":"God.","theme":"narrative",
                   "christFocused":false,"references":[1001001]}]}}]}]}
                """#
        } else {
            app.launchArguments.append("-lamp-empty-quizzes")
        }
        openLibraryPlace("quizzes", title: "Quizzes")
        if withQuiz { XCTAssertTrue(creation.waitForExistence(timeout: 10)) }
    }

    private var creation: XCUIElement {
        app.buttons.matching(NSPredicate(format: "label BEGINSWITH 'Creation'")).firstMatch
    }

    func openCreationQuiz() {
        creation.tap()
        XCTAssertTrue(app.buttons["Show Answer"].firstMatch.waitForExistence(timeout: 10),
                      "Missing quiz answer button")
        XCTAssertNotNil(hittableText("Who created the heavens?", timeout: 10))
    }

    func launch(fromBook: Bool = false, ai: Bool = false, list: Bool = false) {
        if ai { app.launchArguments += ["-AgentRemoteDemo", "chat"] }
        if list { app.launchArguments.append("-lamp-open-writings") }
        app.launchArguments += ["-lamp-study-ui-test", "-AppleLanguages", "(en)", "-toolPanelScrollLinked", "NO"]
        app.launchEnvironment["LAMP_TEST_DICTIONARY"] = #"""
            {"meta":{"schemaVersion":"3.1","id":"places","type":"dictionary","name":"Places in Genesis",
                     "keyType":"headword","language":"english"},
             "entries":[{"key":"eden","lemma":"Eden","blocks":[
                {"type":"paragraph","content":{"text":"God in Genesis","annotations":[
                    {"type":"strongs","start":0,"end":14,"data":{"strongs":"H430"}}]}},
                {"type":"paragraph","content":{"text":"Eden was the garden God planted in the east, where he put the man he had formed, with every tree pleasant to the sight and good for food."}},
                {"type":"paragraph","content":{"text":"Eden was the garden God planted in the east, where he put the man he had formed, with every tree pleasant to the sight and good for food."}},
                {"type":"paragraph","content":{"text":"Eden was the garden God planted in the east, where he put the man he had formed, with every tree pleasant to the sight and good for food."}},
                {"type":"paragraph","content":{"text":"Eden was the garden God planted in the east, where he put the man he had formed, with every tree pleasant to the sight and good for food."}},
                {"type":"paragraph","content":{"text":"Eden was the garden God planted in the east, where he put the man he had formed, with every tree pleasant to the sight and good for food."}},
                {"type":"paragraph","content":{"text":"Eden was the garden God planted in the east, where he put the man he had formed, with every tree pleasant to the sight and good for food."}},
                {"type":"paragraph","content":{"text":"Explore the rivers","annotations":[
                    {"type":"link","start":0,"end":18,"data":{"target":{"kind":"dictionary","module":"places","entry":"rivers"}}}]}}]},
                {"key":"rivers","lemma":"Rivers","blocks":[
                    {"type":"paragraph","content":{"text":"A river flowed out of Eden."}}]}]}
            """#
        if fromBook {
            app.launchEnvironment["LAMP_TEST_BOOK"] = #"""
                {"meta":{"schemaVersion":"1.0","id":"guide","type":"book","title":"Study guide","language":"en"},
                 "sections":[{"id":"first","type":"chapter","title":"Beginnings","content":[
                    {"type":"paragraph","content":{"text":"Genesis 1:1","annotations":[
                        {"type":"scripture","start":0,"end":11,"data":{"sv":1001001}}]}}]}]}
                """#
        }
        app.launch()
        if fromBook {
            tapLink("Genesis 1:1")
            let read = app.buttons["lamp.preview.read"].firstMatch
            XCTAssertTrue(read.waitForExistence(timeout: 15))
            read.tap()
        }
        if !list && !app.launchArguments.contains("-lamp-study-today") { XCTAssertTrue(pinned.wait(for: \.label, toEqual: "ἀγάπη", timeout: 45)) }
    }

    func openNote(fromBook: Bool = false) {
        if fromBook {
            app.buttons["lamp.study.options"].firstMatch.tap()
            let maximize = app.buttons["Maximize"].firstMatch
            XCTAssertTrue(maximize.waitForExistence(timeout: 5))
            maximize.tap()
            XCTAssertTrue(app.buttons["lamp.study.minimize"].firstMatch.waitForExistence(timeout: 8))
        }
        tapLink("Read about Eden")
        XCTAssertTrue(pin.wait(for: \.isHittable, toEqual: true, timeout: 12))
        XCTAssertTrue(open.wait(for: \.isHittable, toEqual: true, timeout: 5))
        XCTAssertTrue(app.staticTexts["Eden"].firstMatch.exists)
    }

    func checkReplacement() {
        XCTAssertTrue(app.staticTexts["Replaces ἀγάπη, which stays in Recent."].firstMatch.waitForExistence(timeout: 5))
    }

    func pinEden() {
        pin.tap()
        XCTAssertTrue(open.waitForNonExistence(timeout: 10))
        checkEden()
    }

    func checkEden() {
        XCTAssertTrue(pinned.wait(for: \.label, toEqual: "Eden", timeout: 10))
        XCTAssertTrue(app.buttons["lamp.study.tools"].firstMatch.exists)
        XCTAssertTrue(app.staticTexts["Places in Genesis"].firstMatch.waitForExistence(timeout: 10))
    }

    /// Drags inside the pane, between its header and the search field,
    /// until the pinned entry is at its end.
    func scrollPinToEnd() {
        for _ in 0..<8 {
            app.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.88)).press(
                forDuration: 0.05, thenDragTo: app.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.79)),
                withVelocity: .fast, thenHoldForDuration: 0)
        }
        Thread.sleep(forTimeInterval: 1)
    }

    func followRivers() {
        scrollPinToEnd()
        tapLink("Explore the rivers")
        XCTAssertTrue(pinned.wait(for: \.label, toEqual: "Rivers", timeout: 10))
        XCTAssertTrue(app.staticTexts["A river flowed out of Eden."].firstMatch.waitForExistence(timeout: 10))
        XCTAssertTrue(back.waitForExistence(timeout: 5))
    }
}
#endif

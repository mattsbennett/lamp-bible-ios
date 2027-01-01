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

    /// Not in a `defer`: a failure ends its test without running those.
    override func tearDownWithError() throws {
        XCUIDevice.shared.orientation = .portrait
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
        XCTAssertTrue(app.buttons["lamp.library.books"].waitForExistence(timeout: 10))
        try check("Library", "library")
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
        XCTAssertTrue(app.buttons["lamp.library.books"].waitForExistence(timeout: 10))
        try check("Library", "drag")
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
        XCTAssertTrue(study.maryRow.wait(for: \.isHittable, toEqual: true, timeout: 10), "One Back returns to the list")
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
        let ending = "She returned to the disciples with great joy."
        study.openMary(laterEnding: ending)
        study.maryChip(2).tap()
        XCTAssertNotNil(study.hittableText("Mary Magdalene went to the tomb.", timeout: 8))
        study.scrollDownArticle()
        XCTAssertFalse(study.secondChipVisible)

        // The fixture changes the dictionary as Lamp comes forward.
        XCUIDevice.shared.press(.home)
        XCTAssertTrue(study.app.wait(for: .runningBackground, timeout: 10) || study.app.state == .runningBackgroundSuspended)
        study.app.activate()
        // By its frame: XCTest fails a test that asks whether a block can be
        // tapped just as the article read again puts a new one in its place.
        let end = study.app.staticTexts[ending].firstMatch
        XCTAssertTrue(end.waitForExistence(timeout: 20), "The open article is read again")
        for _ in 0..<20 where end.frame.isEmpty { RunLoop.current.run(until: Date().addingTimeInterval(0.1)) }
        XCTAssertTrue(study.app.frame.contains(end.frame), "The article read again isn't sent to its top")
        for _ in 0..<4 where !study.secondChipVisible {
            study.dragArticleVertically(from: 0.25, to: 0.85)
        }
        XCTAssertTrue(study.maryChip(2).isHittable && study.maryChip(2).isSelected, "Keep the chosen entry after refresh")
        XCTAssertNotNil(study.hittableText("Mary Magdalene went to the tomb.", timeout: 8))
        study.tap("lamp.header.back")
        XCTAssertTrue(study.maryRow.wait(for: \.isHittable, toEqual: true, timeout: 10))
    }

    @MainActor
    func testVerticalScrollKeepsTheArticle() {
        let study = StudyReaderUI()
        study.openMary()
        study.maryChip(2).tap()
        XCTAssertNotNil(study.hittableText("Mary Magdalene went to the tomb.", timeout: 8))
        study.scrollDownArticle()
        XCTAssertFalse(study.secondChipVisible)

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
        XCTAssertTrue(study.maryRow.wait(for: \.isHittable, toEqual: true, timeout: 10),
                      "Back must return to the list after scrolling")
    }

    @MainActor
    func testAnEntryOpenedFromTheReaderKeepsItsWayToTheList() {
        let study = StudyReaderUI()
        study.app.launchArguments.append("-lamp-study-today")
        study.launch()
        study.tap("lamp.bar.Read")
        study.tap("lamp.study.pinMenu")
        study.tap("Open in Dictionaries")
        let browse = study.app.buttons["lamp.dictionary.browse"].firstMatch
        XCTAssertTrue(browse.wait(for: \.isHittable, toEqual: true, timeout: 12))
        browse.tap()
        XCTAssertTrue(browse.waitForNonExistence(timeout: 10), "A–Z must open the dictionary index")
        study.tap("lamp.header.back")
        XCTAssertTrue(study.app.buttons["lamp.study.pinMenu"].firstMatch.wait(for: \.isHittable, toEqual: true, timeout: 12),
                      "Back must return to the passage")
    }

    @MainActor
    func testArticleEdgeSwipeGoesBack() {
        let study = StudyReaderUI()
        study.openMary()
        study.maryChip(2).tap()
        XCTAssertTrue(study.maryChip(2).wait(for: \.isSelected, toEqual: true, timeout: 8))
        study.dragArticle(from: 0.005, to: 0.91)
        XCTAssertTrue(study.maryRow.wait(for: \.isHittable, toEqual: true, timeout: 10), "Edge swipe returns to the list")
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
        study.tap("lamp.chats.light")
        XCTAssertTrue(study.app.buttons["lamp.study.chatBack"].firstMatch.waitForExistence(timeout: 15),
                      "Chat did not cover the pane")
        XCTAssertTrue(study.app.staticTexts["The first day"].firstMatch.waitForExistence(timeout: 10))
    }

    /// A writing's chat opens over its writing, one in an installed module
    /// too, and Back from there is Chats as it was left. One this device
    /// hasn't got says so.
    @MainActor
    func testLibraryOpensWritingChatsAndComesBack() {
        let study = StudyReaderUI()
        let app = study.app
        app.launchArguments.append("-lamp-installed-writing")
        study.openChats()
        func row(_ id: String) -> XCUIElement { app.buttons["lamp.chats." + id].firstMatch }
        XCTAssertTrue(row("writing:garden").exists, "All leaves the writing chats out")
        app.segmentedControls.buttons["Writing"].firstMatch.tap()
        XCTAssertTrue(row("light").waitForNonExistence(timeout: 8), "A reader chat is listed with the writing chats")

        for (id, title) in [("garden", "In the garden"), ("published", "Morning by Morning")] {
            row("writing:" + id).tap()
            let chat = app.navigationBars.matching(NSPredicate(format: "identifier CONTAINS %@", title)).firstMatch
            XCTAssertTrue(chat.waitForExistence(timeout: 20), "\(title) didn't open with its chat")
            XCTAssertTrue(chat.staticTexts["Claude"].waitForExistence(timeout: 10), "The chat over \(title) isn't its own")
            XCTAssertEqual(app.staticTexts["What the assistant changes in the writing arrives with your library’s next sync."].exists,
                           id == "garden", "Only a writing the assistant can change says how its changes arrive")
            keepScreenshot("writing-chat-" + id)
            app.navigationBars.buttons["Close"].firstMatch.tap()
            XCTAssertTrue(chat.waitForNonExistence(timeout: 10))
            study.tap("lamp.header.back")
            XCTAssertTrue(row("writing:" + id).wait(for: \.isHittable, toEqual: true, timeout: 15), "Back isn't Chats")
            XCTAssertFalse(row("light").exists, "Chats forgot its filter")
        }

        row("writing:draft").tap()
        let alert = app.alerts["Can’t Open Writing"]
        XCTAssertTrue(alert.waitForExistence(timeout: 15), "Nothing says the writing isn't here")
        XCTAssertTrue(alert.staticTexts.matching(NSPredicate(format: "label CONTAINS 'Psalm 23'")).firstMatch.exists)
        keepScreenshot("writing-chat-missing")
        alert.buttons["OK"].tap()
        XCTAssertTrue(row("writing:draft").wait(for: \.isHittable, toEqual: true, timeout: 10))

        study.chooseLibraryPlace("chats", title: "Chats")
        XCTAssertTrue(row("writing:draft").waitForExistence(timeout: 10))
        XCTAssertFalse(row("light").exists, "Opened again, Chats forgot its filter")
    }

    @MainActor
    func testLibraryFiltersMarksAndOpensNote() {
        let study = StudyReaderUI()
        study.openMarks()
        study.filterNotes()
        study.openListedNote()
    }

    /// The chapter's one note deleted, its notes are ready for the next.
    @MainActor
    func testDeletingAChaptersOnlyNoteLeavesRoomForAnother() {
        let study = StudyReaderUI()
        let app = study.app
        study.openMarks()
        study.filterNotes()
        study.openListedNote()
        study.tap("lamp.note.options.v1")
        let delete = app.buttons.matching(NSPredicate(format: "label == 'Delete Note'"))
        XCTAssertTrue(delete.firstMatch.wait(for: \.isHittable, toEqual: true, timeout: 10))
        delete.firstMatch.tap()
        XCTAssertTrue(app.staticTexts["Delete this note?"].firstMatch.waitForExistence(timeout: 10))
        let isAsked = XCTNSPredicateExpectation(predicate: NSPredicate { _, _ in
            delete.allElementsBoundByIndex.contains(where: \.isHittable)
        }, object: nil)
        XCTAssertEqual(XCTWaiter().wait(for: [isAsked], timeout: 10), .completed, "Nothing confirms the deletion")
        delete.allElementsBoundByIndex.last(where: \.isHittable)?.tap()
        let blank = app.descendants(matching: .any)
            .matching(NSPredicate(format: "label BEGINSWITH 'Add a note on this chapter'")).firstMatch
        let isReady = blank.wait(for: \.isHittable, toEqual: true, timeout: 10)
        let shot = XCTAttachment(screenshot: XCUIScreen.main.screenshot())
        shot.name = "only-note-deleted"
        shot.lifetime = .keepAlways
        add(shot)
        XCTAssertTrue(isReady, "Nothing to write in once the only note is deleted")
        blank.tap()
        XCTAssertTrue(app.keyboards.firstMatch.waitForExistence(timeout: 15), "The chapter note does not open")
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

    /// The reader's Chat panel lists the Mac's reader chats, not its
    /// writings' chats, which open from their writings.
    @MainActor
    func testReaderChatListLeavesOutWritingChats() {
        let study = StudyReaderUI()
        study.launch(ai: true)
        study.openMore()
        study.tap("Chat")
        let chats = study.app.buttons["Chats"].firstMatch
        XCTAssertTrue(chats.waitForExistence(timeout: 8), "The Chat panel didn't open its chat")
        chats.tap()
        func row(_ title: String) -> XCUIElement {
            study.app.buttons.matching(NSPredicate(format: "label CONTAINS %@", title)).firstMatch
        }
        XCTAssertTrue(row("Romans 5").waitForExistence(timeout: 8), "The list of chats didn't show")
        // Isaiah 53 comes after the writing's chat, so the list has reached past it.
        XCTAssertTrue(row("Isaiah 53").exists)
        XCTAssertFalse(row("Notes for Sunday").exists, "A writing's chat is listed in the reader")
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

    @MainActor func testPaneHeaderFitsAndKeepsSyncInItsMenu() {
        let study = StudyReaderUI()
        let app = study.app
        study.launch()
        let tools = app.buttons["lamp.study.tools"].firstMatch
        XCTAssertTrue(tools.wait(for: \.isHittable, toEqual: true, timeout: 45))
        // The pin alone is no wider than a finger. The tools have the rest.
        let pin = app.buttons["lamp.study.pinMenu"].firstMatch
        XCTAssertTrue(pin.exists)
        if study.pinned.exists {
            pin.tap()
            study.tap("Unpin")
            XCTAssertTrue(study.pinned.waitForNonExistence(timeout: 5))
        }
        XCTAssertEqual(pin.frame.width, 44, accuracy: 1)
        XCTAssertLessThanOrEqual(pin.frame.minX - tools.frame.maxX, 2)
        XCTAssertGreaterThan(tools.frame.width, app.frame.width * 0.35)
        let options = app.buttons["lamp.study.options"].firstMatch
        XCTAssertEqual(options.value as? String ?? "", "", "Sync that is off needs no attention")
        XCTAssertFalse(app.descendants(matching: .any)["lamp.study.sync"].exists)
        options.tap()
        let sync = app.descendants(matching: .any)["lamp.study.sync"].firstMatch
        XCTAssertTrue(sync.waitForExistence(timeout: 5))
        XCTAssertTrue(sync.label.hasSuffix("Sync is off."), sync.label)
        keepScreenshot("pane-menu")
    }

    /// A device an older version left with the in-app Bible off, by choice or
    /// by sync, opens its readings in the reader with nothing to turn on.
    @MainActor func testReadingsOpenInTheReaderWithTheOldSwitchOff() {
        for way in ["Start Reading", "name", "Continue"] {
            let study = StudyReaderUI()
            let app = study.app
            app.launchArguments += ["-lamp-study-today", "-lamp-today-plans", "-lamp-in-app-bible-off",
                                    "-lamp-continue-fixture", "-library.showUpgradeNote", "NO"]
            study.launch()
            XCTAssertTrue(app.buttons["Start Reading"].firstMatch.wait(for: \.isHittable, toEqual: true, timeout: 45), way)
            switch way {
            case "name":
                // The name beside the circle that ticks it, a button of its own.
                let circle = app.buttons.matching(NSPredicate(format: "value == 'Not read'")).firstMatch
                app.buttons.matching(NSPredicate(format: "label BEGINSWITH %@ AND value != 'Not read'", circle.label))
                    .firstMatch.tap()
            case "Continue":
                study.tap("lamp.bar.Library")
                study.tap("lamp.continue.reading")
            default:
                study.tap(way)
            }
            XCTAssertTrue(app.buttons["lamp.reader.options"].firstMatch.waitForExistence(timeout: 15), way)
            app.terminate()
        }
    }

    @MainActor func testEveryPageUnderTheBarScrollsClearOfIt() {
        let study = StudyReaderUI()
        let app = study.app
        app.launchArguments += ["-lamp-study-today", "-lamp-today-plans", "-library.showUpgradeNote", "NO"]
        study.launch()
        let bar = app.buttons["lamp.bar.Today"].firstMatch
        XCTAssertTrue(bar.wait(for: \.isHittable, toEqual: true, timeout: 45))
        XCTAssertTrue(app.buttons["Start Reading"].firstMatch.waitForExistence(timeout: 15))
        assertEndClearsBar(app, app.staticTexts.matching(NSPredicate(format: "label ENDSWITH ' min'")), "Today")
        study.tap("lamp.bar.Settings")
        assertEndClearsBar(app, app.staticTexts.matching(NSPredicate(format: "label BEGINSWITH 'Temporarily renders the reader text'")),
                           "Settings")
        study.tap("lamp.bar.Library")
        assertEndClearsBar(app, app.buttons.matching(NSPredicate(format: "identifier BEGINSWITH 'lamp.library.'")), "Library")
        study.tap("lamp.bar.Settings")
        for page in ["Translations & Lexicons", "Module Manager"] {
            study.tap("lamp.bar.Today")
            study.tap("lamp.bar.Settings")
            study.tap("lamp.bar.Settings")
            let row = app.buttons.matching(NSPredicate(format: "label CONTAINS %@", page)).firstMatch
            for _ in 0..<8 where !row.isHittable { app.swipeUp(velocity: .slow) }
            row.tap()
            XCTAssertTrue(app.buttons["lamp.header.back"].waitForExistence(timeout: 10))
            assertEndClearsBar(app, app.cells, page)
        }
    }

    @MainActor private func assertEndClearsBar(_ app: XCUIApplication, _ rows: XCUIElementQuery, _ page: String) {
        // A lazy list makes its last row only as it nears it.
        for _ in 0..<20 where !rows.firstMatch.exists { app.swipeUp(velocity: .fast) }
        XCTAssertTrue(rows.firstMatch.waitForExistence(timeout: 10), page)
        let start = rows.allElementsBoundByIndex.last?.frame
        var last = start
        for _ in 0..<20 {
            app.swipeUp(velocity: .fast)
            let next = rows.allElementsBoundByIndex.last?.frame
            if next == last { break }
            last = next
        }
        let top = app.buttons["lamp.bar.Today"].frame.minY
        XCTAssertLessThanOrEqual(last?.maxY ?? .infinity, top + 1, "The end of \(page) is behind the bar")
        if last != start {
            XCTAssertGreaterThan(last?.maxY ?? 0, top - 90, "\(page) keeps a second margin above the bar")
        }
        keepScreenshot("end-of-\(page)")
    }

    /// From Today, to read and to edit, and in an iPad window smaller than
    /// the screen where the simulator has windows.
    @MainActor func testAWritingStartsBelowItsHeaderInEveryModeAndGoesBackToItsList() {
        let study = StudyReaderUI()
        let app = study.app
        app.launchArguments += ["-lamp-study-today", "-library.showUpgradeNote", "NO"]
        study.launch()
        let title = app.descendants(matching: .any)["lamp.header.title"].firstMatch
        let row = app.buttons["lamp.writing.item"].firstMatch
        func open(_ window: String) {
            XCTAssertTrue(app.buttons["lamp.bar.Today"].firstMatch.wait(for: \.isSelected, toEqual: true, timeout: 20))
            study.chooseLibraryPlace("writing", title: nil)
            XCTAssertTrue(row.wait(for: \.isHittable, toEqual: true, timeout: 15))
            row.tap()
            XCTAssertTrue(title.wait(for: \.label, toEqual: "In the garden", timeout: 15), window)
            // The title is a button while writing.
            let heading = app.descendants(matching: .any)
                .matching(NSPredicate(format: "label == 'In the garden' AND identifier == ''")).firstMatch
            for mode in ["Read", "Visual Edit"] {
                if mode != "Read" {
                    // Its frame takes in Files' beside it as the capsule settles.
                    let button = app.buttons["Mode: Read"].firstMatch
                    XCTAssertTrue(button.wait(for: \.isHittable, toEqual: true, timeout: 10))
                    button.coordinate(withNormalizedOffset: CGVector(dx: 0.85, dy: 0.5)).tap()
                    study.tap(mode)
                }
                XCTAssertTrue(app.buttons["Mode: \(mode)"].firstMatch.waitForExistence(timeout: 15), window)
                let body = app.webViews.descendants(matching: .any)
                    .matching(NSPredicate(format: "value CONTAINS 'God planted a garden'")).firstMatch
                XCTAssertTrue(body.waitForExistence(timeout: 20), "\(window), \(mode)")
                keepScreenshot("header-\(window)-\(mode)")
                XCTAssertGreaterThanOrEqual(heading.frame.minY, title.frame.maxY, "\(window), \(mode): behind the header")
                XCTAssertGreaterThanOrEqual(body.frame.minY, heading.frame.maxY - 8, "\(window), \(mode)")
            }
            study.tap("lamp.header.back")
            XCTAssertTrue(row.wait(for: \.isHittable, toEqual: true, timeout: 10), "\(window): Back skipped the list")
            study.tap("lamp.header.back")
            XCTAssertTrue(title.wait(for: \.label, toEqual: "Library", timeout: 10), window)
            study.tap("lamp.bar.Today")
        }
        open("screen")
        let window = app.windows.firstMatch
        let whole = window.frame
        guard whole.width > 700 else { return }
        window.coordinate(withNormalizedOffset: CGVector(dx: 1, dy: 1)).withOffset(CGVector(dx: -6, dy: -6))
            .press(forDuration: 0.3, thenDragTo: window.coordinate(withNormalizedOffset: CGVector(dx: 0.7, dy: 0.75)))
        keepScreenshot("window")
        if window.frame.width < whole.width - 50 { open("window") }
    }

    @MainActor func testWritingStartsBelowItsHeader() {
        let study = StudyReaderUI()
        let app = study.app
        app.launchArguments += ["-lamp-study-today", "-library.showUpgradeNote", "NO"]
        study.launch()
        study.tap("lamp.bar.Library")
        study.tap("lamp.library.writing")
        for _ in 0..<2 { // Back returns to the list.
            let row = app.staticTexts["In the garden"].firstMatch
            XCTAssertTrue(row.wait(for: \.isHittable, toEqual: true, timeout: 12))
            row.tap()
            let title = app.staticTexts["lamp.header.title"].firstMatch
            XCTAssertTrue(title.wait(for: \.label, toEqual: "In the garden", timeout: 10))
            let heading = app.staticTexts.matching(NSPredicate(format: "label == 'In the garden' AND identifier == ''")).firstMatch
            let body = app.webViews.descendants(matching: .any)
                .matching(NSPredicate(format: "value CONTAINS 'God planted a garden'")).firstMatch
            XCTAssertTrue(body.waitForExistence(timeout: 20))
            XCTAssertGreaterThanOrEqual(heading.frame.minY, title.frame.maxY, "The heading starts behind the header")
            XCTAssertGreaterThanOrEqual(body.frame.minY, heading.frame.maxY - 8)
            let files = app.buttons["Files"].firstMatch, mode = app.buttons["Mode: Read"].firstMatch
            XCTAssertTrue(files.wait(for: \.isHittable, toEqual: true, timeout: 10))
            XCTAssertTrue(mode.isHittable)
            XCTAssertEqual(files.frame.midY, mode.frame.midY, accuracy: 1)
            XCTAssertEqual(files.frame.maxX, mode.frame.minX, accuracy: 1, "Files and the mode share one capsule")
            XCTAssertFalse(app.toolbars.buttons["Files"].exists, "A system bar misplaces what arrives during a push")
            study.tap("lamp.header.back")
        }
    }

    /// A finished turn's notification opens the writing and its assistant, as
    /// the writing slides in and as another slides away from over it.
    @MainActor func testAFinishedTurnOpensItsWritingAndTheAssistant() {
        let study = StudyReaderUI()
        let app = study.app
        app.launchArguments += ["-lamp-study-today", "-lamp-finished-turn",
                                "-AgentRemoteDemo", "chat", "-library.showUpgradeNote", "NO"]
        study.launch()
        XCTAssertTrue(app.buttons["lamp.bar.Library"].waitForExistence(timeout: 30))
        let ask = app.buttons["Ask the Assistant"].firstMatch
        let chat = app.navigationBars.matching(NSPredicate(format: "identifier CONTAINS 'In the garden'")).firstMatch
        func finishTurn() {
            XCUIDevice.shared.press(.home)
            app.activate()
        }
        func closeChat() {
            app.navigationBars.buttons["Close"].firstMatch.tap()
            XCTAssertTrue(chat.waitForNonExistence(timeout: 10))
            XCTAssertTrue(ask.wait(for: \.isHittable, toEqual: true, timeout: 10))
        }
        finishTurn()
        XCTAssertTrue(chat.waitForExistence(timeout: 20), "The assistant didn't open with the writing")
        keepScreenshot("turn-opened")
        closeChat()
        ask.tap()
        XCTAssertTrue(chat.waitForExistence(timeout: 20), "Ask did nothing in a writing's sheet")
        closeChat()

        app.buttons["Files"].firstMatch.tap()
        let file = app.buttons["Add File"].firstMatch
        XCTAssertTrue(file.waitForExistence(timeout: 15))
        finishTurn()
        XCTAssertTrue(chat.waitForExistence(timeout: 20), "The assistant didn't open as Files closed")
        XCTAssertFalse(file.exists)
        keepScreenshot("turn-over-files")
        closeChat()
    }

    /// `typeText` types as a hardware keyboard does: the system's keyboard
    /// goes, and its short bar comes.
    @MainActor
    func testAHardwareKeyboardHidesNeitherTheTextNorTheButtons() {
        let study = StudyReaderUI()
        let app = study.app
        study.launch(list: true)
        study.tapLink("In the garden")
        let page = app.webViews.firstMatch, back = app.buttons["lamp.header.back"].firstMatch
        /// A text field until the page is first tapped.
        func text(_ words: String) -> XCUIElement {
            page.descendants(matching: .any).matching(NSPredicate(
                format: "(elementType == %d AND label CONTAINS %@) OR (elementType == %d AND value CONTAINS %@)",
                XCUIElement.ElementType.staticText.rawValue, words, XCUIElement.ElementType.textField.rawValue, words
            )).firstMatch
        }
        /// The heading stands between the bar and the text, and nothing else.
        func isBelowTheBar(_ words: String, line: UInt = #line) {
            let text = text(words)
            XCTAssertTrue(text.waitForExistence(timeout: 20), words, line: line)
            XCTAssertTrue(back.exists, line: line)
            let gap = text.frame.minY - back.frame.maxY
            XCTAssertTrue((1...170).contains(gap), "\(gap) from the bar to the text", line: line)
        }
        /// All of it fits, so a swipe leaves it where it was.
        func staysAsItIsSwiped(line: UInt = #line) {
            let before = text("garden in Eden").frame.minY
            page.swipeUp()
            XCTAssertEqual(text("garden in Eden").frame.minY, before, accuracy: 1, line: line)
        }
        isBelowTheBar("garden in Eden")
        keepScreenshot("opened")
        staysAsItIsSwiped()
        study.tap("Mode: Read")
        study.tap("Visual Edit")
        let mode = app.buttons["Mode: Visual Edit"].firstMatch
        XCTAssertTrue(mode.waitForExistence(timeout: 15))
        isBelowTheBar("garden in Eden")
        staysAsItIsSwiped()
        keepScreenshot("editing")
        page.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5)).tap()
        XCTAssertTrue(app.buttons["Text Style"].firstMatch.waitForExistence(timeout: 15))
        let tip = app.buttons["Continue"].firstMatch
        if tip.waitForExistence(timeout: 3) {
            tip.tap()
            XCTAssertTrue(tip.waitForNonExistence(timeout: 10))
        }
        page.typeText(" And the Lord God took the man and put him in it.")
        isBelowTheBar("put him in it")
        keepScreenshot("hardware-keyboard")

        // A simulator can keep its own keyboard up, which covers the buttons.
        // Hidden on an iPad, that leaves the short bar.
        guard UIDevice.current.userInterfaceIdiom == .pad else { return }
        let hide = app.buttons["Hide keyboard"].firstMatch
        // Its keys can still be listed when it has gone, below the screen.
        if hide.waitForExistence(timeout: 3), app.frame.contains(hide.frame) { hide.tap() }
        XCTAssertTrue(mode.wait(for: \.isHittable, toEqual: true, timeout: 10), "The short bar covers the buttons")
        mode.tap()
        XCTAssertTrue(app.buttons["Edit Metadata"].firstMatch.waitForExistence(timeout: 10))

        // Markdown scrolls inside its own field, so the field ends above them.
        study.tap("Markdown Edit")
        let markdown = app.buttons["Mode: Markdown Edit"].firstMatch
        XCTAssertTrue(markdown.waitForExistence(timeout: 10))
        let field = page.textViews.firstMatch
        XCTAssertTrue(field.waitForExistence(timeout: 10))
        field.tap()
        field.typeText("\n\nTigris")
        if hide.waitForExistence(timeout: 3), app.frame.contains(hide.frame) { hide.tap() }
        // A whole keyboard covers them, and shortens the field by more.
        XCTAssertTrue(markdown.wait(for: \.isHittable, toEqual: true, timeout: 10), "The short bar covers the buttons")
        keepScreenshot("markdown-hardware-keyboard")
        XCTAssertLessThanOrEqual(field.frame.maxY, markdown.frame.minY, "The last line is typed behind the buttons")

        // Chosen with the caret in the Markdown, Visual has no caret yet.
        markdown.tap()
        study.tap("Visual Edit")
        XCTAssertTrue(mode.waitForExistence(timeout: 10))
        XCTAssertTrue(app.buttons["Text Style"].firstMatch.waitForNonExistence(timeout: 5), "The tools show with nothing being typed")
        keepScreenshot("visual-after-markdown")
    }

    /// The garden is left while it's edited, for the rivers, whose link goes
    /// back to it.
    @MainActor func testALinkToAnOpenWritingGoesBackToItAsItWasLeft() {
        let study = StudyReaderUI()
        let app = study.app
        app.launchArguments += ["-lamp-study-today", "-lamp-linked-writings",
                                "-AgentRemoteDemo", "chat", "-library.showUpgradeNote", "NO"]
        study.launch()
        func page(_ text: String) -> XCUIElement {
            app.webViews.containing(NSPredicate(format: "value CONTAINS[c] %@ OR label CONTAINS[c] %@", text, text)).firstMatch
        }
        func link(_ id: String) {
            study.openFromAnotherApp("lampbible://writing/\(id)")
        }
        /// iOS explains sliding to type once on a new simulator, over the
        /// bar, and takes what is typed meanwhile.
        func dismissTip() {
            let tip = app.buttons["Continue"].firstMatch
            guard tip.waitForExistence(timeout: 3) else { return }
            tip.tap()
            XCTAssertTrue(tip.waitForNonExistence(timeout: 10))
        }
        /// What is typed can reach the page after the typing returns.
        func edit(_ shown: XCUIElement, _ text: String) {
            study.tap("Mode: Read")
            study.tap("Visual Edit")
            XCTAssertTrue(app.buttons["Mode: Visual Edit"].waitForExistence(timeout: 10))
            shown.tap()
            XCTAssertTrue(app.keyboards.firstMatch.waitForExistence(timeout: 10))
            dismissTip()
            shown.typeText(text)
            XCTAssertTrue(page(text).waitForExistence(timeout: 10))
        }
        study.tap("lamp.bar.Library")
        study.tap("lamp.library.writing")
        let row = app.staticTexts["In the garden"].firstMatch
        XCTAssertTrue(row.wait(for: \.isHittable, toEqual: true, timeout: 15))
        row.tap()
        XCTAssertTrue(page("garden in Eden").waitForExistence(timeout: 20))
        edit(page("garden in Eden"), "Tigris")

        link("rivers")
        XCTAssertTrue(app.staticTexts["Of rivers"].firstMatch.waitForExistence(timeout: 20))
        let back = app.links["Read of the garden"].firstMatch
        XCTAssertTrue(back.wait(for: \.isHittable, toEqual: true, timeout: 20))
        keepScreenshot("linked-over")
        back.tap()
        XCTAssertTrue(back.waitForNonExistence(timeout: 10), "The rivers' sheet stayed")
        XCTAssertTrue(app.buttons["Mode: Visual Edit"].firstMatch.waitForExistence(timeout: 10))
        XCTAssertFalse(app.buttons["Mode: Read"].firstMatch.exists, "The garden opened again, to read")
        XCTAssertTrue(page("Tigris").waitForExistence(timeout: 10), "The words typed there are gone")
        keepScreenshot("linked-back")

        // What is typed in the one that closes is saved as it goes.
        link("rivers")
        XCTAssertTrue(back.waitForExistence(timeout: 20))
        edit(page("Read of the garden"), "Gihon")
        link("garden")
        XCTAssertTrue(page("Gihon").waitForNonExistence(timeout: 10))
        XCTAssertTrue(page("Tigris").waitForExistence(timeout: 10))
        link("rivers")
        XCTAssertTrue(page("Gihon").waitForExistence(timeout: 20), "The closed writing lost its last words")

        // Over a sheet of a writing's own too, which closes on the way back.
        link("garden")
        XCTAssertTrue(page("Gihon").waitForNonExistence(timeout: 10))
        func stopTyping() {
            dismissTip()
            guard app.keyboards.firstMatch.exists else { return }
            study.tap(UIDevice.current.userInterfaceIdiom == .pad ? "Hide keyboard" : "Done")
            XCTAssertTrue(app.keyboards.firstMatch.waitForNonExistence(timeout: 10))
        }
        /// An iPad's shortcuts bar takes every touch beside it, so the
        /// page's buttons have to stand clear of it.
        func press(_ button: XCUIElement) {
            XCTAssertTrue(button.wait(for: \.isHittable, toEqual: true, timeout: 15), button.debugDescription)
            button.tap()
        }
        for (own, shown) in [("Files", app.buttons["Add File"]), ("Edit Metadata", app.textFields["Title"])] {
            stopTyping()
            if own == "Edit Metadata" { press(app.buttons.matching(NSPredicate(format: "label BEGINSWITH 'Mode: '")).firstMatch) }
            press(app.buttons[own].firstMatch)
            XCTAssertTrue(shown.firstMatch.waitForExistence(timeout: 15), own)
            link("rivers")
            XCTAssertTrue(page("Gihon").waitForExistence(timeout: 20), "\(own) kept the rivers from opening")
            keepScreenshot("linked-over-\(own)")
            link("garden")
            XCTAssertTrue(shown.firstMatch.waitForNonExistence(timeout: 15), "The garden is still under \(own)")
            XCTAssertFalse(page("Gihon").exists)
        }

        // The assistant doesn't say it may be closed. A link opens over it,
        // and one back to the garden waits for it.
        stopTyping()
        press(app.buttons["Ask the Assistant"].firstMatch)
        let assistant = app.navigationBars["In the garden"].buttons["Close"].firstMatch
        XCTAssertTrue(assistant.waitForExistence(timeout: 15))
        link("rivers")
        XCTAssertTrue(page("Gihon").waitForExistence(timeout: 20), "The assistant kept the rivers from opening")
        keepScreenshot("linked-over-assistant")
        link("garden")
        let notice = app.alerts["Not Opened Yet"]
        XCTAssertTrue(notice.waitForExistence(timeout: 10), "The link waits, and nothing says so")
        notice.buttons["OK"].tap()
        XCTAssertTrue(notice.waitForNonExistence(timeout: 10))
        XCTAssertTrue(page("Gihon").exists, "It closed what is over the assistant")
        // An iPad lists the assistant's too, under the rivers.
        app.buttons.matching(identifier: "Close").allElementsBoundByIndex.first(where: \.isHittable)?.tap()
        XCTAssertTrue(page("Gihon").waitForNonExistence(timeout: 15))
        XCTAssertTrue(assistant.wait(for: \.isHittable, toEqual: true, timeout: 10), "The assistant closed for the link")
        press(assistant)
        XCTAssertTrue(assistant.waitForNonExistence(timeout: 10))
        XCTAssertTrue(page("Tigris").waitForExistence(timeout: 10))
        stopTyping()

        // A file being added keeps its text, in front.
        press(app.buttons["Files"].firstMatch)
        study.tap("Add File")
        let name = app.textFields["File name"].firstMatch
        XCTAssertTrue(name.wait(for: \.isHittable, toEqual: true, timeout: 10))
        // It can be touched before its sheet has stopped moving.
        var place = CGRect.null
        for _ in 0..<20 where name.frame != place {
            place = name.frame
            RunLoop.current.run(until: Date().addingTimeInterval(0.4))
        }
        // One tap is enough, though the page under the sheets had the typing.
        name.tap()
        name.typeText("outline.md")
        let words = app.textViews.firstMatch
        words.tap()
        words.typeText("Four rivers")
        link("rivers")
        XCTAssertTrue(page("Gihon").waitForExistence(timeout: 20))
        link("garden")
        XCTAssertTrue(page("Gihon").waitForNonExistence(timeout: 10))
        XCTAssertTrue(name.wait(for: \.isHittable, toEqual: true, timeout: 10), "The new file closed")
        XCTAssertEqual(name.value as? String, "outline.md")
        XCTAssertEqual(words.value as? String, "Four rivers")
        keepScreenshot("linked-file-kept")
        study.tap("Cancel")
        study.tap("Discard Changes")
        study.tap("Close")
        XCTAssertTrue(page("Tigris").waitForExistence(timeout: 10))
    }

    /// The filter takes its choices from the list as it appears, so what
    /// hides it on an iPhone held sideways would undo them.
    @MainActor func testALinkOverTheWritingFilterKeepsWhatIsChosen() {
        let study = StudyReaderUI()
        let app = study.app
        app.launchArguments += ["-lamp-study-today", "-lamp-linked-writings", "-library.showUpgradeNote", "NO"]
        study.launch()
        study.tap("lamp.bar.Library")
        study.tap("lamp.library.writing")
        XCTAssertTrue(app.staticTexts["In the garden"].firstMatch.waitForExistence(timeout: 15))
        let byDate = app.switches["Filter by Date"].firstMatch, rivers = app.links["Read of the garden"].firstMatch
        for isSideways in [false, true] {
            XCUIDevice.shared.orientation = isSideways ? .landscapeLeft : .portrait
            study.tap("More")
            study.tap("Filter")
            XCTAssertTrue(byDate.wait(for: \.isHittable, toEqual: true, timeout: 10))
            byDate.switches.firstMatch.tap()
            XCTAssertEqual(byDate.value as? String, "1")
            study.openFromAnotherApp("lampbible://writing/rivers")
            if isSideways && UIDevice.current.userInterfaceIdiom == .phone {
                XCTAssertFalse(rivers.waitForExistence(timeout: 5), "It hides the filter")
                XCTAssertEqual(byDate.value as? String, "1")
                keepScreenshot("filter-sideways")
                let notice = app.alerts["Not Opened Yet"]
                XCTAssertTrue(notice.exists, "The link waits, and nothing says so")
                notice.buttons["OK"].tap()
                XCTAssertTrue(notice.waitForNonExistence(timeout: 10))
                study.tap("Cancel")
                XCTAssertTrue(rivers.waitForExistence(timeout: 20), "The link was dropped")
                study.tap("Close")
            } else {
                XCTAssertTrue(rivers.waitForExistence(timeout: 20))
                keepScreenshot("filter-under-link")
                study.tap("Close")
                XCTAssertTrue(byDate.wait(for: \.isHittable, toEqual: true, timeout: 10), "The filter closed")
                XCTAssertEqual(byDate.value as? String, "1", "What was chosen has gone")
                study.tap("Cancel")
            }
            XCTAssertTrue(rivers.waitForNonExistence(timeout: 10))
        }
    }

    /// An import's question stands in a window of its own.
    @MainActor func testALinkOpensUnderAnImportsQuestion() {
        let study = StudyReaderUI()
        let app = study.app
        app.launchArguments += ["-lamp-study-today", "-lamp-import-question", "-library.showUpgradeNote", "NO"]
        study.launch()
        let replace = app.buttons["Replace"].firstMatch
        XCTAssertTrue(replace.waitForExistence(timeout: 45))
        study.openFromAnotherApp("lampbible://writing/garden")
        let writing = app.webViews.firstMatch
        XCTAssertTrue(writing.waitForExistence(timeout: 20), "The question kept the writing from opening")
        XCTAssertTrue(replace.wait(for: \.isHittable, toEqual: true, timeout: 10), "The question went")
        keepScreenshot("link-under-question")
        replace.tap()
        XCTAssertTrue(replace.waitForNonExistence(timeout: 10))
        XCTAssertTrue(writing.exists, "The writing closed with the question")
        XCTAssertTrue(app.buttons["Mode: Read"].firstMatch.wait(for: \.isHittable, toEqual: true, timeout: 15))
        keepScreenshot("question-answered")
        study.tap("Close")
        XCTAssertTrue(app.staticTexts["Replaced"].waitForExistence(timeout: 10))
    }

    /// The verses whose numbers are on the page, and where.
    @MainActor private func verseNumbers(in app: XCUIApplication) -> [Int: CGRect] {
        let probe = app.descendants(matching: .any)["lamp.reader.wordFrames"].firstMatch
        guard probe.exists, let value = probe.value as? String,
              let frames = try? JSONDecoder().decode([String: CGRect].self, from: Data(value.utf8)) else { return [:] }
        return Dictionary(uniqueKeysWithValues: frames.compactMap { key, frame in
            key.hasPrefix("verse.") ? Int(key.dropFirst(6)).map { ($0, frame) } : nil
        })
    }

    /// Opens a new note on a verse from its number in the passage.
    @MainActor private func addNote(on verse: Int, in app: XCUIApplication) throws -> XCUIElement {
        XCTAssertTrue(app.descendants(matching: .any)["lamp.reader.wordFrames"].firstMatch.waitForExistence(timeout: 60))
        for _ in 0..<40 where verseNumbers(in: app)[verse] == nil { RunLoop.current.run(until: Date().addingTimeInterval(0.25)) }
        let number = try XCTUnwrap(verseNumbers(in: app)[verse])
        app.coordinate(withNormalizedOffset: .zero).withOffset(CGVector(dx: number.midX, dy: number.midY)).tap()
        let add = app.descendants(matching: .any)["Add Note"].firstMatch
        XCTAssertTrue(add.waitForExistence(timeout: 10))
        add.tap()
        let page = app.webViews.firstMatch
        XCTAssertTrue(page.waitForExistence(timeout: 20))
        return page
    }

    /// A plan's reading of two chapters: a note added on a verse of the
    /// second is that chapter's, and stays open to be typed in while the
    /// passage is scrolled through both. On a phone the note takes the
    /// passage's room while it is typed in, so there is nothing to scroll.
    @MainActor func testANoteAddedInAReadingsSecondChapterStaysOpenAsThePassageScrolls() throws {
        let study = StudyReaderUI()
        let app = study.app
        let days = (1...366).map { #"{"day":\#($0),"readings":[{"sv":19117001,"ev":19118029}]}"# }
        app.launchEnvironment["LAMP_TEST_PLAN"] = #"""
            {"meta":{"schemaVersion":"1.0","id":"today","type":"plan","name":"Two psalms","duration":366},
             "days":[\#(days.joined(separator: ","))]}
            """#
        app.launchArguments += ["-notesPanelOrientation", "right", "-lamp-word-targets"]
        let isBeside = UIDevice.current.userInterfaceIdiom == .pad
        study.launch(sideBySide: isBeside)

        func verses() -> [Int: CGRect] { verseNumbers(in: app) }
        /// Scrolls the passage a verse at a time until one is on the page.
        func scroll(to verse: Int, line: UInt = #line) {
            for _ in 0..<30 where verses()[verse] == nil {
                let isBelow = (verses().keys.max() ?? 0) < verse
                let from = app.coordinate(withNormalizedOffset: CGVector(dx: 0.25, dy: isBelow ? 0.4 : 0.25))
                let to = app.coordinate(withNormalizedOffset: CGVector(dx: 0.25, dy: isBelow ? 0.25 : 0.4))
                from.press(forDuration: 0.05, thenDragTo: to, withVelocity: .slow, thenHoldForDuration: 0.1)
                RunLoop.current.run(until: Date().addingTimeInterval(0.6))
            }
            XCTAssertNotNil(verses()[verse], "Verse \(verse) didn't come: \(verses().keys.sorted())", line: line)
        }
        let page = app.webViews.firstMatch
        let heading = app.buttons.matching(NSPredicate(format: "label ENDSWITH ' 118:2'")).firstMatch
        func isOpen(_ step: String, line: UInt = #line) {
            keepScreenshot("two-chapters-" + step)
            XCTAssertTrue(page.exists && heading.exists, "The note closed: \(step)", line: line)
        }
        func says(_ words: String) -> XCUIElement {
            app.descendants(matching: .any).matching(NSPredicate(format: "label CONTAINS %@ OR value CONTAINS %@", words, words)).firstMatch
        }

        XCTAssertTrue(app.descendants(matching: .any)["lamp.reader.wordFrames"].firstMatch.waitForExistence(timeout: 60))
        for _ in 0..<40 where verses().isEmpty { RunLoop.current.run(until: Date().addingTimeInterval(0.25)) }
        scroll(to: 19_118_002)
        RunLoop.current.run(until: Date().addingTimeInterval(1))
        keepScreenshot("two-chapters-reading")
        if isBeside {
            XCTAssertGreaterThan(verses()[19_118_002]!.minY, verses()[19_117_001]?.minY ?? .infinity, "The page isn't at the first chapter")
        }
        _ = try addNote(on: 19_118_002, in: app)
        XCTAssertTrue(heading.waitForExistence(timeout: 10), "The note is another verse's")
        page.typeText("Love")
        isOpen("typed")

        if isBeside {
            scroll(to: 19_118_026)
            RunLoop.current.run(until: Date().addingTimeInterval(1))
            isOpen("below")
            page.typeText(" endures")
            scroll(to: 19_117_001)
            RunLoop.current.run(until: Date().addingTimeInterval(1))
            isOpen("above")
        } else {
            page.typeText(" endures")
        }
        page.typeText(" for ever")
        XCTAssertTrue(says("Love endures for ever").waitForExistence(timeout: 5), "The caret moved")

        // Closed, the panel follows the passage again, and the words are only
        // in the chapter they were written on.
        // A new phone's keyboard first offers a tip, over its bar.
        let tip = app.buttons["Continue"].firstMatch
        if tip.exists { tip.tap() }
        app.buttons["Dismiss keyboard"].firstMatch.tap()
        XCTAssertTrue(page.waitForNonExistence(timeout: 10))
        if !isBeside { scroll(to: 19_117_001) }
        XCTAssertTrue(says("Love endures for ever").waitForNonExistence(timeout: 15), "Psalm 117 has Psalm 118's note")
        keepScreenshot("two-chapters-first")
        scroll(to: 19_118_026)
        XCTAssertTrue(says("Love endures for ever").waitForExistence(timeout: 15), "The words weren't saved")
        keepScreenshot("two-chapters-second")
    }

    /// With a hardware keyboard the note's buttons are in the note, not at
    /// the foot of the screen over the passage; with the system's own they
    /// are on it. The words stay where they are, and the caret in them, as
    /// one gives way to the other.
    @MainActor func testANotesButtonsAreInItWithAHardwareKeyboard() throws {
        try XCTSkipUnless(UIDevice.current.userInterfaceIdiom == .pad, "An iPad's keyboard can be shown and hidden")
        // The next test has the keyboard back, whatever fails here.
        addTeardownBlock { @MainActor in
            let app = lampApplication()
            if app.state == .runningForeground, app.buttons["Keyboard"].firstMatch.exists { self.showKeyboard(in: app) }
        }
        for orientation in ["right", "bottom"] {
            let study = StudyReaderUI()
            let app = study.app
            app.launchArguments += ["-notesPanelOrientation", orientation, "-lamp-word-targets"]
            study.launch(sideBySide: true)
            let page = try addNote(on: 1_001_002, in: app)
            let bold = app.buttons["Bold"].firstMatch, hide = app.buttons["Hide keyboard"].firstMatch
            /// The buttons are under the words, in the note's own pane.
            func areInTheNote(_ step: String, line: UInt = #line) {
                let come = Date().addingTimeInterval(10)
                while bold.frame.minY < page.frame.maxY || bold.frame.minY > page.frame.maxY + 30, Date() < come {
                    RunLoop.current.run(until: Date().addingTimeInterval(0.2))
                }
                RunLoop.current.run(until: Date().addingTimeInterval(1))
                keepScreenshot("note-buttons-\(orientation)-\(step)")
                XCTAssertTrue((0...30).contains(bold.frame.minY - page.frame.maxY), "\(step): \(bold.frame) by \(page.frame)", line: line)
                XCTAssertGreaterThanOrEqual(bold.frame.minX, page.frame.minX, step, line: line)
                XCTAssertEqual(app.buttons.matching(identifier: "Bold").count, 1, step, line: line)
                XCTAssertTrue(bold.isHittable, step, line: line)
            }
            if hide.waitForExistence(timeout: 3), app.frame.contains(hide.frame) { hide.tap() }
            areInTheNote("opened")
            let place = page.frame
            XCTAssertGreaterThan(orientation == "right" ? place.minX : place.minY, 400, "The notes took the passage's room")
            page.typeText("one")
            bold.tap()
            page.typeText(" two")
            areInTheNote("typed")

            // Twice, since a keyboard shown again comes back to a place it left.
            for time in ["", "-again"] {
                showKeyboard(in: app)
                RunLoop.current.run(until: Date().addingTimeInterval(1.5))
                keepScreenshot("note-buttons-\(orientation)-keyboard\(time)")
                XCTAssertEqual(app.buttons.matching(identifier: "Bold").count, 1)
                XCTAssertTrue((0...80).contains(app.keyboards.firstMatch.frame.minY - bold.frame.maxY), "\(bold.frame) isn't on the keyboard")
                if orientation == "right" {
                    XCTAssertEqual(page.frame, place, "The words moved")
                } else {
                    XCTAssertLessThan(page.frame.minY, 200, "The passage kept its room")
                }
                hide.tap()
                areInTheNote("hidden" + time)
                XCTAssertEqual(page.frame, place, "The words moved")
            }
            page.typeText(" three")
            showKeyboard(in: app)
            let words = NSPredicate(format: "label CONTAINS 'one two three' OR value CONTAINS 'one two three'")
            app.buttons["Dismiss keyboard"].firstMatch.tap()
            XCTAssertTrue(page.waitForNonExistence(timeout: 10))
            XCTAssertTrue(app.descendants(matching: .any).matching(words).firstMatch.waitForExistence(timeout: 10), "The caret moved")
            app.terminate()
        }
    }

    /// Chat below the passage takes the passage's room while it is typed in,
    /// wherever a note's buttons were last.
    @MainActor func testChatTakesThePassagesRoomWhileItIsTypedIn() {
        let study = StudyReaderUI()
        let app = study.app
        app.launchArguments += ["-notesPanelOrientation", "bottom"]
        study.launch(ai: true)
        study.openMore()
        study.tap("Chat")
        let back = app.buttons["lamp.study.chatBack"].firstMatch
        let field = app.textFields.matching(NSPredicate(format: "placeholderValue BEGINSWITH 'Ask about'")).firstMatch
        XCTAssertTrue(back.waitForExistence(timeout: 10))
        XCTAssertTrue(field.waitForExistence(timeout: 10))
        XCTAssertGreaterThan(back.frame.minY, 250, "Chat isn't below the passage")
        field.tap()

        let end = Date().addingTimeInterval(8)
        while back.frame.minY > 200, Date() < end { RunLoop.current.run(until: Date().addingTimeInterval(0.2)) }
        RunLoop.current.run(until: Date().addingTimeInterval(1))
        keepScreenshot("chat-typing")
        XCTAssertLessThan(back.frame.minY, 200, "The passage kept its room")
        let keyboard = app.keyboards.firstMatch
        XCTAssertTrue(keyboard.exists)
        XCTAssertLessThan(field.frame.maxY, keyboard.frame.minY, "The keyboard is over Chat")
    }

    /// Brings an iPad's own keyboard back from the short bar it was hidden
    /// to. A simulator keeps it hidden for the next test otherwise.
    @MainActor private func showKeyboard(in app: XCUIApplication) {
        app.buttons["Keyboard"].firstMatch.tap()
        let show = app.buttons["Show Keyboard"].firstMatch
        XCTAssertTrue(show.waitForExistence(timeout: 5))
        show.tap()
        XCTAssertTrue(app.buttons["Hide keyboard"].firstMatch.wait(for: \.isHittable, toEqual: true, timeout: 10))
    }

    /// More is the reader's when the notes stand beside it.
    @MainActor func testNotesSyncTroubleShowsInTheSideBySideBar() throws {
        for (trouble, words) in [("conflict", "1 sync conflict"), ("unavailable", "Sync unavailable")] {
            let study = StudyReaderUI()
            let app = study.app
            app.launchArguments += ["-notesPanelOrientation", "right"]
            app.launchEnvironment["LAMP_TEST_NOTES_SYNC"] = trouble
            study.launch(sideBySide: true)
            let more = app.buttons["lamp.reader.options"].firstMatch
            XCTAssertTrue(more.wait(for: \.isHittable, toEqual: true, timeout: 45))
            guard app.frame.width > 700 else { throw XCTSkip("Panes stand side by side on iPad") }
            XCTAssertFalse(app.buttons["lamp.study.options"].exists)
            XCTAssertEqual(more.value as? String, words)
            more.tap()
            let row = app.descendants(matching: .any)["lamp.study.sync"].firstMatch
            XCTAssertTrue(row.waitForExistence(timeout: 5))
            XCTAssertTrue(row.label.hasSuffix(words), row.label)
            keepScreenshot("side-by-side-\(trouble)")
            app.terminate()
        }
    }

    /// A tap on the text puts the toolbars away, and scrolling back up brings
    /// them out again as it does after scrolling down.
    @MainActor func testScrollingUpBringsBackToolbarsATapHid() {
        let study = StudyReaderUI(), app = study.app
        app.launchArguments += ["-lamp-study-today", "-lamp-today-plans", "-notesPanelVisible", "NO",
                                "-library.showUpgradeNote", "NO"]
        study.launch()
        study.tap("lamp.bar.Read")
        XCTAssertTrue(readerTitle(containing: "Genesis 1", in: app).waitForExistence(timeout: 20))
        let more = app.buttons["lamp.reader.options"].firstMatch
        XCTAssertTrue(more.wait(for: \.isHittable, toEqual: true, timeout: 10))
        for _ in 0..<2 { app.swipeUp(velocity: .slow) }
        app.swipeDown(velocity: .slow)
        XCTAssertTrue(more.wait(for: \.isHittable, toEqual: true, timeout: 10))
        // In the margin, where there is no word to look up.
        let margin = app.coordinate(withNormalizedOffset: CGVector(dx: 0, dy: 0.5)).withOffset(CGVector(dx: 6, dy: 0))
        for _ in 0..<2 { app.swipeUp(velocity: .slow) }
        app.swipeDown(velocity: .slow)
        XCTAssertTrue(more.wait(for: \.isHittable, toEqual: true, timeout: 10))
        margin.tap()
        XCTAssertTrue(more.waitForNonExistence(timeout: 10), "The tap hid nothing")
        app.swipeDown(velocity: .slow)
        XCTAssertTrue(more.wait(for: \.isHittable, toEqual: true, timeout: 10), "Scrolling straight up left them hidden")
        margin.tap()
        XCTAssertTrue(more.waitForNonExistence(timeout: 10), "The second tap hid nothing")
        keepScreenshot("toolbars-tapped-away")
        app.swipeUp(velocity: .slow)
        XCTAssertFalse(more.exists, "Scrolling down brought them back")
        app.swipeDown(velocity: .slow)
        XCTAssertTrue(more.wait(for: \.isHittable, toEqual: true, timeout: 10), "Scrolling up left the toolbars hidden")
        keepScreenshot("toolbars-back")
    }

    @MainActor func testReadGoesBackToTheVerseItWasLeftAt() {
        let study = StudyReaderUI()
        let app = study.app
        app.launchArguments += ["-lamp-study-today", "-lamp-today-plans", "-lamp-word-targets", "-notesPanelVisible", "NO",
                                "-library.showUpgradeNote", "NO"]
        study.launch()
        func words() -> [String: CGRect] {
            let probe = app.descendants(matching: .any)["lamp.reader.wordFrames"].firstMatch
            guard probe.waitForExistence(timeout: 20), let value = probe.value as? String else { return [:] }
            return (try? JSONDecoder().decode([String: CGRect].self, from: Data(value.utf8))) ?? [:]
        }
        func settled() -> [String: CGRect] {
            var last: [String: CGRect] = [:]
            for _ in 0..<40 {
                RunLoop.current.run(until: Date().addingTimeInterval(0.25))
                let next = words()
                if !next.isEmpty && next == last { return next }
                last = next
            }
            return last
        }
        study.tap("lamp.bar.Read")
        let top = settled()
        // "Beginning" is in the first verse alone.
        XCTAssertNotNil(top["H7225"])
        keepScreenshot("read-first")
        for _ in 0..<2 { app.swipeUp(velocity: .slow) }
        let left = settled()
        XCTAssertNotEqual(Set(left.keys), Set(top.keys), "The chapter was not scrolled")
        keepScreenshot("read-left")
        app.swipeDown(velocity: .slow)
        let raised = settled()
        study.tap("lamp.header.back")
        study.tap("lamp.bar.Read")
        let back = settled()
        keepScreenshot("read-back")
        XCTAssertNil(raised["H7225"])
        XCTAssertNil(back["H7225"], "Read opened at the chapter's top")
        // The verse on top stands at the top again, so most of the page does.
        let further = Set(raised.keys).subtracting(top.keys)
        XCTAssertFalse(further.isEmpty)
        XCTAssertGreaterThan(further.intersection(back.keys).count * 2, further.count, "Read opened elsewhere in the chapter")
        XCTAssertFalse(app.buttons.matching(NSPredicate(format: "label BEGINSWITH 'Plan reading'")).firstMatch.exists)
    }

    /// A save made as the writing is left finishes only once the list, or
    /// Library, is back.
    @MainActor func testTheListAndContinueShowWhatLeavingAWritingSaved() {
        let study = StudyReaderUI()
        let app = study.app
        app.launchArguments += ["-lamp-study-today", "-lamp-hold-saves", "-lamp-continue-recent",
                                "-library.showUpgradeNote", "NO"]
        study.launch()
        study.tap("lamp.bar.Library")
        let card = app.buttons.matching(NSPredicate(format: "label CONTAINS 'In the garden'")).firstMatch
        XCTAssertTrue(card.waitForExistence(timeout: 15), "Continue has the writing")
        study.tap("lamp.library.writing")
        let row = app.buttons["lamp.writing.item"].firstMatch
        XCTAssertTrue(row.wait(for: \.isHittable, toEqual: true, timeout: 15))
        row.tap()
        let page = app.webViews.firstMatch
        XCTAssertTrue(page.descendants(matching: .any).matching(NSPredicate(format: "value CONTAINS 'garden in Eden'")).firstMatch
            .waitForExistence(timeout: 20))
        study.tap("Mode: Read")
        study.tap("Visual Edit")
        XCTAssertTrue(app.buttons["Mode: Visual Edit"].waitForExistence(timeout: 10))
        page.tap()
        XCTAssertTrue(app.keyboards.firstMatch.waitForExistence(timeout: 10))
        page.typeText("Tigris")
        study.tap("lamp.header.back")
        XCTAssertTrue(row.wait(for: \.isHittable, toEqual: true, timeout: 10))
        let typed = app.descendants(matching: .any).matching(NSPredicate(format: "label CONTAINS[c] 'Tigris'")).firstMatch
        XCTAssertFalse(typed.exists)
        study.tap("Let Saves Finish")
        XCTAssertTrue(typed.waitForExistence(timeout: 10), "The list still shows the text from before")
        // The list can be moving still, and take the tap.
        let hold = app.buttons["Hold Saves"].firstMatch
        for _ in 0..<3 where hold.exists {
            hold.tap()
            _ = hold.waitForNonExistence(timeout: 5)
        }
        XCTAssertTrue(app.buttons["Let Saves Finish"].firstMatch.waitForExistence(timeout: 5), "Saves are not held")

        // A title changed, and the writing left before it is saved.
        row.tap()
        study.tap("Mode: Read")
        study.tap("Edit Metadata")
        let title = app.textFields["Title"].firstMatch
        XCTAssertTrue(title.waitForExistence(timeout: 10))
        title.tap()
        title.typeText(" Orchard")
        study.tap("Save")
        app.buttons["lamp.header.back"].firstMatch.press(forDuration: 1)
        study.tap("Library")
        XCTAssertTrue(card.wait(for: \.isHittable, toEqual: true, timeout: 10))
        let retitled = app.buttons.matching(NSPredicate(format: "label CONTAINS 'Orchard'")).firstMatch
        XCTAssertFalse(retitled.exists)
        study.tap("Let Saves Finish")
        XCTAssertTrue(retitled.waitForExistence(timeout: 10), "Continue still shows the title from before")
    }

    /// The bar as tall as the largest text makes it, two figures to review
    /// in it: the page's end and the formatting tools stand clear.
    @MainActor func testWritingsBarKeepsClearOfThePageInTheLargestText() {
        let study = StudyReaderUI()
        let app = study.app
        app.launchArguments += ["-lamp-study-today", "-lamp-marked-writing", "-ReviewMarksDemo", "YES",
                                "-AgentRemoteDemo", "chat", "-library.showUpgradeNote", "NO",
                                "-UIPreferredContentSizeCategoryName", "UICTContentSizeCategoryAccessibilityXXXL"]
        study.launch()
        study.chooseLibraryPlace("writing", title: nil)
        let row = app.buttons["lamp.writing.item"].firstMatch
        XCTAssertTrue(row.wait(for: \.isHittable, toEqual: true, timeout: 15))
        row.tap()
        let review = app.buttons["24 to Review"].firstMatch
        XCTAssertTrue(review.waitForExistence(timeout: 25))
        let ask = app.buttons["Ask the Assistant"].firstMatch
        let page = app.webViews.firstMatch
        let end = page.descendants(matching: .any).matching(NSPredicate(format: "value CONTAINS 'number 24'")).firstMatch
        func checkBar(_ mode: String) {
            let menu = app.buttons["Mode: \(mode)"].firstMatch
            XCTAssertTrue(menu.waitForExistence(timeout: 10))
            XCTAssertTrue(review.exists, "\(mode) keeps the count")
            let files = app.buttons["Files"].firstMatch
            let row = [ask, review, files, menu].map(\.frame)
            for (left, right) in zip(row, row.dropFirst()) { XCTAssertLessThanOrEqual(left.maxX, right.minX, mode) }
            XCTAssertLessThanOrEqual(row.last?.maxX ?? .infinity, app.frame.maxX, mode)
            for frame in row { XCTAssertGreaterThanOrEqual(frame.width, 44, mode) }
        }
        func checkEnd(_ mode: String) {
            for _ in 0..<14 { app.swipeUp(velocity: .fast) }
            XCTAssertTrue(end.waitForExistence(timeout: 5))
            XCTAssertLessThanOrEqual(end.frame.maxY, review.frame.minY, "\(mode) ends behind the bar")
            keepScreenshot("writing-end-\(mode)")
        }
        checkBar("Read")
        checkEnd("Read")
        study.tap("Mode: Read")
        study.tap("Visual Edit")
        checkBar("Visual Edit")
        checkEnd("Visual Edit")
        page.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.4)).tap()
        let bold = app.buttons["Bold"].firstMatch
        XCTAssertTrue(bold.waitForExistence(timeout: 10))
        let keyboard = app.keyboards.firstMatch
        let floor = keyboard.waitForExistence(timeout: 5) ? min(keyboard.frame.minY, review.exists ? review.frame.minY : .infinity) : review.frame.minY
        XCTAssertLessThanOrEqual(bold.frame.maxY, floor + 1, "The formatting tools stand behind the bar")
        keepScreenshot("writing-tools")
        app.terminate()
    }

    @MainActor func testRefinementsNativeBar() {
        let study = StudyReaderUI()
        let app = study.app
        app.launchArguments += ["-lamp-study-today", "-lamp-today-plans", "-lamp-continue-fixture",
                                "-library.showUpgradeNote", "NO"]
        study.launch()
        let today = app.staticTexts["The Bible Companion"].firstMatch
        XCTAssertTrue(today.wait(for: \.isHittable, toEqual: true, timeout: 45))
        XCTAssertFalse(app.staticTexts["Continue"].exists)
        XCTAssertFalse(app.buttons["lamp.continue.books"].exists)
        assertBar(app, selected: "Today")
        keepScreenshot("refine-3-today")
        study.tap("lamp.bar.Library")
        let title = app.staticTexts["lamp.header.title"].firstMatch
        XCTAssertTrue(title.wait(for: \.label, toEqual: "Library", timeout: 10))
        XCTAssertFalse(app.buttons["lamp.header.back"].exists)
        XCTAssertTrue(app.staticTexts["Continue"].waitForExistence(timeout: 10))
        XCTAssertTrue(app.buttons["lamp.continue.reading"].firstMatch.waitForExistence(timeout: 10))
        XCTAssertTrue(app.buttons["lamp.continue.books"].firstMatch.exists)
        for row in ["today", "reader", "search"] {
            XCTAssertFalse(app.buttons["lamp.library.\(row)"].exists, "The bar already has \(row)")
        }
        assertBar(app, selected: "Library")
        keepScreenshot("library-top")
        let modules = app.buttons["lamp.library.modules"].firstMatch
        modules.tap()
        XCTAssertTrue(title.wait(for: \.label, toEqual: "Modules", timeout: 10))
        XCTAssertFalse(app.buttons["lamp.bar.Library"].exists)
        study.tap("lamp.header.back")
        XCTAssertTrue(modules.wait(for: \.isHittable, toEqual: true, timeout: 10))
        assertBar(app, selected: "Library")
        keepBarCrop(app, after: "Library")
        study.tap("lamp.bar.Settings")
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
        XCTAssertTrue(today.wait(for: \.isHittable, toEqual: true, timeout: 10))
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
                XCTAssertTrue(title.wait(for: \.label, toEqual: "Library", timeout: 10))
                assertBar(app, selected: "Library")
                study.tap("lamp.bar.Today")
            } else {
                study.tap("lamp.header.back")
            }
            XCTAssertTrue(today.wait(for: \.isHittable, toEqual: true, timeout: 10))
            assertBar(app, selected: "Today")
            keepBarCrop(app, after: action)
        }
    }

    @MainActor func testLibrarysTitleScrollsAwayAndItsPlaceIsHeld() {
        let isPad = UIDevice.current.userInterfaceIdiom == .pad
        let study = StudyReaderUI()
        let app = study.app
        app.launchArguments += ["-lamp-study-today", "-lamp-today-plans", "-lamp-continue-fixture", "-library.showUpgradeNote", "NO",
                                "-UIPreferredContentSizeCategoryName", isPad ? "UICTContentSizeCategoryAccessibilityXXXL"
                                    : "UICTContentSizeCategoryAccessibilityL"]
        study.launch()
        study.tap("lamp.bar.Library")
        let title = app.staticTexts["lamp.header.title"].firstMatch
        XCTAssertTrue(title.wait(for: \.label, toEqual: "Library", timeout: 10))
        let add = app.buttons["lamp.library.add"].firstMatch
        XCTAssertTrue(add.isHittable)
        keepScreenshot("library-large-top")
        let place = app.buttons["lamp.library.quizzes"].firstMatch
        for _ in 0..<3 { app.swipeUp(velocity: .slow) }
        XCTAssertFalse(title.exists && title.isHittable)
        XCTAssertFalse(add.exists && add.isHittable)
        let held = place.frame.midY
        keepScreenshot("library-large-scrolled")
        study.tap("lamp.bar.Today")
        XCTAssertTrue(place.waitForNonExistence(timeout: 10), "The unselected tab is mounted")
        study.tap("lamp.bar.Library")
        XCTAssertTrue(place.waitForExistence(timeout: 10))
        XCTAssertEqual(place.frame.midY, held, accuracy: 8, "Tab switch lost Library's scroll")
        app.buttons["lamp.library.modules"].firstMatch.tap()
        XCTAssertTrue(title.wait(for: \.label, toEqual: "Modules", timeout: 10))
        study.tap("lamp.header.back")
        XCTAssertTrue(place.waitForExistence(timeout: 10))
        XCTAssertEqual(place.frame.midY, held, accuracy: 8, "Back lost Library's scroll")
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

    /// One reader gives way to another at the same depth, here at a first
    /// verse, which could be taken for a reader that has no place yet.
    @MainActor func testAVerseLinkReplacesTheReaderThatIsOpen() {
        let study = StudyReaderUI(), app = study.app
        app.launchArguments += ["-lamp-study-today", "-lamp-word-targets", "-notesPanelVisible", "NO"]
        study.launch()
        /// Nicodemus is named near the top of John 3 and nowhere else here.
        func showsNicodemus() -> Bool? {
            let probe = app.descendants(matching: .any)["lamp.reader.wordFrames"].firstMatch
            guard probe.exists, let value = probe.value as? String,
                  let words = try? JSONDecoder().decode([String: CGRect].self, from: Data(value.utf8)), !words.isEmpty else { return nil }
            return words["G3530"] != nil
        }
        // Another book, another chapter of the book, another verse of the chapter.
        for (verse, chapter, top) in [(43_003_016, "John 3", false), (1_001_001, "Genesis 1", false), (43_003_001, "John 3", true),
                                      (43_004_001, "John 4", false), (43_003_036, "John 3", false), (43_003_001, "John 3", true)] {
            study.openFromAnotherApp("lampbible://verse/\(verse)")
            XCTAssertTrue(readerTitle(containing: chapter, in: app).waitForExistence(timeout: 15), "\(verse)")
            for _ in 0..<40 where showsNicodemus() != top { RunLoop.current.run(until: Date().addingTimeInterval(0.25)) }
            XCTAssertEqual(showsNicodemus(), top, "\(verse) is not the verse on screen")
            keepScreenshot("verse-\(verse)")
        }
    }

    /// A verse from outside, as from the Today widget, takes the sheets over
    /// the page with it.
    @MainActor func testAVerseLinkOpensOverTheBookPicker() {
        let study = StudyReaderUI(), app = study.app
        app.launchArguments += ["-lamp-study-today", "-notesPanelVisible", "NO", "-library.showUpgradeNote", "NO"]
        study.launch()
        study.openFromAnotherApp("lampbible://verse/43003016")
        let john = readerTitle(containing: "John 3", in: app)
        XCTAssertTrue(john.wait(for: \.isHittable, toEqual: true, timeout: 20))
        john.tap()
        let luke = app.descendants(matching: .any).matching(NSPredicate(format: "label BEGINSWITH 'Luke'")).firstMatch
        XCTAssertTrue(luke.waitForExistence(timeout: 15), "The book picker didn’t open")
        keepScreenshot("book-picker")
        study.openFromAnotherApp("lampbible://verse/1001001")
        XCTAssertTrue(
            readerTitle(containing: "Genesis 1", in: app).wait(for: \.isHittable, toEqual: true, timeout: 15), "The link did nothing"
        )
        XCTAssertFalse(luke.exists, "The picker is still up")
        keepScreenshot("reader-over-picker")
    }

    /// A verse from outside stays behind a plan being made, and says so.
    @MainActor func testALinkBehindAPlanBeingMadeSaysThatItWaits() {
        let app = assertLibraryPush("plans"), notice = app.alerts["Not Opened Yet"]
        app.buttons["New Plan"].firstMatch.tap()
        let empty = app.descendants(matching: .any).matching(NSPredicate(format: "placeholderValue == 'Matthew–John'")).firstMatch
        XCTAssertTrue(empty.waitForExistence(timeout: 10))
        empty.tap()
        empty.typeText("Mark")
        let typed = app.descendants(matching: .any).matching(NSPredicate(format: "value == 'Mark'")).firstMatch
        XCTAssertTrue(typed.waitForExistence(timeout: 5))
        for (answer, days) in [("OK", "31"), ("Don’t Open", "32")] {
            StudyReaderUI().openFromAnotherApp("lampbible://verse/1001001")
            XCTAssertTrue(notice.waitForExistence(timeout: 15), "The link waits, and nothing says so")
            XCTAssertTrue(notice.staticTexts["It opens when you save or close what’s in front."].exists)
            keepScreenshot("not-opened-yet")
            notice.buttons[answer].tap()
            XCTAssertTrue(notice.waitForNonExistence(timeout: 10))
            XCTAssertFalse(notice.waitForExistence(timeout: 2), "It says so again")
            XCTAssertTrue(typed.exists, "The form was closed")
            app.buttons["Increment"].firstMatch.tap()
            let length = app.textFields.matching(NSPredicate(format: "value == %@", days)).firstMatch
            XCTAssertTrue(length.waitForExistence(timeout: 5), "A tap after \(answer) did nothing")
        }
        typed.tap()
        typed.typeText(String(repeating: XCUIKeyboardKey.delete.rawValue, count: 4))
        XCTAssertFalse(readerTitle(containing: "Genesis 1", in: app).waitForExistence(timeout: 3), "It opened after all")
        XCTAssertTrue(app.navigationBars["New Plan"].exists)
    }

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
        XCTAssertFalse(app.buttons["lamp.dictionary.browse"].exists, "Back already leads to the list")
        let back = app.buttons["lamp.header.back"].firstMatch
        XCTAssertEqual(back.label, "Back to Dictionaries & Lexicons")
        back.tap()
        XCTAssertTrue(row.wait(for: \.isHittable, toEqual: true, timeout: 10), "Back must return to the list")
        XCTAssertEqual(back.label, "Back to Library")
        back.tap()
        XCTAssertTrue(app.buttons["lamp.library.dictionaries"].wait(for: \.isHittable, toEqual: true, timeout: 10))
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
        XCTAssertFalse(app.buttons["lamp.dictionary.browse"].exists, "Back already leads to the list")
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
        app.buttons["lamp.bar.Library"].tap()
        let row = app.buttons["lamp.library.\(place)"].firstMatch
        XCTAssertTrue(row.waitForExistence(timeout: 10))
        for _ in 0..<5 where !row.isHittable {
            app.scrollViews.firstMatch.swipeUp(velocity: .slow)
        }
        row.tap()
        XCTAssertTrue(app.buttons["lamp.bar.Library"].waitForNonExistence(timeout: 10))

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

    /// `XCUIApplication.open` would launch the app again.
    func openFromAnotherApp(_ link: String) {
        XCUIDevice.shared.system.open(URL(string: link)!)
        let prompt = XCUIApplication(bundleIdentifier: "com.apple.springboard").buttons["Open"]
        if prompt.waitForExistence(timeout: 5) { prompt.tap() }
    }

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

    func scrollDownArticle() {
        let end = "She returned to the disciples with the news."
        XCTAssertNil(hittableText(end, timeout: 0))
        for _ in 0..<4 where hittableText(end, timeout: 0) == nil {
            dragArticleVertically(from: 0.85, to: 0.25)
        }
        XCTAssertNotNil(hittableText(end, timeout: 5), "Vertical scrolling must keep the second article")
    }

    /// `laterEnding` ends the second article once Lamp has been left and
    /// come back to.
    func openMary(laterEnding: String? = nil) {
        app.launchArguments += ["-lamp-study-today", "-lamp-study-ui-test", "-library.showUpgradeNote", "NO",
                                "-dictionaries.scope", "places", "-AppleLanguages", "(en)"]
        // Enough to scroll on an iPad too.
        let more = UIDevice.current.userInterfaceIdiom != .pad ? "" : (1...24).map { number in
            #"{"type":"paragraph","content":{"text":"She remembered what he had said to them on the way from Galilee. (\#(number))"}},"#
        }.joined(separator: "\n")
        let dictionary = #"""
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
                    \#(more)
                    {"type":"paragraph","content":{"text":"She returned to the disciples with the news."}}]},
                {"key":"mary3","lemma":"Mary","blocks":[{"type":"paragraph","content":{"text":"Mary of Bethany was the sister of Martha and Lazarus."}}]},
                {"key":"mary4","lemma":"Mary","blocks":[{"type":"paragraph","content":{"text":"Mary was the mother of John Mark."}}]},
                {"key":"mary5","lemma":"Mary","blocks":[{"type":"paragraph","content":{"text":"Mary was the mother of James and Joses."}}]},
                {"key":"mary6","lemma":"Mary","blocks":[{"type":"paragraph","content":{"text":"Paul greeted Mary in his letter to the Romans."}}]}]}
            """#
        app.launchEnvironment["LAMP_TEST_DICTIONARY"] = dictionary
        if let laterEnding {
            app.launchEnvironment["LAMP_TEST_DICTIONARY_LATER"] = dictionary
                .replacingOccurrences(of: "She returned to the disciples with the news.", with: laterEnding)
        }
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
        // Listed before what the bundled dictionaries have.
        app.launchEnvironment["LAMP_TEST_DICTIONARY"] = #"""
            {"meta":{"schemaVersion":"3.1","id":"places","type":"dictionary","name":"\#(name)",
                     "keyType":"headword","language":"english","seriesAbbrev":"BN"},
             "entries":[
                {"key":"john1","lemma":"A John","blocks":[{"type":"paragraph","content":{"text":"John baptized in the Jordan."}}]},
                {"key":"john2","lemma":"A John","blocks":[{"type":"paragraph","content":{"text":"John and James were sons of Zebedee."}}]}]}
            """#
        app.launchEnvironment["LAMP_TEST_PEOPLE"] = #"""
            {"meta":{"schemaVersion":"3.1","id":"people","type":"dictionary","name":"People","seriesAbbrev":"Ppl",
                     "keyType":"headword","language":"english"},
             "entries":[{"key":"john","lemma":"A John","blocks":[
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

    func chooseLibraryPlace(_ place: String, title: String?) {
        let library = app.buttons["lamp.bar.Library"].firstMatch
        if app.buttons["lamp.header.back"].firstMatch.exists {
            openLibraryFromBack()
        } else {
            XCTAssertTrue(library.waitForExistence(timeout: 45))
            library.tap()
        }
        XCTAssertTrue(app.staticTexts["lamp.header.title"].firstMatch.wait(for: \.label, toEqual: "Library", timeout: 10))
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

    func launch(fromBook: Bool = false, ai: Bool = false, list: Bool = false, sideBySide: Bool = false) {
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
        if !list && !sideBySide && !app.launchArguments.contains("-lamp-study-today") { XCTAssertTrue(pinned.wait(for: \.label, toEqual: "ἀγάπη", timeout: 45)) }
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

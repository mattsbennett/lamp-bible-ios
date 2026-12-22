import XCTest
import UIKit
import LampCore
import LampModuleKit
@testable import Lamp_Bible

@MainActor
final class AppNavigatorTests: XCTestCase {
    func testOnlyAnUnknownInstallationNeedsCheckingAtTheTap() throws {
        let app = try XCTUnwrap(externalBibleApps.first { $0.application != nil })
        var probes: [ExternalBibleApp] = []
        func atTap(_ installed: Set<ExternalBibleApp>?, name: String?, available: Bool) -> ExternalBibleApp? {
            ReadingsView.appAtTap(named: name, installed: installed) {
                probes.append($0)
                return available
            }
        }
        XCTAssertEqual(atTap(nil, name: app.name, available: true), app)
        XCTAssertNil(atTap(nil, name: app.name, available: false))
        XCTAssertNil(atTap(nil, name: nil, available: true))
        XCTAssertNil(atTap(nil, name: "None", available: true))
        XCTAssertNil(atTap([], name: app.name, available: true))
        XCTAssertEqual(atTap([app], name: app.name, available: false), app)
        XCTAssertEqual(probes, [app, app])
    }

    func testForegroundScanKeepsTheLastDisplayButRechecksAtTap() throws {
        let app = try XCTUnwrap(externalBibleApps.first { $0.application != nil })
        var apps = BibleAppScan()
        apps.begin()
        XCTAssertTrue(apps.uninstalled.isEmpty)
        apps.finish([app])
        XCTAssertEqual(apps.confirmed, [app])
        apps.begin()
        XCTAssertEqual(apps.displayed, [app])
        XCTAssertFalse(apps.uninstalled.contains(app))
        XCTAssertNil(ReadingsView.appAtTap(named: app.name, installed: apps.confirmed) { _ in false })
        apps.finish([])
        XCTAssertTrue(apps.uninstalled.contains(app))
        XCTAssertEqual(apps.displayed, [])
    }

    func testProviderSwitchWaitsForTheCurrentSettings() {
        let settings = SyncSettings(backend: .webdav, webdavURL: "https://fixture.invalid", webdavUsername: "first")
        let displayed = SettingsView.Provider(settings)
        XCTAssertFalse(displayed.canSwitch(loaded: nil, pending: nil))
        XCTAssertTrue(displayed.canSwitch(loaded: displayed, pending: nil))
        XCTAssertFalse(displayed.canSwitch(loaded: displayed, pending: .icloudDrive))
        var changed = settings
        changed.webdavUsername = "second"
        XCTAssertFalse(SettingsView.Provider(changed).canSwitch(loaded: displayed, pending: nil))
        changed = settings
        changed.backend = .none
        XCTAssertFalse(SettingsView.Provider(changed).canSwitch(loaded: displayed, pending: nil))
    }

    private final class SnapshotWindow: UIWindow {
        let picture = UIView()
        override func resizableSnapshotView(from rect: CGRect, afterScreenUpdates: Bool,
                                            withCapInsets: UIEdgeInsets) -> UIView? { picture }
    }

    func testTabMountExpiresAndCancelsOnLeavingTheScene() async throws {
        let window = SnapshotWindow(frame: CGRect(x: 0, y: 0, width: 400, height: 800))
        let bar = UIView(frame: CGRect(x: 0, y: 720, width: 400, height: 80))
        window.addSubview(bar)
        var waits = 0
        let mount = TabMount { waits += 1 }
        mount.bar = bar
        defer { mount.cancel() }
        let navigator = AppNavigator()
        mount.select(.settings, in: navigator)
        XCTAssertTrue(window.picture.superview === window)
        let expiry = try XCTUnwrap(mount.expiry)
        await expiry.value
        XCTAssertEqual(waits, 1)
        XCTAssertNil(window.picture.superview)

        mount.select(.today, in: navigator)
        let cancelled = try XCTUnwrap(mount.expiry)
        var pending: AppNavigator.Tab? = .settings
        mount.sceneChanged(.active, pending: &pending)
        XCTAssertTrue(window.picture.superview === window)
        XCTAssertEqual(pending, .settings)
        mount.sceneChanged(.inactive, pending: &pending)
        XCTAssertNil(pending)
        XCTAssertNil(window.picture.superview)
        XCTAssertTrue(cancelled.isCancelled)
        mount.schedule { XCTFail("A background scene must not switch tabs") }
        mount.sceneChanged(.background, pending: &pending)
        mount.refresh()
    }

    @available(iOS 26, *)
    func testTabMountReleasesThePictureOnRefreshOrBarRemoval() {
        let window = SnapshotWindow(frame: CGRect(x: 0, y: 0, width: 400, height: 800))
        let controls = PlanBarControls()
        controls.frame = CGRect(x: 0, y: 720, width: 400, height: 80)
        window.addSubview(controls)
        let mount = TabMount()
        controls.attach(to: mount)
        defer { mount.cancel() }
        let navigator = AppNavigator()
        mount.select(.today, in: navigator)
        XCTAssertNil(window.picture.superview)
        mount.select(.settings, in: navigator)
        XCTAssertTrue(window.picture.superview === window)
        mount.didMount(.today)
        mount.refresh()
        XCTAssertTrue(window.picture.superview === window)
        mount.didMount(.settings)
        XCTAssertTrue(window.picture.superview === window)
        mount.refresh()
        XCTAssertNil(window.picture.superview)
        mount.select(.today, in: navigator)
        XCTAssertTrue(window.picture.superview === window)
        controls.removeFromSuperview()
        XCTAssertNil(window.picture.superview)
    }

    @available(iOS 26, *)
    func testBarCentersAndMirrorsAllFiveSlots() throws {
        let controls = PlanBarControls()
        for width: CGFloat in [320, 402, 834, 1366] {
            controls.frame = CGRect(x: 0, y: 0, width: width, height: controls.fittingHeight(width))
            for direction in [UISemanticContentAttribute.forceLeftToRight, .forceRightToLeft] {
                controls.semanticContentAttribute = direction
                controls.setNeedsLayout()
                controls.layoutIfNeeded()
                let buttons = try XCTUnwrap(controls.accessibilityElements as? [UIButton])
                XCTAssertEqual(buttons.count, 5)
                XCTAssertEqual(controls.bar.frame.midX, width / 2, accuracy: 0.5)
                XCTAssertEqual(controls.bar.frame.width, min(440, width))
                if width > controls.bar.frame.width {
                    for x in [CGFloat(1), width - 1] {
                        XCTAssertNil(controls.hitTest(CGPoint(x: x, y: controls.bounds.midY), with: nil))
                    }
                }
                let physical = buttons.sorted { $0.center.x < $1.center.x }
                let expected = PlanBarItem.allCases.map(\.identifier)
                XCTAssertEqual(physical.compactMap(\.accessibilityIdentifier),
                               direction == .forceRightToLeft ? Array(expected.reversed()) : expected)
                for button in buttons {
                    XCTAssertTrue(controls.bar.frame.contains(button.center))
                    XCTAssertTrue(controls.hitTest(button.center, with: nil) === button)
                }
            }
        }
    }

    func testPlanBarActionsNeverBecomeTabs() {
        XCTAssertEqual(PlanBarItem.allCases.map(\.tab), [.today, nil, nil, nil, .settings])
        XCTAssertEqual(PlanBarItem.allCases.map(\.identifier),
                       ["lamp.bar.Today", "lamp.bar.Read", "lamp.bar.Library", "lamp.bar.Search", "lamp.bar.Settings"])
        for tab in [PlanBarItem.today, .settings] {
            let nav = AppNavigator()
            tab.perform(in: nav)
            PlanBarItem.library.perform(in: nav)
            XCTAssertTrue(nav.showingLibrary)
            XCTAssertEqual(nav.selectedTab, tab.tab)
            nav.libraryDidDismiss()
            PlanBarItem.read.perform(in: nav)
            XCTAssertEqual(nav.currentPlace, .reader)
            XCTAssertEqual(nav.selectedTab, tab.tab)
            nav.pop()
            PlanBarItem.search.perform(in: nav)
            XCTAssertEqual(nav.currentPlace, .search)
            XCTAssertEqual(nav.selectedTab, tab.tab)
        }
    }

    @available(iOS 26, *)
    func testNativeBarActivatesEachButtonWithoutSelectingAnAction() throws {
        let controls = PlanBarControls()
        controls.frame = CGRect(x: 0, y: 0, width: 402, height: controls.fittingHeight(402))
        controls.layoutIfNeeded()
        let buttons = try XCTUnwrap(controls.accessibilityElements as? [UIButton])
        XCTAssertEqual(buttons.count, 5)
        XCTAssertTrue(controls.bar.accessibilityElementsHidden)
        let viewer = try XCTUnwrap(controls.interactions.compactMap { $0 as? UILargeContentViewerInteraction }.first)
        let delegate = try XCTUnwrap(viewer.delegate)
        var fired: [PlanBarItem] = []
        controls.activate = { fired.append($0) }
        delegate.largeContentViewerInteraction?(viewer, didEndOn: nil, at: .zero)
        delegate.largeContentViewerInteraction?(viewer, didEndOn: UIButton(), at: .zero)
        XCTAssertTrue(fired.isEmpty)
        for tab in [PlanBarItem.today, .settings] {
            controls.select(try XCTUnwrap(tab.tab))
            for (item, button) in zip(PlanBarItem.allCases, buttons) {
                XCTAssertEqual(button.accessibilityIdentifier, item.identifier)
                XCTAssertEqual(button.accessibilityLabel, item.title)
                XCTAssertTrue(button.showsLargeContentViewer)
                XCTAssertEqual(button.largeContentTitle, item.title)
                XCTAssertNotNil(button.largeContentImage)
                XCTAssertTrue(button.scalesLargeContentImage)
                XCTAssertEqual(button.accessibilityUserInputLabels, [item.title])
                XCTAssertTrue(button.isAccessibilityElement)
                XCTAssertTrue(button.accessibilityTraits.contains(.button))
                XCTAssertGreaterThanOrEqual(button.frame.height, 44)
                if item.tab == nil {
                    XCTAssertTrue(controls.hitTest(button.center, with: nil) === button)
                }
                fired.removeAll()
                XCTAssertTrue(button.accessibilityActivate())
                button.sendActions(for: .primaryActionTriggered)
                XCTAssertEqual(fired, [item, item])
                fired.removeAll()
                let target = delegate.largeContentViewerInteraction?(viewer, itemAt: button.center)
                XCTAssertTrue(target === button)
                delegate.largeContentViewerInteraction?(viewer, didEndOn: target, at: button.center)
                XCTAssertEqual(fired, [item])
                let selected = item.tab == nil ? tab : item
                XCTAssertEqual(controls.bar.selectedItem?.tag, selected.rawValue)
                XCTAssertEqual(buttons.filter { $0.accessibilityTraits.contains(.selected) }.map(\.accessibilityLabel),
                               [selected.title])
                controls.select(try XCTUnwrap(tab.tab))
            }
        }
    }

    func testReselectingATabPopsToItsRoot() {
        let nav = AppNavigator()
        let settings = nav.stack(for: .settings)
        nav.select(.settings)
        settings.wrappedValue.append(.settingsPage(.translations))
        nav.select(.settings)
        XCTAssertTrue(settings.wrappedValue.isEmpty, "Reselecting Settings should clear its page")

        settings.wrappedValue.append(.settingsPage(.modules))
        nav.open(.search)
        nav.select(.settings)
        XCTAssertTrue(settings.wrappedValue.isEmpty)

        settings.wrappedValue.append(.settingsPage(.translations))
        nav.select(.today)
        nav.open(.passage(.init()))
        nav.select(.today)
        XCTAssertTrue(nav.stack(for: .today).wrappedValue.isEmpty)
        XCTAssertEqual(settings.wrappedValue, [.settingsPage(.translations)])
    }

    func testSettingsModuleSelectionEndsWhenItsPageIsLeft() {
        let nav = AppNavigator()
        let settings = nav.stack(for: .settings)
        nav.select(.settings)
        settings.wrappedValue = [.settingsPage(.modules)]

        func selectModules() {
            XCTAssertTrue(nav.planBarVisible)
            nav.beginSettingsModuleSelection(UUID())
            XCTAssertFalse(nav.planBarVisible)
        }
        func checkReturn() {
            XCTAssertNil(nav.settingsModuleSelectionID)
            XCTAssertTrue(nav.planBarVisible)
        }

        let first = UUID()
        nav.beginSettingsModuleSelection(first)
        XCTAssertFalse(nav.planBarVisible)
        nav.endSettingsModuleSelection(first)
        checkReturn()

        selectModules()
        settings.wrappedValue.removeLast() // Back and the completed edge swipe
        nav.beginSettingsModuleSelection(UUID()) // Late Select from a dismissed menu
        checkReturn()

        settings.wrappedValue = [.settingsPage(.modules)]
        selectModules()
        nav.endSettingsModuleSelection(first)
        XCTAssertFalse(nav.planBarVisible, "A late completion belongs to the earlier selection")
        nav.open(.passage(.init()))
        XCTAssertFalse(nav.planBarVisible, "The reader still owns the bottom edge")
        nav.pop()
        checkReturn()

        selectModules()
        nav.present(.importedDecks)
        nav.pop()
        checkReturn()

        selectModules()
        nav.openCover(.deck(.init(deck: .starter(), origin: .imported, modifiedAt: nil)))
        nav.visibleCover = nil
        checkReturn()

        selectModules()
        nav.libraryTapped()
        nav.libraryDidAppear()
        nav.showingLibrary = false
        nav.libraryDidDismiss()
        checkReturn()

        selectModules()
        nav.select(.today)
        checkReturn()
        nav.select(.settings)
        XCTAssertEqual(settings.wrappedValue, [.settingsPage(.modules)])
        checkReturn()
    }

    func testLibraryModulesReusesSettingsModuleManager() {
        let nav = AppNavigator()
        nav.select(.settings)
        let settings = nav.stack(for: .settings)
        settings.wrappedValue.append(.settingsPage(.modules))
        nav.libraryTapped()
        nav.libraryDidAppear()
        PhoneLibraryPlaces.open(.modules, in: nav)
        XCTAssertFalse(nav.showingLibrary)
        XCTAssertEqual(settings.wrappedValue, [.settingsPage(.modules)], "Only one Module Manager")
        nav.libraryDidDismiss()

        nav.open(.modules(.importModule))
        XCTAssertEqual(nav.path, [.modules(.importModule)])
        nav.select(.today)
        PhoneLibraryPlaces.open(.modules, in: nav)
        XCTAssertEqual(nav.path, [.modules(nil)])
    }

    func testBackReturnsToTheSelectedTabAndItsSettingsPage() {
        let nav = AppNavigator()
        let settings = nav.stack(for: .settings)
        let today = nav.stack(for: .today)
        XCTAssertEqual(nav.selectedTab, .today)
        nav.select(.settings)
        settings.wrappedValue.append(.settingsPage(.translations))
        nav.select(.today)
        XCTAssertTrue(today.wrappedValue.isEmpty)
        nav.select(.settings)
        XCTAssertNil(nav.currentPlace)
        for screen in [AppNavigator.Screen.passage(.init()), .search] {
            nav.open(screen)
            XCTAssertTrue(today.wrappedValue.isEmpty)
            XCTAssertEqual(settings.wrappedValue, [.settingsPage(.translations), screen])
            XCTAssertEqual(nav.backList.map(\.displayName), ["Settings"])
            nav.pop(to: .settings)
            XCTAssertEqual(nav.selectedTab, .settings)
            XCTAssertEqual(settings.wrappedValue, [.settingsPage(.translations)])
        }
        settings.wrappedValue.removeLast()
        XCTAssertTrue(settings.wrappedValue.isEmpty)
        nav.open(.passage(.init()))
        nav.open(.search)
        PhoneLibraryPlaces.open(.today, in: nav)
        XCTAssertEqual(nav.selectedTab, .today)
        XCTAssertTrue(nav.path.isEmpty)
    }

    func testContinueRefreshesWhenTodayReturnsOrLibraryAppears() {
        var revision = 0
        ContinueRefresh.todayVisibilityChanged(false).update(&revision)
        XCTAssertEqual(revision, 0)
        ContinueRefresh.libraryAppeared.update(&revision)
        XCTAssertEqual(revision, 1)
        ContinueRefresh.todayVisibilityChanged(true).update(&revision)
        XCTAssertEqual(revision, 2)
    }

    /// Two windows, each with a writing open in its own way.
    func testAWipeClosesTheWritingsInEveryWindow() {
        let linked = LinkedWriting(devotional: Devotional(meta: .init(id: "a", title: "Dawn")), moduleId: "test")
        let first = AppNavigator(), second = AppNavigator()
        first.open(.writing(.init(linked: linked)))
        second.open(.settingsPage(.modules))
        var closed = 0
        second.present(.writing(linked)) { closed += 1 }
        XCTAssertNotNil(second.presented)
        let settings = second.path
        NotificationCenter.default.post(name: .personalDataWiped, object: nil)
        XCTAssertFalse(first.path.contains { if case .writing = $0 { true } else { false } })
        XCTAssertNil(second.presented)
        XCTAssertEqual(closed, 1)
        XCTAssertEqual(second.path, settings, "Settings, where it was asked for")
    }

    func testContinueKeepsTheCurrentWritingOnlyForTheSameExactID() {
        func writing(_ id: String) -> AppNavigator.Screen {
            let piece = Devotional(meta: .init(id: id, title: "Writing", created: 1, lastModified: 1))
            return .writing(.init(linked: LinkedWriting(devotional: piece, moduleId: "test")))
        }

        let nav = AppNavigator()
        let original = writing("é")
        nav.open(original)
        nav.libraryTapped()
        nav.libraryDidAppear()
        nav.open(writing("é"))
        XCTAssertFalse(nav.showingLibrary)
        XCTAssertEqual(nav.path, [original])

        let other = writing("e\u{301}")
        nav.open(other)
        XCTAssertEqual(nav.path, [other])
    }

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
    }

    func testOpeningAPassageReplacesTheWholePath() {
        let nav = AppNavigator()
        let first = AppNavigator.Screen.passage(.init(verseID: 43_010_001))
        let next = AppNavigator.Screen.passage(.init(verseID: 43_011_001))
        nav.open(first)
        nav.open(.books)
        nav.open(next)
        XCTAssertEqual(nav.path, [next])
        nav.pop(to: .today)
        nav.open(.books)
        XCTAssertEqual(nav.path, [.books])
        nav.open(next)
        XCTAssertEqual(nav.path, [next])
    }

    func testOpeningTheSameVerseAgainIsANewDestination() {
        let first = AppNavigator.Screen.passage(.init(verseID: 43_011_035))
        XCTAssertNotEqual(first, .passage(.init(verseID: 43_011_035)))
    }

    func testReadingCardOpensItsPlanAtTheFirstVerse() {
        let reading = ReadingMetaData(id: "reading", index: 0, readingTime: 1, description: "John 11",
                                      genre: "", sv: 43_011_001, ev: 43_011_057, chapterVerseCounts: [57])
        guard case .passage(let passage) = ReadingsView.reader(at: reading, planID: "plan") else {
            return XCTFail("Expected a passage")
        }
        XCTAssertEqual(passage.verseID, reading.sv)
        XCTAssertTrue(passage.planMode)
        XCTAssertEqual(passage.planID, LampExactID("plan"))
    }

    func testDeepLinksCarryTheVerseTranslationAndPlanMode() {
        let verse = ContentView.reader(verseID: 43_011_035, translationID: "KJV", planMode: false)
        let reading = ContentView.reader(verseID: 43_010_001, translationID: nil, planMode: true)
        guard case .passage(let linked) = verse, case .passage(let planned) = reading else {
            return XCTFail("Expected passages")
        }
        XCTAssertEqual(linked.verseID, 43_011_035)
        XCTAssertEqual(linked.translationID, LampExactID("KJV"))
        XCTAssertFalse(linked.planMode)
        XCTAssertEqual(planned.verseID, 43_010_001)
        XCTAssertNil(planned.translationID)
        XCTAssertTrue(planned.planMode)
        XCTAssertNil(planned.planID)
    }

    func testNotificationAndImportLeaveTheScreenUnderneath() {
        let reader = AppNavigator.Screen.passage(.init(verseID: 43_011_001))
        for screen in [AppNavigator.Screen.search, .books, .modules(nil)] {
            for path in [[screen], [reader, screen]] {
                let nav = AppNavigator()
                for step in path { nav.open(step) }
                for item in [AppNavigator.Item.readerChat(.init(id: "chat")), .importedDecks] {
                    nav.present(item)
                    XCTAssertNotNil(nav.sheet())
                    XCTAssertEqual(nav.path, path)
                    XCTAssertEqual(nav.backList.map(\.displayName), path.count == 1 ? ["Today"] : ["John 11", "Today"])
                    nav.pop()
                    XCTAssertNil(nav.presented)
                    XCTAssertEqual(nav.path, path)
                }
            }
        }
    }

    func testSheetLeavesTheContinueDeckOpen() {
        let nav = AppNavigator()
        let deck = PresentationDeckEntry(deck: .starter(), origin: .imported, modifiedAt: nil)
        nav.openCover(.deck(deck))
        nav.present(.importedDecks)
        XCTAssertNotNil(nav.sheet())
        nav.pop()
        guard case .deck(let entry) = nav.visibleCover else { return XCTFail("Deck was closed") }
        XCTAssertEqual(entry.id, deck.id)
        nav.pop()
        XCTAssertNil(nav.visibleCover)
    }

    func testChatOverAnImportedDeckLeavesItsLibraryMounted() throws {
        let nav = AppNavigator()
        nav.present(.importedDecks)
        let library = try XCTUnwrap(nav.sheet())
        let deck = AppNavigator.CoverHost()
        nav.coverAppeared(deck)
        nav.present(.readerChat(.init(id: "chat")))
        let chat = try XCTUnwrap(nav.sheet(on: deck.id))
        XCTAssertEqual(nav.sheet()?.id, library.id)
        XCTAssertTrue(nav.isPresented(library.id).wrappedValue)
        // A compact-height sheet can cover the deck itself.
        nav.coverDisappeared(deck.id)
        nav.present(.readerChat(.init(id: "second")))
        let second = try XCTUnwrap(nav.sheet(on: deck.id))
        XCTAssertNotEqual(second.id, chat.id)
        nav.isPresented(second.id).wrappedValue = false
        XCTAssertEqual(nav.presented?.id, library.id)
        nav.coverAppeared(deck)
        nav.coverDisappeared(deck.id)
        nav.present(.readerChat(.init(id: "next")))
        XCTAssertNil(nav.sheet(on: deck.id))
        XCTAssertNotEqual(try XCTUnwrap(nav.sheet()).id, library.id)
    }

    func testRemovingACoverDropsItsSheetAndRoutesTheNextLinkToTheScene() throws {
        let nav = AppNavigator()
        nav.present(.importedDecks)
        let root = try XCTUnwrap(nav.sheet())
        let deck = AppNavigator.CoverHost()
        nav.coverAppeared(deck)
        var closed = 0
        nav.present(.readerChat(.init(id: "chat"))) { closed += 1 }
        nav.coverDisappeared(deck.id)
        XCTAssertNotNil(nav.sheet(on: deck.id))
        nav.coverRemoved(deck.id)
        nav.coverRemoved(deck.id)
        XCTAssertEqual(closed, 1)
        XCTAssertEqual(nav.presented?.id, root.id)
        nav.present(.readerChat(.init(id: "next")))
        XCTAssertNil(nav.sheet(on: deck.id))
        XCTAssertNotEqual(try XCTUnwrap(nav.sheet()).id, root.id)
    }

    func testLinkBetweenHostDeinitAndRemovalGoesToTheNextLivePresenter() throws {
        for hasUnderlyingCover in [false, true] {
            let nav = AppNavigator()
            let underlying = AppNavigator.CoverHost()
            if hasUnderlyingCover { nav.coverAppeared(underlying) }
            nav.present(.importedDecks)
            var deck: AppNavigator.CoverHost? = .init()
            let id = try XCTUnwrap(deck?.id)
            nav.coverAppeared(try XCTUnwrap(deck))
            var closed: [String] = []
            nav.present(.readerChat(.init(id: "old"))) { closed.append("old") }
            nav.coverDisappeared(id)
            weak let released = deck
            deck = nil
            XCTAssertNil(released)

            // Still in the same main actor turn, ahead of deinit's Task.
            nav.present(.readerChat(.init(id: "new"))) { closed.append("new") }
            let link = try XCTUnwrap(nav.presented)
            nav.coverRemoved(id)
            XCTAssertEqual(closed, ["old"])
            XCTAssertNil(nav.sheet(on: id))
            XCTAssertEqual(nav.sheet(on: hasUnderlyingCover ? underlying.id : nil)?.id, link.id)
            nav.pop()
            XCTAssertEqual(closed, ["old", "new"])
            XCTAssertNil(nav.presented)
        }
    }

    func testLateDismissalNamesOnlyItsOwnSheet() throws {
        let nav = AppNavigator()
        var closed: [String] = []
        nav.present(.readerChat(.init(id: "first"))) { closed.append("first") }
        let first = try XCTUnwrap(nav.sheet())
        nav.present(.readerChat(.init(id: "second"))) { closed.append("second") }
        let second = try XCTUnwrap(nav.sheet())
        XCTAssertEqual(closed, ["first"])
        // SwiftUI can write back after drawing the replacement.
        XCTAssertFalse(nav.isPresented(first.id).wrappedValue)
        nav.isPresented(first.id).wrappedValue = false
        XCTAssertEqual(nav.sheet()?.id, second.id)
        XCTAssertTrue(nav.isPresented(second.id).wrappedValue)
        nav.isPresented(second.id).wrappedValue = false
        XCTAssertNil(nav.presented)
        XCTAssertEqual(closed, ["first", "second"])

        nav.present(.importedDecks)
        nav.open(.search)
        XCTAssertNil(nav.presented)
        XCTAssertEqual(nav.path, [.search])
    }

    func testBackCancelsPendingWritingOnEveryPath() {
        let nav = AppNavigator()
        nav.open(.books)
        let back = nav.openWriting { nil }
        nav.pop()
        XCTAssertTrue(back.isCancelled)

        nav.open(.books)
        let menu = nav.openWriting { nil }
        nav.pop(to: .today)
        XCTAssertTrue(menu.isCancelled)

        nav.open(.books)
        let swipe = nav.openWriting { nil }
        nav.stack = []
        XCTAssertTrue(swipe.isCancelled)
    }

    func testPassageStepStillWorksAfterTheChapterChanges() throws {
        let nav = AppNavigator()
        let reader = AppNavigator.Screen.passage(.init(verseID: 43_011_001))
        nav.open(reader)
        nav.open(.books)
        let step = try XCTUnwrap(nav.backList.first)
        XCTAssertEqual(step.displayName, "John 11")
        nav.updatePassage(at: 43_012_001)
        XCTAssertEqual(nav.backList.first?.displayName, "John 12")
        XCTAssertEqual(Set([step, .passage("John 12"), .today]).count, 2)
        nav.pop(to: step)
        XCTAssertEqual(nav.path, [reader])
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
        nav.open(.search)
        nav.stack = []
        XCTAssertTrue(nav.backList.isEmpty)
        nav.pop()
        XCTAssertTrue(nav.path.isEmpty)
    }
}

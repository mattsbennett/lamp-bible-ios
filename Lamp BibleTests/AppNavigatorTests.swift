import SwiftUI
import XCTest
import UIKit
import LampCore
import LampModuleKit
@testable import Lamp_Bible

/// What UIKit would show for a navigator, all of it up as soon as it's asked
/// for: its root, its cover, each sheet, and what the views show themselves.
@MainActor
final class ScriptedLevels {
    /// Sheets and covers of the views' own, each over the sheet it's in.
    var own: [() -> AppNavigator.CoverHost?] = []
    /// What is over everything and says nothing of itself, as an alert.
    var isCovered = false
    var isMoving = false
    /// As an iPhone held sideways.
    var sheetsHide = false
    /// Hosts whose views have gone.
    var gone: [AppNavigator.CoverHost] = []
    /// The writings' views whose assistant is up, each over its view.
    var asking: [AppNavigator.CoverHost] = []
    /// Forms on a page of a sheet that another page there covers.
    var coveredForms: [AppNavigator.Form] = []
    /// The sheets that UIKit doesn't show.
    var missing: (AppNavigator.Presentation) -> Bool = { _ in false }
    private(set) var looks = 0
    fileprivate var forms: [(form: () -> AppNavigator.Form?, position: AppNavigator.Position, view: UIView)] = []

    fileprivate func seen(_ marks: [AppNavigator.Mark], in nav: AppNavigator) -> AppNavigator.Seen {
        looks += 1
        let own = own.compactMap { $0() }
        let hosts = marks.compactMap { $0 as? AppNavigator.CoverHost }.filter { host in
            host.position.navigator === nav && !(own + gone).contains { $0 === host }
        }
        func over(_ sheet: UUID?) -> [[AppNavigator.Mark]] {
            own.filter { $0.position.sheet == sheet }.map { [$0] }
        }
        func forms(in sheet: UUID?) -> [AppNavigator.Mark] {
            self.forms.filter { form in
                form.position.sheet == sheet && (sheet != nil || form.position.page == nil || form.position.page == nav.path.last)
            }.compactMap { $0.form() }.filter { form in !coveredForms.contains { $0 === form } }
        }
        /// A form is in the view's own sheet where there is one.
        func levels(_ first: [AppNavigator.Mark], _ sheet: UUID?) -> [[AppNavigator.Mark]] {
            var levels = [first] + over(sheet)
            levels[levels.count - 1] += forms(in: sheet)
            return levels + asking.filter { $0.position.sheet == sheet }.map { host in marks.filter { $0 === host.editor?.assistant } }
        }
        var all: [[AppNavigator.Mark]] = [hosts.filter { host in
            host.position.sheet == nil && host.position.cover == nil
                && (host.position.page == nil || host.position.page == nav.path.last)
        }]
        if let cover = nav.cover { all.append(hosts.filter { $0.position.cover == cover.id && $0.position.sheet == nil }) }
        let root = all.removeLast()
        all += levels(root, nil)
        for sheet in nav.sheets where !missing(sheet) {
            all += levels([sheet.mark] + hosts.filter { $0.position.sheet == sheet.id }, sheet.id)
        }
        if isCovered { all.append([]) }
        return AppNavigator.Seen(levels: all, isMoving: isMoving, sheetsHide: sheetsHide)
    }
}

extension AppNavigator {
    /// One that sees what `levels` shows, and looks only when told to. The
    /// notice of a wait is answered at once: it still opens.
    static func seeing(
        _ levels: ScriptedLevels? = nil, aiEnabled: @escaping @MainActor () -> Bool = { true }
    ) -> AppNavigator {
        let levels = levels ?? ScriptedLevels(), nav = AppNavigator(aiEnabled: aiEnabled)
        let (turns, _) = AsyncStream<Void>.makeStream()
        nav.seen = { [weak nav] marks in nav.map { levels.seen(marks, in: $0) } }
        nav.pause = { for await _ in turns {} }
        nav.tell = { answered in answered(true) }
        return nav
    }

    /// One that looks at the screen itself, and has the notice of a wait
    /// answered at once.
    static func untelling() -> AppNavigator {
        let nav = AppNavigator()
        nav.tell = { answered in answered(true) }
        return nav
    }

    func belongs(_ bringForward: @escaping BringForward) {
        belongs(to: .init(scene: UUID().uuidString, isInFront: { true }, bringForward: bringForward))
    }

    /// Looks again, and waits for a writing it then reads.
    func looksAgain(_ times: Int = 1) async {
        for _ in 0..<times { settle() }
        await writingLoad?.value
    }
}

@MainActor
final class AppNavigatorTests: XCTestCase {
    /// An alert left up is in the way of the tests after.
    override func tearDown() async throws { XCTAssertFalse(TopAlert.isUp) }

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
        mount.select(.library, in: navigator)
        XCTAssertTrue(window.picture.superview === window)
        XCTAssertEqual(navigator.selectedTab, .library)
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
        XCTAssertEqual(PlanBarItem.allCases.map(\.tab), [.today, nil, .library, nil, .settings])
        XCTAssertEqual(PlanBarItem.allCases.map(\.identifier),
                       ["lamp.bar.Today", "lamp.bar.Read", "lamp.bar.Library", "lamp.bar.Search", "lamp.bar.Settings"])
        for tab in [PlanBarItem.today, .library, .settings] {
            let nav = AppNavigator()
            tab.perform(in: nav)
            XCTAssertEqual(nav.selectedTab, tab.tab)
            XCTAssertTrue(nav.planBarVisible)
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
        for tab in [PlanBarItem.today, .library, .settings] {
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
        for tab in [AppNavigator.Tab.today, .library] {
            nav.select(tab)
            nav.open(.passage(.init()))
            XCTAssertFalse(nav.planBarVisible)
            nav.select(tab)
            XCTAssertTrue(nav.stack(for: tab).wrappedValue.isEmpty)
            XCTAssertTrue(nav.planBarVisible)
        }
        XCTAssertEqual(settings.wrappedValue, [.settingsPage(.translations)])
    }

    func testSettingsModuleSelectionEndsWhenItsPageIsLeft() {
        let nav = AppNavigator.seeing()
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
        nav.cover = nil
        checkReturn()

        for tab in [AppNavigator.Tab.today, .library] {
            selectModules()
            nav.select(tab)
            checkReturn()
            nav.select(.settings)
            XCTAssertEqual(settings.wrappedValue, [.settingsPage(.modules)])
            checkReturn()
        }
    }

    func testLibraryAndSettingsNeverShowTwoModuleManagers() {
        let nav = AppNavigator()
        nav.select(.settings)
        let settings = nav.stack(for: .settings)
        let library = nav.stack(for: .library)
        settings.wrappedValue.append(.settingsPage(.modules))
        nav.select(.library)
        PhoneLibraryPlaces.open(.modules, in: nav)
        PhoneLibraryPlaces.open(.modules, in: nav) // A second tap during the push
        XCTAssertEqual(library.wrappedValue, [.modules(nil)])
        nav.pop()
        XCTAssertEqual(nav.selectedTab, .library)
        XCTAssertTrue(library.wrappedValue.isEmpty)

        nav.open(.modules(.importModule))
        PhoneLibraryPlaces.open(.modules, in: nav)
        XCTAssertEqual(library.wrappedValue, [.modules(nil)])
        nav.select(.settings)
        XCTAssertTrue(library.wrappedValue.isEmpty)
        XCTAssertEqual(settings.wrappedValue, [.settingsPage(.modules)])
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
            XCTAssertEqual(nav.backList.map(\.displayName), ["Translations & Lexicons", "Settings"])
            nav.pop()
            XCTAssertEqual(nav.selectedTab, .settings)
            XCTAssertEqual(settings.wrappedValue, [.settingsPage(.translations)])
        }
        settings.wrappedValue.removeLast()
        XCTAssertTrue(settings.wrappedValue.isEmpty)
        nav.open(.passage(.init()))
        nav.open(.search)
        nav.select(.today)
        XCTAssertEqual(nav.selectedTab, .today)
        XCTAssertTrue(nav.path.isEmpty)
    }

    /// Two windows, each with a writing open in its own way.
    func testAWipeClosesTheWritingsInEveryWindow() async throws {
        let linked = LinkedWriting(devotional: Devotional(meta: .init(id: "a", title: "Dawn")), moduleId: "test")
        let first = AppNavigator.seeing(), second = AppNavigator.seeing()
        first.open(.writing(.init(linked: linked)))
        second.open(.settingsPage(.modules))
        second.present(.writing(linked))
        XCTAssertNotNil(second.presented)
        let settings = second.path
        // One read before the wipe, waiting for an alert to close.
        let levels = ScriptedLevels(), third = AppNavigator.seeing(levels)
        levels.isCovered = true
        third.open(.writing(.init(linked: linked)))
        // One read before it that another window was to show.
        let fourth = AppNavigator.seeing(), other = AppNavigator.seeing(), b = self.linked("b")
        var failed: (@MainActor () -> Void)?
        other.belongs { failed = $0; return true }
        await other.openWriting { b }.value
        await fourth.openWriting { b }.value
        let fails = try XCTUnwrap(failed)
        NotificationCenter.default.post(name: .personalDataWiped, object: nil)
        XCTAssertFalse(first.path.contains { if case .writing = $0 { true } else { false } })
        XCTAssertNil(second.presented)
        XCTAssertEqual(second.path, settings, "Settings, where it was asked for")
        levels.isCovered = false
        XCTAssertFalse(third.settle())
        // One still held would be read here before it opened.
        await third.writingLoad?.value
        XCTAssertTrue(third.path.isEmpty, "It would open what the wipe took")
        fails()
        XCTAssertNil(fourth.presented, "The other window failed after the wipe")
    }

    func testContinueKeepsTheCurrentWritingOnlyForTheSameExactID() {
        func writing(_ id: String) -> AppNavigator.Screen {
            let piece = Devotional(meta: .init(id: id, title: "Writing", created: 1, lastModified: 1))
            return .writing(.init(linked: LinkedWriting(devotional: piece, moduleId: "test")))
        }

        let nav = AppNavigator()
        let original = writing("é")
        nav.open(original)
        nav.open(writing("é"))
        XCTAssertEqual(nav.path, [original])

        let other = writing("e\u{301}")
        nav.open(other)
        XCTAssertEqual(nav.path, [other])
    }

    private func linked(_ id: String, in module: String = "m") -> LinkedWriting {
        LinkedWriting(devotional: Devotional(meta: .init(id: id, title: id, created: 1, lastModified: 1)), moduleId: module)
    }

    /// The same writing, opened for its assistant as a notification does.
    private func asking(_ writing: LinkedWriting) -> LinkedWriting {
        var writing = writing
        writing.opensAssistant = true
        return writing
    }

    /// Something a writing's view shows over itself, which a link back closes.
    private func showOver(_ host: AppNavigator.CoverHost, in nav: AppNavigator, _ levels: ScriptedLevels) -> AppNavigator.CoverHost {
        let over = AppNavigator.CoverHost()
        over.position = host.position
        nav.coverAppeared(over)
        levels.own = [{ [weak over] in over }]
        return over
    }

    /// A writing's own view, in the sheet the navigator shows last or on its path.
    @discardableResult
    private func show(_ writing: LinkedWriting, in nav: AppNavigator) -> AppNavigator.CoverHost {
        let host = AppNavigator.CoverHost()
        host.editor = .init(opened: writing.open) { writing.open }
        host.position = .init(nav)
        host.position.sheet = nav.presented?.id
        if nav.presented == nil { host.position.page = nav.path.last }
        nav.coverAppeared(host)
        return host
    }

    private static let deck = AppNavigator.Cover.deck(.init(deck: .starter(), origin: .imported, modifiedAt: nil))

    /// The deck's own view, on the cover.
    private func showDeck(in nav: AppNavigator) -> AppNavigator.CoverHost {
        nav.openCover(Self.deck)
        let host = AppNavigator.CoverHost()
        host.position = .init(nav)
        host.position.cover = Self.deck.id
        nav.coverAppeared(host)
        return host
    }

    func testALinkBackToAWritingClosesTheSheetsOverIt() async throws {
        let a = linked("a"), b = linked("b"), c = linked("c")
        for asScreen in [true, false] {
            let nav = AppNavigator.seeing()
            await nav.openWriting(asScreen: asScreen) { a }.value
            let path = nav.path, first = nav.presented?.id
            XCTAssertEqual(path.isEmpty, !asScreen)
            let hostA = show(a, in: nav)
            await nav.openWriting { b }.value
            let second = try XCTUnwrap(nav.presented)
            XCTAssertEqual(second.host, hostA.id, "A's own view holds B's sheet")
            var hosts = [hostA, show(b, in: nav)]
            await nav.openWriting { a }.value
            XCTAssertEqual(nav.presented?.id, first, "A shows as it was left")
            XCTAssertEqual(nav.path, path)
            XCTAssertEqual(nav.returned?.writing, a.open)

            // A chain of three: C goes back to B, and then to A.
            await nav.openWriting { b }.value
            let again = try XCTUnwrap(nav.presented)
            XCTAssertNotEqual(again.id, second.id)
            hosts.append(show(b, in: nav))
            await nav.openWriting { c }.value
            hosts.append(show(c, in: nav))
            XCTAssertNotEqual(nav.presented?.id, again.id)
            await nav.openWriting { b }.value
            XCTAssertEqual(nav.presented?.id, again.id)
            await nav.openWriting { c }.value
            hosts.append(show(c, in: nav))
            await nav.openWriting { a }.value
            XCTAssertEqual(nav.presented?.id, first)
            XCTAssertEqual(nav.path, path)
            withExtendedLifetime(hosts) {}
        }
    }

    func testALinkToTheWritingShowingOpensNothing() async throws {
        let nav = AppNavigator.seeing(), a = linked("a")
        await nav.openWriting { a }.value
        let sheet = try XCTUnwrap(nav.presented)
        let host = show(a, in: nav)
        await nav.openWriting { a }.value
        XCTAssertEqual(nav.presented?.id, sheet.id)
        XCTAssertNil(nav.sheet(on: host.id))
        let first = nav.returned
        XCTAssertNotNil(first)
        await nav.openWriting { a }.value
        XCTAssertNotEqual(nav.returned, first, "Each link is told to the view, which may show a sheet of its own")

        // Its article's link back to it closes the article.
        nav.present(.article(.init(moduleID: "d", key: "a")))
        await nav.openWriting { a }.value
        XCTAssertEqual(nav.presented?.id, sheet.id)
    }

    func testWritingsOfOneIDInTwoModulesStayApart() async throws {
        let nav = AppNavigator.seeing()
        let mine = linked("é", in: "mine"), other = linked("é", in: "other"), spelled = linked("e\u{301}", in: "mine")
        await nav.openWriting { mine }.value
        let first = try XCTUnwrap(nav.presented)
        let hosts = [show(mine, in: nav)]
        for different in [other, spelled] {
            await nav.openWriting { different }.value
            XCTAssertNotEqual(nav.presented?.id, first.id)
            let host = show(different, in: nav)
            await nav.openWriting { mine }.value
            XCTAssertEqual(nav.presented?.id, first.id)
            withExtendedLifetime(host) {}
        }
        withExtendedLifetime(hosts) {}
    }

    /// Its view may be covered as the recovery comes, and draw nothing.
    func testAWritingRecoveredWhileOpenIsKnownByWhereItIsNow() async throws {
        let a = linked("a"), kept = linked("r", in: "writing"), b = linked("b")
        for asScreen in [true, false] {
            let nav = AppNavigator.seeing()
            var now = a.open
            await nav.openWriting(asScreen: asScreen) { a }.value
            let page = show(a, in: nav)
            page.editor = .init(opened: a.open) { now }
            let path = nav.path, sheet = nav.presented?.id
            now = kept.open
            // Under a page of another place, or under another's sheet.
            if asScreen { nav.open(.search) } else { await nav.openWriting { b }.value }
            await nav.openWriting { kept }.value
            XCTAssertEqual(nav.path, path)
            XCTAssertEqual(nav.presented?.id, sheet)
            XCTAssertEqual(nav.returned?.writing, kept.open)

            // Another made since under the first id is not the one open.
            await nav.openWriting { a }.value
            XCTAssertNotEqual(nav.presented?.id, sheet)
            XCTAssertEqual(nav.presented?.item.writing, a.open)
        }
    }

    func testAWritingOnThePathIsGoneBackTo() async {
        let reader = AppNavigator.Screen.passage(.init(verseID: 43_011_001))
        let a = linked("a")
        let writing = AppNavigator.Screen.writing(.init(linked: a))
        for over in [[], [AppNavigator.Screen.book(LampExactID("b"))], [.dictionaries, .search]] {
            let nav = AppNavigator.seeing()
            for screen in [reader, writing] { nav.open(screen) }
            let host = show(a, in: nav)
            for screen in over { nav.open(screen) }
            nav.present(.importedDecks)
            await nav.openWriting { a }.value
            XCTAssertNil(nav.presented)
            XCTAssertEqual(nav.path, [reader, writing])
        }
        let nav = AppNavigator.seeing()
        for screen in [reader, writing] { nav.open(screen) }
        let host = show(a, in: nav)
        let deck = showDeck(in: nav)
        await nav.openWriting { a }.value
        XCTAssertNil(nav.cover)
        XCTAssertEqual(nav.path, [reader, writing])
        withExtendedLifetime((host, deck)) {}
    }

    /// A closed sheet, or a page gone back from, is on screen until it has
    /// slid away. What it showed is not open.
    func testAWritingBeingClosedIsNotOneThatIsOpen() async throws {
        let nav = AppNavigator.seeing()
        let a = linked("a"), b = linked("b"), c = linked("c")
        nav.open(.writing(.init(linked: a)))
        let hostA = show(a, in: nav)
        await nav.openWriting { b }.value
        let closing = try XCTUnwrap(nav.presented)
        let hostB = show(b, in: nav)
        await nav.openWriting { a }.value
        XCTAssertNil(nav.presented)
        await nav.openWriting { c }.value
        XCTAssertEqual(nav.presented?.host, hostA.id, "Not on the sheet that is going")
        nav.pop()
        await nav.openWriting { b }.value
        let opened = try XCTUnwrap(nav.presented, "B is opened anew")
        XCTAssertNotEqual(opened.id, closing.id)
        nav.coverRemoved(hostB.id)
        XCTAssertEqual(nav.presented?.id, opened.id)

        nav.pop()
        nav.pop()
        XCTAssertTrue(nav.path.isEmpty)
        nav.open(.writing(.init(linked: a)))
        XCTAssertEqual(nav.path.last?.writing, a.open)
    }

    func testAWritingOpenInAnotherWindowIsShownThere() async throws {
        let here = AppNavigator.seeing(), there = AppNavigator.seeing()
        let a = linked("a")
        var brought = 0, canBring = true
        here.belongs { _ in XCTFail("This window is in front already"); return false }
        there.belongs { _ in if canBring { brought += 1 }; return canBring }
        there.open(.writing(.init(linked: a)))
        there.present(.importedDecks)
        let path = there.path
        await here.openWriting { a }.value
        XCTAssertNil(here.presented)
        XCTAssertEqual(brought, 1)
        XCTAssertNil(there.presented)
        XCTAssertEqual(there.path, path)
        XCTAssertEqual(there.returned?.writing, a.open)

        // Where the system can't, it opens here.
        canBring = false
        await here.openWriting { a }.value
        XCTAssertEqual(here.presented?.item.writing, a.open)
    }

    private func note(
        _ form: AppNavigator.Form, isUnsaved: Bool, at position: AppNavigator.Position, in nav: AppNavigator, _ levels: ScriptedLevels
    ) {
        levels.forms.removeAll { $0.form() === form }
        let view = UIView()
        form.view = view
        levels.forms.append(({ [weak form] in form }, position, view))
        nav.note(form, isUnsaved: isUnsaved, at: position)
    }

    /// Notes beside the reader, or beside the writing itself: their panel may
    /// have closed, and there is nothing to stop at.
    func testALinkBackDoesNotStopAtAFormWithNoView() async throws {
        let a = linked("a")
        for isOver in [true, false] {
            let nav = AppNavigator.seeing(), form = AppNavigator.Form()
            nav.open(.writing(.init(linked: a)))
            let host = show(a, in: nav), path = nav.path
            var position = host.position
            nav.open(.plans)
            if isOver { position.page = .plans }
            nav.note(form, isUnsaved: true, at: position)
            await nav.openWriting { a }.value
            XCTAssertEqual(nav.path, path, "over \(isOver)")
            XCTAssertEqual(nav.returned?.writing, a.open)
            XCTAssertFalse(nav.settle())
        }
    }

    /// Once for each link that waits, not at every look, and only where the
    /// form still is.
    func testALinkThatWaitsHasWhatIsDueSaved() async throws {
        for route in Self.routes {
            let nav = AppNavigator.seeing(), form = AppNavigator.Form(), gone = AppNavigator.Form()
            nav.open(.passage(.init(verseID: 43_003_016)))
            nav.open(.plans)
            var position = AppNavigator.Position(nav), saves = 0
            position.page = .books
            gone.save = { XCTFail("Its page has gone") }
            nav.note(gone, isUnsaved: true, at: position)
            position.page = .plans
            form.save = { saves += 1 }
            nav.note(form, isUnsaved: true, at: position)
            let before = nav.path
            for count in 1...2 {
                route(nav)
                await nav.looksAgain(3)
                XCTAssertEqual(saves, count)
            }
            XCTAssertEqual(nav.path, before)
            form.save = { saves += 1; nav.note(form, isUnsaved: false, at: position) }
            route(nav)
            await nav.looksAgain()
            XCTAssertEqual(saves, 3)
            XCTAssertNotEqual(nav.path, before)
        }
    }

    /// The writing being gone back to stays under a form that would lose its
    /// typing: one it shows itself, or one in a sheet or page over it.
    func testALinkBackStopsAtAFormWithSomethingUnsaved() async throws {
        let a = linked("a"), b = linked("b")
        for asScreen in [true, false] {
            let levels = ScriptedLevels(), nav = AppNavigator.seeing(levels), form = AppNavigator.Form()
            await nav.openWriting(asScreen: asScreen) { a }.value
            let path = nav.path, first = nav.presented?.id
            let hostA = show(a, in: nav)
            let itsOwn = showOver(hostA, in: nav, levels)
            note(form, isUnsaved: true, at: hostA.position, in: nav, levels)
            await nav.openWriting { b }.value
            let hostB = show(b, in: nav)
            await nav.openWriting { b }.value
            let wentToB = nav.returned
            XCTAssertEqual(wentToB?.writing, b.open, "The form is under it")
            await nav.openWriting { a }.value
            XCTAssertEqual(nav.presented?.id, first, "What is over the form closes")
            XCTAssertEqual(nav.returned, wentToB, "The writing was told to close it")
            note(form, isUnsaved: false, at: hostA.position, in: nav, levels)
            await nav.openWriting { a }.value
            XCTAssertEqual(nav.returned?.writing, a.open)
            nav.coverRemoved(itsOwn.id)

            // The same where the link opened over the form itself.
            let over = AppNavigator.CoverHost()
            over.position = hostA.position
            nav.coverAppeared(over)
            levels.own = [{ [weak over] in over }]
            for isUnsaved in [true, false] {
                note(form, isUnsaved: isUnsaved, at: over.position, in: nav, levels)
                let last = nav.returned
                await nav.openWriting { b }.value
                XCTAssertEqual(nav.presented?.host, over.id)
                await nav.openWriting { a }.value
                XCTAssertEqual(nav.presented?.id, first)
                XCTAssertEqual(nav.returned == last, isUnsaved)
            }
            nav.coverRemoved(over.id)
            levels.own = []

            await nav.openWriting { b }.value
            let between = try XCTUnwrap(nav.presented)
            hostB.position.sheet = between.id
            nav.coverAppeared(hostB)
            let overB = showOver(hostB, in: nav, levels)
            note(form, isUnsaved: true, at: hostB.position, in: nav, levels)
            nav.present(.article(.init(moduleID: "d", key: "a")))
            for writing in [a, b, a] {
                await nav.openWriting { writing }.value
                XCTAssertEqual(nav.presented?.id, between.id)
                XCTAssertEqual(nav.returned?.writing, a.open)
            }
            XCTAssertEqual(nav.path, path)
            note(form, isUnsaved: false, at: hostB.position, in: nav, levels)
            await nav.openWriting { a }.value
            XCTAssertEqual(nav.presented?.id, first)
            withExtendedLifetime(overB) {}
        }

        let levels = ScriptedLevels(), nav = AppNavigator.seeing(levels)
        nav.open(.writing(.init(linked: a)))
        let host = show(a, in: nav)
        nav.open(.plans)
        var form: AppNavigator.Form? = .init()
        var position = AppNavigator.Position(nav)
        position.page = .plans
        note(form!, isUnsaved: true, at: position, in: nav, levels)
        let path = nav.path
        await nav.openWriting { a }.value
        XCTAssertEqual(nav.path, path)
        form = nil
        await nav.openWriting { a }.value
        XCTAssertEqual(nav.path, Array(path.prefix(1)), "The form has gone")
        withExtendedLifetime(host) {}
    }

    /// What the writing's own view has unsaved is under what a link back
    /// closes, and isn't in front of the writing.
    func testALinkBackGoesToAWritingWithSomethingUnsavedOfItsOwn() async throws {
        let a = linked("a")
        for asScreen in [true, false] {
            let levels = ScriptedLevels(), nav = AppNavigator.seeing(levels), own = AppNavigator.Form()
            await nav.openWriting(asScreen: asScreen) { a }.value
            let host = show(a, in: nav)
            note(own, isUnsaved: true, at: host.position, in: nav, levels)
            await nav.openWriting { a }.value
            XCTAssertEqual(nav.returned?.writing, a.open, "What it shows itself stayed over it")
            await nav.openWriting { self.asking(a) }.value
            nav.settle()
            XCTAssertEqual(nav.returned?.asksAssistant, true, "Its assistant wasn't asked")

            // A form in a sheet of the writing's stays in front, on the
            // sheet's page or under another there.
            note(own, isUnsaved: false, at: host.position, in: nav, levels)
            let over = showOver(host, in: nav, levels), form = AppNavigator.Form()
            levels.coveredForms = [form]
            var position = host.position
            for isInOwnSheet in [false, true] {
                if isInOwnSheet {
                    nav.present(.article(.init(moduleID: "d", key: "a")))
                    position.sheet = nav.presented?.id
                }
                for isCovered in [true, false] {
                    levels.coveredForms = isCovered ? [form] : []
                    note(form, isUnsaved: true, at: position, in: nav, levels)
                    let last = nav.returned, sheets = nav.sheets.map(\.id)
                    await nav.openWriting { a }.value
                    XCTAssertEqual(nav.returned, last, "The form was closed, covered \(isCovered), in a sheet \(isInOwnSheet)")
                    XCTAssertEqual(nav.sheets.map(\.id), sheets)
                    note(form, isUnsaved: false, at: position, in: nav, levels)
                }
            }
            withExtendedLifetime(over) {}

            // With nothing to be seen, it may be in front.
            note(own, isUnsaved: true, at: host.position, in: nav, levels)
            nav.seen = { _ in nil }
            let last = nav.returned
            await nav.openWriting { a }.value
            XCTAssertEqual(nav.returned, last)
            withExtendedLifetime(host) {}
        }

        // Another page over the writing's.
        let levels = ScriptedLevels(), nav = AppNavigator.seeing(levels), own = AppNavigator.Form()
        nav.open(.writing(.init(linked: a)))
        let host = show(a, in: nav)
        nav.open(.plans)
        note(own, isUnsaved: true, at: host.position, in: nav, levels)
        await nav.openWriting { a }.value
        XCTAssertEqual(nav.path.map(\.writing), [a.open])
        XCTAssertEqual(nav.returned?.writing, a.open)
        withExtendedLifetime(host) {}
    }

    func testAnUnsavedFormInAnotherWindowStaysThere() async throws {
        let here = AppNavigator.seeing(), there = AppNavigator.seeing(), form = AppNavigator.Form()
        let a = linked("a")
        let view = UIView()
        var brought = 0
        there.belongs { _ in brought += 1; return true }
        there.open(.writing(.init(linked: a)))
        let host = show(a, in: there)
        form.view = view
        there.note(form, isUnsaved: true, at: host.position)
        for asScreen in [true, false] {
            await here.openWriting(asScreen: asScreen) { a }.value
            XCTAssertNil(there.returned)
            XCTAssertNil(here.presented)
            XCTAssertTrue(here.path.isEmpty, "A second copy opened")
        }
        XCTAssertEqual(brought, 2)
        withExtendedLifetime(view) {}
    }

    /// Continue and a pin open a writing as a page, and look for it as links do.
    func testAWritingOpenedAsAPageIsShownInTheWindowThatHasIt() async throws {
        let here = AppNavigator.seeing(), there = AppNavigator.seeing()
        let a = linked("a")
        there.belongs { _ in true }
        await there.openWriting { a }.value
        await here.openWriting(asScreen: true) { a }.value
        XCTAssertTrue(here.path.isEmpty)
        XCTAssertEqual(there.returned?.writing, a.open)
        await here.openWriting(asScreen: true) { self.linked("b") }.value
        XCTAssertEqual(here.path.last?.writing, linked("b").open)
    }

    func testALinkOpensHereWhenTheOtherWindowFailsToComeForward() async throws {
        let a = linked("a")
        for asScreen in [true, false] {
            for movedOn in [false, true] {
                let here = AppNavigator.seeing(), there = AppNavigator.seeing()
                var failed: (@MainActor () -> Void)?
                there.belongs { failed = $0; return true }
                await there.openWriting { a }.value
                await here.openWriting(asScreen: asScreen) { a }.value
                XCTAssertNil(here.presented)
                XCTAssertTrue(here.path.isEmpty)
                if movedOn { here.select(.library) }
                try XCTUnwrap(failed)()
                XCTAssertEqual(here.presented?.item.writing, movedOn || asScreen ? nil : a.open)
                XCTAssertEqual(here.path.last?.writing, movedOn || !asScreen ? nil : a.open)
            }
        }
    }

    /// The sheet or cover a writing was asked for from, dismissed before it
    /// comes: neither a slow load nor a window that fails opens it then.
    func testDismissingWhereALinkWasFollowedEndsIt() async throws {
        enum From: CaseIterable { case sheet, hostlessSheet, cover, ownCover }
        let a = linked("a"), b = linked("b")
        for from in From.allCases {
            for isElsewhere in [false, true] {
                for dismisses in [false, true] {
                    let levels = ScriptedLevels(), here = AppNavigator.seeing(levels), there = AppNavigator.seeing()
                    var failed: (@MainActor () -> Void)?
                    if isElsewhere {
                        there.belongs { failed = $0; return true }
                        await there.openWriting { b }.value
                    }
                    var host: AppNavigator.CoverHost?
                    switch from {
                    case .sheet:
                        await here.openWriting { a }.value
                        host = show(a, in: here)
                    case .hostlessSheet:
                        here.present(.article(.init(moduleID: "d", key: "a")))
                    case .cover:
                        host = showDeck(in: here)
                    case .ownCover:
                        let cover = AppNavigator.CoverHost()
                        cover.position = .init(here)
                        here.coverAppeared(cover)
                        levels.own = [{ [weak cover] in cover }]
                        host = cover
                    }
                    let sheet = here.presented?.id
                    let (loaded, load) = AsyncStream<Void>.makeStream()
                    let task = here.openWriting {
                        for await _ in loaded { break }
                        return b
                    }
                    func dismiss() {
                        guard dismisses else { return }
                        if let sheet { here.isPresented(sheet).wrappedValue = false }
                        here.cover = nil
                        host = nil
                    }
                    if !isElsewhere { dismiss() }
                    load.yield()
                    await task.value
                    if isElsewhere {
                        XCTAssertNotEqual(here.presented?.item.writing, b.open)
                        dismiss()
                        try XCTUnwrap(failed)()
                    }
                    XCTAssertEqual(here.presented?.item.writing == b.open, !dismisses, "\(from), elsewhere: \(isElsewhere)")
                    withExtendedLifetime(host) {}
                }
            }
        }
    }

    /// A sheet can say it was dismissed late, once a newer link is on its way.
    func testAnOlderSheetsDismissalDoesNotEndALink() async throws {
        final class Leaving: UIViewController { override var isBeingDismissed: Bool { true } }
        let a = linked("a"), b = linked("b")
        for isReplaced in [true, false] {
            let nav = AppNavigator.seeing(), leaving = Leaving()
            await nav.openWriting { a }.value
            let old = try XCTUnwrap(nav.presented?.id), host = show(a, in: nav)
            // A newer sheet took its place, or it is only sliding away yet.
            if isReplaced { nav.present(.importedDecks) } else {
                nav.presented?.mark.view = leaving.view
                host.view = leaving.view
            }
            let (loaded, load) = AsyncStream<Void>.makeStream()
            let task = nav.openWriting {
                for await _ in loaded { break }
                return b
            }
            nav.isPresented(old).wrappedValue = false
            load.yield()
            await task.value
            XCTAssertEqual(nav.presented?.item.writing, b.open)
            withExtendedLifetime((host, leaving)) {}
        }
    }

    /// A page, cover or sheet going away can still be on screen.
    func testALinkNeverOpensOnWhatIsClosing() async throws {
        let a = linked("a"), b = linked("b")
        let nav = AppNavigator.seeing()
        nav.open(.writings)
        nav.open(.writing(.init(linked: a)))
        let page = show(a, in: nav)
        page.position.page = nav.path.last
        await nav.openWriting { b }.value
        XCTAssertEqual(nav.presented?.host, page.id)
        nav.pop()
        nav.pop()
        XCTAssertEqual(nav.path, [.writings])
        await nav.openWriting { b }.value
        XCTAssertNotNil(nav.presented)
        XCTAssertNil(nav.presented?.host, "On the page gone back from")

        let cover = showDeck(in: nav)
        nav.present(.importedDecks)
        XCTAssertEqual(nav.presented?.host, cover.id)
        // The cover's own host isn't told which cover it is on.
        let around = AppNavigator.CoverHost()
        around.position = .init(nav)
        around.isChecked = false
        nav.coverAppeared(around)
        nav.seen = { marks in .init(levels: [[], marks.filter { $0 === cover || $0 === around }]) }
        nav.pop()
        nav.present(.importedDecks)
        XCTAssertEqual(nav.presented?.host, cover.id, "The view on it that says it's checked comes first")
        nav.select(.library)
        nav.present(.importedDecks)
        XCTAssertNil(nav.presented, "On the deck that is closing")
    }

    /// A cover a view shows itself, which the navigator is not told of.
    func testALinkNeverOpensOnACoverItsOwnViewIsClosing() async throws {
        final class Cover: ObservableObject { @Published var isUp = true }
        struct Page: View {
            @ObservedObject var cover: Cover
            var body: some View {
                Text("Page").fullScreenCover(isPresented: $cover.isUp) { Text("Cover").background { LinkedSheetHost() } }
            }
        }
        let nav = AppNavigator(), cover = Cover()
        nav.tell = { _ in XCTFail("Told of a wait that ends by itself") }
        let shown = Hosted(Page(cover: cover).navigates(with: nav))
        defer { shown.close() }
        func up() -> UIViewController? { shown.window.rootViewController?.presentedViewController }
        try await shown.eventually("the cover") { up().map { !$0.isBeingPresented } == true }
        nav.present(.importedDecks)
        XCTAssertNotNil(nav.presented?.host, "On the cover")
        nav.pop()
        let closing = try XCTUnwrap(up())
        cover.isUp = false
        try await shown.eventually("the cover to start closing") { closing.isBeingDismissed }
        nav.present(.importedDecks)
        XCTAssertNil(nav.presented)
        try await shown.eventually("the decks, once it has closed") { nav.presented != nil && up().map { $0 !== closing } == true }
        XCTAssertNil(nav.presented?.host, "On the page under it")
    }

    /// A root with a sheet, and a sheet over that, each marked.
    private struct Levels: View {
        final class Shown: ObservableObject {
            @Published var sheet = false
            @Published var over = false
            @Published var alert = false
            @Published var asked = false
            let root = AppNavigator.Mark(), first = AppNavigator.Mark(), second = AppNavigator.Mark(), late = AppNavigator.Mark()
        }

        private struct Typed: View {
            @State private var text = ""
            var body: some View { TextField("Words", text: $text) }
        }

        @ObservedObject var shown: Shown

        var body: some View {
            Color.clear
                .background { Marker(mark: shown.root) }
                .sheet(isPresented: $shown.sheet) {
                    Typed()
                        .background { Marker(mark: shown.first) }
                        .alert("Alert", isPresented: $shown.alert) { Button("OK") {} }
                        .background {
                            Color.clear.sheet(isPresented: $shown.over) { Color.clear.background { Marker(mark: shown.second) } }
                        }
                }
                .background {
                    Color.clear.sheet(isPresented: $shown.asked) { Color.clear.background { Marker(mark: shown.late) } }
                }
        }
    }

    /// The marks on each level, by their place in `marks`, once nothing slides.
    private func levels(from root: AppNavigator.Mark, _ marks: [AppNavigator.Mark]) -> [[Int]]? {
        guard let seen = AppNavigator.Seen(from: root, marks: marks), !seen.isMoving else { return nil }
        return seen.levels.map { level in level.compactMap { mark in marks.firstIndex { $0 === mark } } }
    }

    func testUIKitSaysWhatIsInFront() async throws {
        let shown = Levels.Shown(), hosted = Hosted(Levels(shown: shown))
        defer { hosted.close() }
        let marks = [shown.root, shown.first, shown.second]
        try await hosted.eventually("the root") { self.levels(from: shown.root, marks) == [[0]] }
        shown.sheet = true
        try await hosted.eventually("the sheet to slide in") { AppNavigator.Seen(from: shown.root, marks: marks)?.isMoving == true }
        try await hosted.eventually("the sheet") { self.levels(from: shown.root, marks) == [[0], [1]] }
        shown.over = true
        try await hosted.eventually("the sheet over it") { self.levels(from: shown.root, marks) == [[0], [1], [2]] }
        XCTAssertEqual(levels(from: shown.first, marks), [[1], [2]], "From a sheet up")
        shown.over = false
        try await hosted.eventually("one sheet") { self.levels(from: shown.root, marks) == [[0], [1]] }
        shown.alert = true
        try await hosted.eventually("the alert") { self.levels(from: shown.root, marks) == [[0], [1], []] }
        shown.alert = false
        try await hosted.eventually("the alert's answer") { self.levels(from: shown.root, marks) == [[0], [1]] }
        hosted.close()
        XCTAssertNil(AppNavigator.Seen(from: AppNavigator.Mark(), marks: marks))
    }

    func testAPageUnderAnotherIsOnNoLevel() async throws {
        final class Path: ObservableObject { @Published var pages: [Int] = [] }
        struct Pages: View {
            @ObservedObject var path: Path
            let list: AppNavigator.Mark, page: AppNavigator.Mark
            var body: some View {
                NavigationStack(path: $path.pages) {
                    Color.clear.background { Marker(mark: list) }
                        .navigationDestination(for: Int.self) { _ in Color.clear.background { Marker(mark: page) } }
                }
            }
        }
        let path = Path(), root = AppNavigator.Mark(), list = AppNavigator.Mark(), page = AppNavigator.Mark()
        let hosted = Hosted(Pages(path: path, list: list, page: page).background { Marker(mark: root) })
        defer { hosted.close() }
        try await hosted.eventually("the list") { self.levels(from: root, [list, page]) == [[0]] }
        path.pages = [1]
        try await hosted.eventually("the page over it") { self.levels(from: root, [list, page]) == [[1]] }
    }

    func testASearchFieldInUseIsNotALevel() async throws {
        final class Sheet: ObservableObject { @Published var isUp = false }
        struct Searched: View {
            @ObservedObject var sheet: Sheet
            let root: AppNavigator.Mark, over: AppNavigator.Mark
            @State private var text = ""
            var body: some View {
                NavigationStack {
                    List { Text("Row") }.background { Marker(mark: root) }
                        .searchable(text: $text, placement: .navigationBarDrawer(displayMode: .always))
                        .sheet(isPresented: $sheet.isUp) { Color.clear.background { Marker(mark: over) } }
                }
            }
        }
        let root = AppNavigator.Mark(), over = AppNavigator.Mark(), sheet = Sheet()
        let hosted = Hosted(Searched(sheet: sheet, root: root, over: over))
        defer { hosted.close() }
        try await hosted.eventually("the field") { hosted.find(UISearchTextField.self) != nil }
        hosted.find(UISearchTextField.self)?.becomeFirstResponder()
        func search(in controller: UIViewController?) -> UISearchController? {
            guard let controller else { return nil }
            return controller.presentedViewController as? UISearchController
                ?? controller.children.lazy.compactMap(search).first
        }
        try await hosted.eventually("the search") { search(in: hosted.window.rootViewController) != nil }
        try await hosted.eventually("the root") { self.levels(from: root, [root, over]) == [[0]] }
        sheet.isUp = true
        try await hosted.eventually("a sheet over the search") { self.levels(from: root, [root, over]) == [[0], [1]] }
    }

    /// What iOS does when a level under a sheet is asked for another: it
    /// closes the one in front, and puts it back, empty, once the other goes.
    func testASheetAskedOfACoveredLevelClosesTheOneInFront() async throws {
        let shown = Levels.Shown(), hosted = Hosted(Levels(shown: shown))
        defer { hosted.close() }
        let marks = [shown.root, shown.first, shown.late]
        func field() -> UITextField? { hosted.find(UITextField.self, in: hosted.window.rootViewController?.presentedViewController?.view) }
        shown.sheet = true
        try await hosted.eventually("the sheet") { self.levels(from: shown.root, marks) == [[0], [1]] && field() != nil }
        field()?.insertText("Typed")
        shown.asked = true
        try await hosted.eventually("the other in its place") { self.levels(from: shown.root, marks) == [[0], [2]] }
        XCTAssertTrue(shown.sheet, "Its view isn't told")
        shown.asked = false
        try await hosted.eventually("the first again") { self.levels(from: shown.root, marks) == [[0], [1]] && field() != nil }
        XCTAssertEqual(field()?.text, "")
    }

    /// An alert, menu or picker, or a sheet that says nothing of links.
    func testALinkWaitsForWhatItCantOpenOver() async throws {
        let a = linked("a"), b = linked("b")
        for asScreen in [true, false] {
            let levels = ScriptedLevels(), nav = AppNavigator.seeing(levels)
            nav.present(.readerChat(.init(id: "chat")))
            let chat = nav.presented?.id
            levels.isCovered = true
            var loads = 0
            await nav.openWriting(asScreen: asScreen) { loads += 1; return a }.value
            await nav.looksAgain(3)
            XCTAssertEqual(nav.presented?.id, chat, "Nothing closes for it")
            XCTAssertTrue(nav.path.isEmpty)
            XCTAssertEqual(loads, 1, "It is read again only once it can open")
            levels.isCovered = false
            levels.isMoving = true
            await nav.looksAgain()
            XCTAssertEqual(nav.presented?.id, chat, "The alert is still sliding away")
            levels.isMoving = false
            await nav.looksAgain()
            XCTAssertEqual(loads, 2, "What was read then can be old")
            XCTAssertEqual(asScreen ? nav.path.last?.writing : nav.presented?.item.writing, a.open)
            XCTAssertFalse(nav.settle(), "It looks again with nothing to wait for")
        }

        // A newer link, or going anywhere, ends it.
        let levels = ScriptedLevels(), nav = AppNavigator.seeing(levels)
        for goesOn in [{ nav.select(.library) }, { nav.pop() }, { nav.present(.importedDecks) }] {
            levels.isCovered = true
            nav.present(.readerChat(.init(id: "chat")))
            XCTAssertNil(nav.presented)
            goesOn()
            levels.isCovered = false
            await nav.looksAgain()
            if case .readerChat = nav.presented?.item { XCTFail("The chat still opened") }
            nav.select(.today)
        }
        levels.isCovered = true
        await nav.openWriting { a }.value
        await nav.openWriting { b }.value
        levels.isCovered = false
        await nav.looksAgain()
        XCTAssertEqual(nav.sheets.map(\.item.writing), [b.open])
    }

    /// What was in front as a link was tapped is closed while the link waits.
    /// One from outside comes from nothing on screen.
    func testOnlyALinkFromOutsideOutlivesWhatWasInFront() async throws {
        for isTapped in [true, false] {
            let levels = ScriptedLevels(), nav = AppNavigator.seeing(levels), a = linked("a")
            nav.present(.article(.init(moduleID: "d", key: "a")))
            let article = try XCTUnwrap(nav.presented)
            levels.isCovered = true
            await nav.openWriting(fromOutside: !isTapped) { a }.value
            nav.isPresented(article.id).wrappedValue = false
            levels.isCovered = false
            await nav.looksAgain()
            XCTAssertEqual(nav.presented?.item.writing, isTapped ? nil : a.open)
        }
    }

    /// The system can refuse a sheet, and nothing says so.
    func testASheetThatNeverCameUpIsAskedForAgain() async throws {
        let levels = ScriptedLevels(), nav = AppNavigator.seeing(levels), a = linked("a")
        levels.missing = { _ in true }
        nav.present(.readerChat(.init(id: "chat")))
        let refused = try XCTUnwrap(nav.presented?.id)
        levels.isMoving = true
        nav.settle()
        nav.settle()
        XCTAssertEqual(nav.presented?.id, refused, "It is sliding in")
        levels.isMoving = false
        XCTAssertTrue(nav.settle())
        XCTAssertEqual(nav.presented?.id, refused, "One look is not enough")
        nav.settle()
        XCTAssertNotEqual(nav.presented?.id, refused)
        levels.missing = { _ in false }
        nav.settle()
        XCTAssertFalse(nav.settle())
        guard case .readerChat = nav.presented?.item else { return XCTFail("The chat was dropped") }
        nav.pop()

        // Another link to it meanwhile is not one to a writing that is open.
        levels.missing = { _ in true }
        await nav.openWriting { a }.value
        await nav.openWriting { a }.value
        XCTAssertNil(nav.returned)
        nav.settle()
        nav.settle()
        levels.missing = { _ in false }
        await nav.looksAgain()
        XCTAssertEqual(nav.sheets.map(\.item.writing), [a.open])

        // One that was up, and went without a word, is not asked for again.
        nav.settle()
        levels.missing = { _ in true }
        nav.settle()
        nav.settle()
        XCTAssertTrue(nav.sheets.isEmpty)
        XCTAssertFalse(nav.settle())
    }

    func testGoingBackWaitsForASheetThatSaysNothing() async throws {
        let levels = ScriptedLevels(), nav = AppNavigator.seeing(levels)
        let a = linked("a"), b = linked("b")
        for asScreen in [true, false] {
            await nav.openWriting(asScreen: asScreen) { a }.value
            let hostA = show(a, in: nav)
            await nav.openWriting { b }.value
            let over = nav.presented?.id, last = nav.returned
            levels.isCovered = true
            await nav.openWriting { a }.value
            await nav.looksAgain()
            XCTAssertEqual(nav.presented?.id, over)
            XCTAssertEqual(nav.returned, last)
            levels.isCovered = false
            await nav.looksAgain()
            XCTAssertNotEqual(nav.presented?.id, over)
            XCTAssertEqual(nav.returned?.writing, a.open)
            nav.select(.library)
            withExtendedLifetime(hostA) {}
        }
    }

    /// A view's own sheet that doesn't say it may be closed, as a filter.
    func testGoingBackWaitsForAnUncheckedSheet() async throws {
        let levels = ScriptedLevels(), nav = AppNavigator.seeing(levels), a = linked("a"), b = linked("b")
        for asScreen in [true, false] {
            await nav.openWriting(asScreen: asScreen) { a }.value
            let hostA = show(a, in: nav)
            await nav.openWriting { b }.value
            let hostB = show(b, in: nav), over = nav.presented?.id, last = nav.returned
            let own = showOver(hostB, in: nav, levels)
            own.isChecked = false
            for asScreen in [true, false] {
                await nav.openWriting(asScreen: asScreen) { asScreen ? self.linked("c") : a }.value
                await nav.looksAgain()
                XCTAssertEqual(nav.presented?.id, over)
                XCTAssertEqual(nav.returned, last)
            }
            own.isChecked = true
            await nav.looksAgain()
            XCTAssertNotEqual(nav.presented?.id, over)
            XCTAssertEqual(nav.returned?.writing, a.open)
            levels.own = []
            nav.select(.library)
            withExtendedLifetime((hostA, hostB)) {}
        }
    }

    /// On an iPhone held sideways, what opens over a sheet hides it.
    func testSidewaysALinkWaitsForAnUncheckedSheet() async throws {
        let a = linked("a"), b = linked("b")
        enum Ends: CaseIterable { case closed, upright, checked }
        for ends in Ends.allCases {
            let levels = ScriptedLevels(), nav = AppNavigator.seeing(levels)
            levels.sheetsHide = true
            await nav.openWriting { a }.value
            let hostA = show(a, in: nav), first = nav.presented?.id
            var own: AppNavigator.CoverHost? = showOver(hostA, in: nav, levels)
            own?.isChecked = false
            let id = own?.id
            await nav.openWriting { b }.value
            await nav.looksAgain()
            XCTAssertEqual(nav.presented?.id, first, "It hides what is being chosen")
            switch ends {
            case .closed:
                levels.own = []
                own = nil
            case .upright: levels.sheetsHide = false
            case .checked: own?.isChecked = true
            }
            await nav.looksAgain()
            XCTAssertEqual(nav.presented?.item.writing, b.open, "\(ends)")
            XCTAssertEqual(nav.presented?.host, ends == .closed ? hostA.id : id)
            withExtendedLifetime(own) {}
        }
    }

    /// A turn's notification, tapped with the assistant it's for in front.
    func testAWritingsOwnAssistantIsNotWaitedFor() async throws {
        final class Leaving: UIViewController { override var isBeingDismissed: Bool { true } }
        let levels = ScriptedLevels(), nav = AppNavigator.seeing(levels), leaving = Leaving()
        let a = linked("a"), b = linked("b")
        await nav.openWriting { a }.value
        let host = show(a, in: nav)
        levels.asking = [host]
        await nav.openWriting { self.asking(a) }.value
        XCTAssertFalse(nav.settle(), "It would open again once closed")
        XCTAssertNil(nav.returned)

        // The system refused it, so it is on no level, and another writing is
        // over this one.
        levels.asking = []
        await nav.openWriting { b }.value
        let hostB = show(b, in: nav)
        await nav.openWriting { self.asking(a) }.value
        XCTAssertEqual(nav.presented?.item.writing, a.open, "It stayed under the other")
        nav.settle()
        XCTAssertEqual(nav.returned?.asksAssistant, true)

        // It is sliding away.
        levels.asking = [host]
        host.editor?.assistant.view = leaving.view
        let last = nav.returned
        await nav.openWriting { self.asking(a) }.value
        XCTAssertTrue(nav.settle(), "It closes, and nothing opens it again")
        XCTAssertEqual(nav.returned, last)
        levels.asking = []
        host.editor?.assistant.view = nil
        await nav.looksAgain()
        nav.settle()
        XCTAssertNotEqual(nav.returned, last)
        XCTAssertEqual(nav.returned?.asksAssistant, true)
        withExtendedLifetime((hostB, leaving)) {}
    }

    /// A form's view can still be sliding away after what it held was given up.
    func testAFormOnItsWayOutDoesNotStopALink() async throws {
        final class Leaving: UIViewController { override var isBeingDismissed: Bool { true } }
        let levels = ScriptedLevels(), nav = AppNavigator.seeing(levels), leaving = Leaving()
        let a = linked("a"), form = AppNavigator.Form()
        await nav.openWriting { a }.value
        let host = show(a, in: nav), over = showOver(host, in: nav, levels)
        note(form, isUnsaved: true, at: host.position, in: nav, levels)
        await nav.openWriting { a }.value
        XCTAssertNil(nav.returned)
        form.view = leaving.view
        await nav.openWriting { a }.value
        XCTAssertEqual(nav.returned?.writing, a.open)
        withExtendedLifetime((leaving, over)) {}
    }

    /// The Writing list opens one straight away.
    func testTheListShowsAWritingWhereItIsOpen() async throws {
        let here = AppNavigator.seeing(), there = AppNavigator.seeing(), a = linked("a")
        var brought = 0
        there.belongs { _ in brought += 1; return true }
        await there.openWriting { a }.value
        here.open(.writings)
        here.open(.writing(.init(linked: a)))
        XCTAssertEqual(here.path, [.writings], "A second copy opened")
        XCTAssertEqual(brought, 1)
        XCTAssertEqual(there.returned?.writing, a.open)
    }

    /// The other window holds the link while something is over the writing,
    /// and lets it go if it can't come forward.
    func testALinkIsHeldInTheWindowThatHasTheWriting() async throws {
        let a = linked("a")
        for fails in [false, true] {
            let levels = ScriptedLevels(), here = AppNavigator.seeing(), there = AppNavigator.seeing(levels)
            var failed: (@MainActor () -> Void)?
            there.belongs { failed = $0; return true }
            await there.openWriting { a }.value
            levels.isCovered = true
            await here.openWriting { a }.value
            XCTAssertNil(there.returned)
            if fails { try XCTUnwrap(failed)() }
            levels.isCovered = false
            await there.looksAgain()
            XCTAssertEqual(there.returned?.writing, fails ? nil : a.open)
            XCTAssertEqual(here.presented?.item.writing, fails ? a.open : nil)
        }

        // A notification goes back to the writing there at once, and waits
        // there to ask its assistant.
        for fails in [false, true] {
            let levels = ScriptedLevels(), here = AppNavigator.seeing(), there = AppNavigator.seeing(levels)
            var failed: (@MainActor () -> Void)?
            there.belongs { failed = $0; return true }
            await there.openWriting { a }.value
            let host = show(a, in: there), over = showOver(host, in: there, levels)
            await here.openWriting(fromOutside: true) { self.asking(a) }.value
            XCTAssertEqual(there.returned?.asksAssistant, false)
            if fails { try XCTUnwrap(failed)() }
            levels.own = []
            there.settle()
            XCTAssertEqual(there.returned?.asksAssistant, !fails, "Asked in the window that has it, unless that failed")
            XCTAssertEqual(here.presented?.item.writing, fails ? a.open : nil)
            let copy = fails ? show(a, in: here) : nil
            here.settle()
            XCTAssertEqual(here.returned?.asksAssistant, fails ? true : nil)
            withExtendedLifetime((host, over, copy)) {}
        }
    }

    /// AI features turned off as an assistant is waited for, in the window it
    /// was asked for in or another that has the writing, or as its writing is.
    func testAnAssistantIsNotOpenedWithAIOff() async throws {
        let a = linked("a")
        for isElsewhere in [false, true] {
            for turnsOff in [true, false] {
                var aiEnabled = true
                let levels = ScriptedLevels(), there = AppNavigator.seeing(levels, aiEnabled: { aiEnabled })
                let here = isElsewhere ? AppNavigator.seeing(aiEnabled: { aiEnabled }) : there
                there.belongs { _ in true }
                await there.openWriting { a }.value
                let host = show(a, in: there), over = showOver(host, in: there, levels)
                var asked = asking(a)
                asked.chosen = .init(mac: "Study", isInstalled: true)
                await here.openWriting(asScreen: true) { asked }.value
                aiEnabled = !turnsOff
                levels.own = []
                there.settle()
                aiEnabled = true
                there.settle()
                XCTAssertEqual(there.returned?.asksAssistant, !turnsOff)
                XCTAssertEqual(there.returned?.chosen, turnsOff ? .init() : asked.chosen)
                withExtendedLifetime((host, over)) {}
            }
        }

        for isHeld in [false, true] {
            var aiEnabled = isHeld
            let levels = ScriptedLevels(), nav = AppNavigator.seeing(levels, aiEnabled: { aiEnabled })
            levels.isCovered = isHeld
            await nav.openWriting(asScreen: true) { self.asking(a) }.value
            aiEnabled = false
            levels.isCovered = false
            await nav.looksAgain(2)
            XCTAssertTrue(nav.path.isEmpty, "It opened")
            await nav.openWriting(asScreen: true) { a }.value
            XCTAssertEqual(nav.path.map(\.place), [.writing], "Asked for by itself, a writing opens")
        }
    }

    /// Every window hears of a link. One opens it.
    func testOneWindowTakesALink() {
        let first = AppNavigator(), second = AppNavigator(), manager = DeepLinkManager.shared
        var inFront: [ObjectIdentifier] = []
        for (window, scene) in [(first, "first"), (second, "second")] {
            let id = ObjectIdentifier(window)
            window.belongs(to: .init(scene: scene, isInFront: { inFront.contains(id) }, bringForward: { _ in true }))
        }
        /// Which take it, asked in either order.
        func takers(_ arrive: () -> Void) -> [String] {
            [[first, second], [second, first]].flatMap { windows in
                arrive()
                return windows.filter { manager.takeArrival(for: $0) != nil }.map { $0 === first ? "first" : "second" }
            }
        }
        func link(_ scene: String?) -> () -> Void {
            { manager.handleURL(URL(string: "lampbible://writing/a")!, scene: scene) }
        }
        XCTAssertEqual(takers(link("first")), ["first", "first"], "Its own window, in front or not")
        XCTAssertEqual(takers(link("second")), ["second", "second"])
        XCTAssertEqual(takers(link(nil)), [], "Neither is in front")
        inFront = [ObjectIdentifier(second)]
        second.windowIsInUse()
        XCTAssertNotNil(manager.arrival)
        XCTAssertNil(manager.takeArrival(for: first))
        XCTAssertEqual(manager.takeArrival(for: second), .writing(id: "a", opensAssistant: false), "It waits for one that is")
        XCTAssertEqual(takers(link("closed since")), ["second", "second"])
        inFront.append(ObjectIdentifier(first))
        first.windowIsInUse()
        XCTAssertEqual(takers(link(nil)), ["first", "first"])
        second.windowIsInUse()
        XCTAssertEqual(takers(link(nil)), ["second", "second"], "The one used last")
        XCTAssertEqual(takers { manager.openReader(at: 1_001_001, translationID: nil) }, ["second", "second"])
        manager.clearPending()
    }

    /// The Mac's chat of a finished turn, in the window the tap went to.
    func testANotificationKeepsItsScene() {
        /// The demos turn the AI features on, whatever the setting.
        func demo(_ name: String?) {
            UserDefaults.standard.set(name, forKey: "AgentRemoteDemo")
            NotificationCenter.default.post(name: .userDatabaseDidChange, object: nil)
        }
        demo("chat")
        defer { demo(nil) }
        XCTAssertTrue(AIFeatures.shared.isEnabled)
        DeepLinkManager.shared.show(.writing("a"), scene: "second")
        XCTAssertEqual(DeepLinkManager.shared.arrival?.scene, "second")
        XCTAssertEqual(DeepLinkManager.shared.arrival?.wanted, .writing(id: "a", opensAssistant: true))
        let nav = AppNavigator()
        nav.belongs(to: .init(scene: "second", isInFront: { false }, bringForward: { _ in true }))
        XCTAssertNotNil(DeepLinkManager.shared.takeArrival(for: nav))
    }

    func testWhatIsInFrontAlreadyStaysAsItIs() {
        let nav = AppNavigator.seeing()
        nav.present(.readerChat(.init(id: "a")))
        nav.settle()
        let chat = nav.presented?.id
        nav.present(.readerChat(.init(id: "a")))
        XCTAssertEqual(nav.presented?.id, chat, "What is typed there would go")
        nav.present(.readerChat(.init(id: "b")))
        XCTAssertNotEqual(nav.presented?.id, chat)
        XCTAssertEqual(nav.sheets.count, 1)
    }

    /// Each opening of a note is a page of its own, though it's the same note.
    func testANoteInFrontAlreadyStaysAsItIs() {
        func link(_ id: String) -> AppNavigator.Item {
            .commentary(.note(CommentaryNotePage(CommentaryLandingTests.note(id, chapter: 3))))
        }
        let nav = AppNavigator.seeing()
        nav.present(link("a"))
        nav.settle()
        let note = nav.presented?.id
        nav.present(link("a"))
        XCTAssertEqual(nav.presented?.id, note, "Where the reader got to in it would go")
        nav.present(link("b"))
        XCTAssertNotEqual(nav.presented?.id, note)
    }

    /// A window that closes never says its sheet did, and files wait while
    /// anything is pending.
    func testALinkIsNotPendingOnceAWindowHasIt() throws {
        let manager = DeepLinkManager.shared, levels = ScriptedLevels(), nav = AppNavigator.seeing(levels)
        nav.belongs(to: .init(scene: "first", isInFront: { true }, bringForward: { _ in true }))
        levels.isCovered = true
        manager.handleURL(try XCTUnwrap(LampApplicationLink.dictionaryEntry(moduleID: "d", key: "a", anchor: nil).placeURL), scene: "first")
        XCTAssertNotNil(manager.pendingArticle)
        manager.openArrival(in: nav)
        XCTAssertNil(manager.pendingArticle)
        XCTAssertNil(nav.presented, "The navigator holds it")
        levels.isCovered = false
        nav.settle()
        guard case .article = nav.presented?.item else { return XCTFail("The article was dropped") }
    }

    /// It looks only for a window someone can see, and again as it comes back.
    func testAWindowOutOfSightDoesNotKeepLooking() async throws {
        let levels = ScriptedLevels(), nav = AppNavigator.seeing(levels)
        var isInFront = false
        nav.belongs(to: .init(scene: "first", isInFront: { isInFront }, bringForward: { _ in true }))
        let looked = expectation(description: "It looks again")
        looked.assertForOverFulfill = false
        var looksOutOfSight = 0
        nav.pause = {
            if isInFront { looked.fulfill() } else { looksOutOfSight += 1 }
            // Either way the looking ends here, so a wrong look can't go on for ever.
            levels.isCovered = false
        }
        levels.isCovered = true
        nav.present(.importedDecks)
        for _ in 0..<5 { await Task.yield() }
        XCTAssertEqual(looksOutOfSight, 0)
        isInFront = true
        nav.keepLooking()
        await fulfillment(of: [looked], timeout: 20)
        for _ in 0..<100 where nav.presented == nil { await Task.yield() }
        XCTAssertNotNil(nav.presented)
        nav.pause = {}
        nav.settle()

        // The same while an assistant is waited for.
        let a = linked("a")
        await nav.openWriting { a }.value
        let host = show(a, in: nav)
        for _ in 0..<100 { await Task.yield() }
        isInFront = false
        nav.pause = { if !isInFront { looksOutOfSight += 1 } }
        await nav.openWriting(fromOutside: true) { self.asking(a) }.value
        for _ in 0..<5 { await Task.yield() }
        XCTAssertEqual(looksOutOfSight, 0)
        XCTAssertEqual(nav.returned?.asksAssistant, false)
        isInFront = true
        nav.keepLooking()
        for _ in 0..<100 where nav.returned?.asksAssistant == false { await Task.yield() }
        XCTAssertEqual(nav.returned?.asksAssistant, true)
        withExtendedLifetime(host) {}
    }

    /// Nothing keeps the navigator of a window closed while it waits.
    func testAClosedWindowsWaitEndsWithIt() async throws {
        let a = linked("a"), levels = ScriptedLevels()
        weak var closed: AppNavigator?
        do {
            let nav = AppNavigator.seeing(levels)
            await nav.openWriting { a }.value
            await nav.openWriting(fromOutside: true) { self.asking(a) }.value
            XCTAssertTrue(nav.settle(), "It isn't waited for")
            closed = nav
        }
        for _ in 0..<100 where closed != nil { await Task.yield() }
        XCTAssertNil(closed)
    }

    /// The assistant comes up only once the writing is up, with nothing over it.
    func testAnAssistantIsAskedOnceItsWritingIsUp() async throws {
        let a = linked("a")
        for asScreen in [false, true] {
            let levels = ScriptedLevels(), nav = AppNavigator.seeing(levels)
            await nav.openWriting(asScreen: asScreen) { self.asking(a) }.value
            XCTAssertNil(nav.returned, "Its sheet has only been asked for")
            for _ in 0..<3 { XCTAssertTrue(nav.settle()) }
            XCTAssertNil(nav.returned, "Its view isn't up yet")
            levels.isMoving = true
            let host = show(a, in: nav)
            for _ in 0..<3 { XCTAssertTrue(nav.settle()) }
            XCTAssertNil(nav.returned, "It is sliding in")
            levels.isMoving = false
            XCTAssertFalse(nav.settle())
            let asked = nav.returned
            XCTAssertEqual(asked?.writing, a.open)
            XCTAssertEqual(asked?.asksAssistant, true)
            nav.settle()
            XCTAssertEqual(nav.returned, asked, "It is asked once")
            withExtendedLifetime(host) {}
        }
    }

    /// Two sheets of the writing's own close one after the other, with a still
    /// look before each has begun to slide.
    func testGoingBackForAnAssistantWaitsForWhatItClosed() async throws {
        let levels = ScriptedLevels(), nav = AppNavigator.seeing(levels), a = linked("a")
        await nav.openWriting { a }.value
        let host = show(a, in: nav)
        var over: AppNavigator.CoverHost? = showOver(host, in: nav, levels)
        await nav.openWriting { self.asking(a) }.value
        let back = nav.returned
        XCTAssertEqual(back?.asksAssistant, false, "The view closes its own sheets first")
        for isMoving in [false, true, false, true] {
            levels.isMoving = isMoving
            XCTAssertTrue(nav.settle())
            XCTAssertEqual(nav.returned, back)
        }
        withExtendedLifetime(over) {}
        over = nil
        levels.isMoving = false
        XCTAssertFalse(nav.settle())
        XCTAssertEqual(nav.returned?.asksAssistant, true)
        withExtendedLifetime(host) {}
    }

    /// The assistant doesn't come up later, over whatever the person went on to.
    func testAnAssistantIsNotAskedOnceThePersonHasMovedOn() async throws {
        let a = linked("a"), b = linked("b")
        let elsewhere: [(String, @MainActor (AppNavigator) async -> Void)] = [
            ("another tab", { $0.select(.library) }),
            ("a deck", { $0.openCover(Self.deck) }),
            ("a page", { $0.open(.search) }),
            ("another writing", { await $0.openWriting { b }.value }),
            ("a plain link to it", { await $0.openWriting { a }.value }),
        ]
        for (way, goes) in elsewhere {
            let nav = AppNavigator.seeing()
            await nav.openWriting { a }.value
            let sheet = nav.presented?.id
            var hosts = [show(a, in: nav)]
            await nav.openWriting { self.asking(a) }.value
            await goes(nav)
            // Then back to the writing, by a link that asks for nothing.
            nav.cover = nil
            await nav.openWriting { a }.value
            XCTAssertEqual(nav.presented?.item.writing, a.open, way)
            if nav.presented?.id != sheet { hosts.append(show(a, in: nav)) }
            await nav.looksAgain(3)
            XCTAssertNotEqual(nav.returned?.asksAssistant, true, way)
            withExtendedLifetime(hosts) {}
        }

        // A sheet or menu of the writing's own, still there at a second look.
        let levels = ScriptedLevels(), nav = AppNavigator.seeing(levels)
        await nav.openWriting { a }.value
        let host = show(a, in: nav)
        await nav.openWriting { self.asking(a) }.value
        var back = nav.returned
        levels.isCovered = true
        XCTAssertTrue(nav.settle())
        XCTAssertFalse(nav.settle(), "It would be asked for once that closes")
        levels.isCovered = false
        await nav.looksAgain(3)
        XCTAssertEqual(nav.returned, back, "The writing was told to close it, or asked")

        // The writing's sheet swiped down.
        await nav.openWriting { self.asking(a) }.value
        back = nav.returned
        nav.isPresented(try XCTUnwrap(nav.presented?.id)).wrappedValue = false
        XCTAssertFalse(nav.settle(), "It waits for a writing that has closed")
        XCTAssertEqual(nav.returned, back)

        // A form with something unsaved keeps the front, and is saved later.
        await nav.openWriting { a }.value
        let form = AppNavigator.Form(), again = show(a, in: nav), over = showOver(again, in: nav, levels)
        note(form, isUnsaved: true, at: again.position, in: nav, levels)
        await nav.openWriting { self.asking(a) }.value
        note(form, isUnsaved: false, at: again.position, in: nav, levels)
        await nav.looksAgain(3)
        XCTAssertEqual(nav.returned, back)
        withExtendedLifetime((host, over)) {}
    }

    /// What the writing's own view asks as it is about to show its assistant.
    func testAWritingsViewMayShowASheetOnlyWithNothingOverIt() async throws {
        final class Leaving: UIViewController { override var isBeingDismissed: Bool { true } }
        let a = linked("a"), leaving = Leaving()
        for asScreen in [false, true] {
            let levels = ScriptedLevels(), nav = AppNavigator.seeing(levels)
            await nav.openWriting(asScreen: asScreen) { a }.value
            XCTAssertFalse(nav.isUncovered(a.open), "Its view isn't up")
            let host = show(a, in: nav)
            XCTAssertTrue(nav.isUncovered(a.open))
            levels.isCovered = true
            XCTAssertFalse(nav.isUncovered(a.open), "Something is over it")
            levels.isCovered = false
            levels.isMoving = true
            XCTAssertFalse(nav.isUncovered(a.open), "Something is sliding")
            levels.isMoving = false
            XCTAssertTrue(nav.isUncovered(a.open))
            host.view = leaving.view
            XCTAssertFalse(nav.isUncovered(a.open), "Its view is closing")
            host.view = nil

            // UIKit shows the writing alone until it has caught up.
            let marks = [host] + nav.sheets.map(\.mark)
            nav.seen = { _ in .init(levels: [marks]) }
            XCTAssertTrue(nav.isUncovered(a.open))
            if asScreen {
                nav.cover = Self.deck
                XCTAssertFalse(nav.isUncovered(a.open), "A deck is on its way")
                nav.cover = nil
                nav.open(.search)
            } else {
                nav.present(.importedDecks)
            }
            XCTAssertFalse(nav.isUncovered(a.open), "Another is on its way")
            nav.pop()
            XCTAssertTrue(nav.isUncovered(a.open))
            nav.pop()
            XCTAssertFalse(nav.isUncovered(a.open), "It has been closed")
        }
    }

    /// A sheet that takes another's place can be refused as that one closes.
    func testAWritingRefusedInPlaceOfAnotherSheetIsAskedForAgain() async throws {
        let a = linked("a")
        for writing in [a, asking(a)] {
            let levels = ScriptedLevels(), nav = AppNavigator.seeing(levels)
            nav.present(.article(.init(moduleID: "d", key: "a")))
            nav.settle()
            levels.missing = { $0.item.writing != nil }
            await nav.openWriting { writing }.value
            nav.settle()
            nav.settle()
            XCTAssertNil(nav.presented, "It was refused")
            levels.missing = { _ in false }
            await nav.looksAgain()
            XCTAssertEqual(nav.presented?.item.writing, a.open)
            let host = show(a, in: nav)
            nav.settle()
            XCTAssertEqual(nav.returned?.asksAssistant, writing.opensAssistant ? true : nil)
            nav.select(.today)
            withExtendedLifetime(host) {}
        }
    }

    func testAFilesLinkToAWritingStaysInItsWindow() throws {
        let nav = AppNavigator()
        var opened: [URL] = []
        let writing = try XCTUnwrap(URL(string: "lampbible://writing/a")), page = try XCTUnwrap(URL(string: "https://example.org"))
        for url in [writing, page] { WritingDocumentPage.follow(url, in: [.init(nav)]) { opened.append($0) } }
        XCTAssertEqual(opened, [page])
        XCTAssertNotNil(nav.writingLoad)
        WritingDocumentPage.follow(writing, in: []) { opened.append($0) }
        XCTAssertEqual(opened, [page, writing])
        nav.select(.today)
    }

    /// The reader nearest it, as a full-screen book's own, and this window
    /// for anything else.
    func testAFilesLinkToAVerseOrAReadingStaysInItsWindow() async throws {
        let window = AppNavigator.seeing(), book = AppNavigator.seeing()
        window.belongs { _ in true }
        let verse = try XCTUnwrap(URL(string: "lampbible://verse/19003000"))
        await WritingDocumentPage.follow(verse, in: [.init(window), .init(book)]) { XCTFail("\($0) left the app") }?.value
        XCTAssertTrue(window.path.isEmpty)
        guard case .passage(let passage) = book.path.last else { return XCTFail("No reader opened") }
        XCTAssertEqual(passage.verseID, 19_003_000)

        let links = DeepLinkManager.shared
        let reading = try XCTUnwrap(URL(string: "lampbible://reading/45005020"))
        WritingDocumentPage.follow(reading, in: [.init(window), .init(book)]) { XCTFail("\($0) left the app") }
        XCTAssertEqual(links.arrival?.scene, window.scene)
        XCTAssertEqual(links.takeArrival(for: window), .reader)
        links.clearPending()
    }

    /// A page of the path is under a sheet of its own, with typing in it.
    func testAPageDoesNotOpenUnderSomethingUnsaved() async throws {
        let levels = ScriptedLevels(), nav = AppNavigator.seeing(levels), form = AppNavigator.Form()
        let a = linked("a"), b = linked("b")
        await nav.openWriting { a }.value
        let host = show(a, in: nav)
        note(form, isUnsaved: true, at: host.position, in: nav, levels)
        var loads = 0
        await nav.openWriting(asScreen: true) {
            loads += 1
            return b
        }.value
        await nav.looksAgain(3)
        XCTAssertEqual(nav.presented?.item.writing, a.open)
        XCTAssertEqual(loads, 1, "It is read again only once it can open")
        note(form, isUnsaved: false, at: host.position, in: nav, levels)
        await nav.looksAgain()
        XCTAssertNil(nav.presented)
        XCTAssertEqual(nav.path.last?.writing, b.open)
    }

    /// A reader that goes knows whether a link's has taken its place, at a
    /// verse: not one gone back from, covered, or opened with no verse.
    func testAReaderKnowsALinksReaderInItsPlace() {
        let nav = AppNavigator()
        let own = AppNavigator.Screen.passage(.init(verseID: 1_002_005)), link = AppNavigator.Screen.passage(.init(verseID: 1_002_005))
        nav.open(own)
        XCTAssertFalse(nav.hasVerseLink(inPlaceOf: own))
        nav.open(.search)
        XCTAssertFalse(nav.hasVerseLink(inPlaceOf: own), "Covered")
        nav.open(link)
        XCTAssertTrue(nav.hasVerseLink(inPlaceOf: own), "The same verse, linked again")
        XCTAssertFalse(nav.hasVerseLink(inPlaceOf: nil))
        nav.open(.search)
        XCTAssertEqual(nav.path, [link, .search])
        XCTAssertFalse(nav.hasVerseLink(inPlaceOf: .search), "Over the link's, not replaced by it")
        nav.open(.passage(.init()))
        XCTAssertFalse(nav.hasVerseLink(inPlaceOf: own), "It opens at the place left")
        nav.stack(for: nav.selectedTab).wrappedValue = []
        XCTAssertFalse(nav.hasVerseLink(inPlaceOf: own), "Gone back from")
    }

    /// A passage takes the place of the reader, and of a form over it.
    func testAVerseLinkWaitsForSomethingUnsaved() async throws {
        let levels = ScriptedLevels(), nav = AppNavigator.seeing(levels), form = AppNavigator.Form()
        let first = AppNavigator.Screen.passage(.init(verseID: 43_003_016)), next = AppNavigator.Screen.passage(.init(verseID: 1_001_001))
        nav.open(first)
        XCTAssertEqual(nav.path, [first])
        var position = AppNavigator.Position(nav)
        position.page = first
        note(form, isUnsaved: true, at: position, in: nav, levels)
        nav.open(next)
        await nav.looksAgain()
        XCTAssertEqual(nav.path, [first], "The form went with its reader")
        note(form, isUnsaved: false, at: position, in: nav, levels)
        await nav.looksAgain()
        XCTAssertEqual(nav.path, [next])

        // One half pulled down says it is leaving, and can still stay.
        final class Leaving: UIViewController { override var isBeingDismissed: Bool { true } }
        let leaving = Leaving()
        position.page = next
        note(form, isUnsaved: true, at: position, in: nav, levels)
        form.view = leaving.view
        levels.isMoving = true
        nav.open(first)
        await nav.looksAgain()
        XCTAssertEqual(nav.path, [next], "The form went while it was being pulled")
        form.view = nil
        levels.isMoving = false
        await nav.looksAgain()
        XCTAssertEqual(nav.path, [next], "It stayed, and was closed")
        note(form, isUnsaved: false, at: position, in: nav, levels)
        await nav.looksAgain()
        XCTAssertEqual(nav.path, [first])

        // Going elsewhere meanwhile gives it up, a page of Settings too.
        for goElsewhere in [
            { nav.select(.library) }, { nav.stack(for: .settings).wrappedValue = [.settingsPage(.modules)] },
            { nav.pop() }, { nav.present(.importedDecks) },
        ] {
            nav.select(.settings)
            note(form, isUnsaved: true, at: AppNavigator.Position(nav), in: nav, levels)
            nav.open(next)
            goElsewhere()
            note(form, isUnsaved: false, at: AppNavigator.Position(nav), in: nav, levels)
            await nav.looksAgain()
            XCTAssertTrue(nav.path.isEmpty)
        }
        withExtendedLifetime(leaving) {}
    }

    /// Every route to a page that takes others' place.
    private static let routes: [(AppNavigator) -> Void] = [
        { $0.open(.passage(.init(verseID: 1_001_001))) }, { $0.open(.search) }, { $0.openReader() },
    ]

    private static func isReader(_ path: [AppNavigator.Screen]) -> Bool {
        if case .passage = path.last { path.count == 1 } else { false }
    }

    /// The form is on the page, in a sheet of the page's, in the article a
    /// link opened over them, or in a sheet over that.
    func testAPageWaitsForAnythingUnsaved() async throws {
        for route in Self.routes {
            for lookups in [0, 2] {
                for level in 0...(lookups + 2) {
                    let nav = AppNavigator.seeing(), form = AppNavigator.Form()
                    nav.open(.passage(.init(verseID: 43_003_016)))
                    nav.open(.plans)
                    nav.present(.article(.init(moduleID: "d", key: "a")))
                    let article = try XCTUnwrap(nav.presented)
                    nav.seen = { marks in
                        var levels: [[AppNavigator.Mark]] = Array(repeating: [], count: lookups + 3)
                        levels[lookups + 1] = marks.filter { $0 === article.mark }
                        levels[level] += marks.filter { $0 === form }
                        return .init(levels: levels)
                    }
                    var position = AppNavigator.Position(nav)
                    position.page = .plans
                    if level > lookups { position.sheet = article.id }
                    nav.note(form, isUnsaved: true, at: position)
                    let before = nav.path
                    route(nav)
                    await nav.looksAgain(3)
                    XCTAssertEqual(nav.path, before, "What is on level \(level) went, over \(lookups)")
                    XCTAssertEqual(nav.presented?.id, article.id, "Nothing closes while it waits")
                    nav.note(form, isUnsaved: false, at: position)
                    await nav.looksAgain()
                    XCTAssertNotEqual(nav.path, before, "The tap did nothing")
                    XCTAssertNil(nav.presented)
                }
            }
        }
    }

    /// Unchecked or not, and a tab's own, which no page can close.
    func testAPageAsksNothingOfTheSheetsOverIt() async throws {
        for (page, isChecked) in [(AppNavigator.Screen.writings, false), (.writings, true), (nil, false), (nil, true)] {
            for route in Self.routes {
                let levels = ScriptedLevels(), nav = AppNavigator.seeing(levels), filter = AppNavigator.CoverHost()
                if let page { nav.open(page) }
                filter.position = .init(nav)
                filter.position.page = page
                filter.isChecked = isChecked
                nav.coverAppeared(filter)
                levels.own = [{ filter }]
                nav.present(.article(.init(moduleID: "d", key: "a")))
                nav.settle()
                let before = nav.path
                route(nav)
                XCTAssertNotEqual(nav.path, before, "The link did nothing")
                XCTAssertNil(nav.presented)
                XCTAssertFalse(nav.settle(), "It still waits")
            }
        }
    }

    /// Whatever waits, and however often it is held.
    func testAWaitIsToldOfOnce() async throws {
        let routes = Self.routes + [{ nav in nav.openWriting(asScreen: true) { self.linked("a") } }]
        for route in routes {
            let levels = ScriptedLevels(), nav = AppNavigator.seeing(levels), form = AppNavigator.Form()
            var told = 0
            nav.tell = { answered in told += 1; answered(true) }
            nav.open(.passage(.init(verseID: 43_003_016)))
            nav.open(.plans)
            let before = nav.path
            note(form, isUnsaved: true, at: .init(nav), in: nav, levels)
            for count in 1...2 {
                route(nav)
                await nav.writingLoad?.value
                XCTAssertEqual(told, count - 1, "It may open at the first look")
                nav.settle()
                XCTAssertEqual(told, count)
                await nav.looksAgain(3)
                XCTAssertEqual(told, count, "Told again of one tap")
            }
            note(form, isUnsaved: false, at: .init(nav), in: nav, levels)
            await nav.looksAgain()
            XCTAssertNotEqual(nav.path, before)
            XCTAssertFalse(nav.settle())
            XCTAssertEqual(told, 2)
        }

        // A link under an alert, covered again as it is read again.
        let levels = ScriptedLevels(), nav = AppNavigator.seeing(levels)
        var told = 0, loads = 0
        nav.tell = { answered in told += 1; answered(true) }
        levels.isCovered = true
        await nav.openWriting { loads += 1; levels.isCovered = loads < 3; return self.linked("a") }.value
        for _ in 0..<2 {
            await nav.looksAgain(3)
            XCTAssertEqual(told, 1)
            levels.isCovered = false
            await nav.looksAgain()
        }
        XCTAssertEqual(loads, 3)
        XCTAssertNotNil(nav.presented)
        XCTAssertEqual(told, 1)
    }

    /// Saving ends the wait by itself, unless it fails.
    func testNothingIsToldWhileAFormSaves() async throws {
        for route in Self.routes {
            for fails in [true, false] {
                let levels = ScriptedLevels(), nav = AppNavigator.seeing(levels), form = AppNavigator.Form(), other = AppNavigator.Form()
                var told = 0
                nav.tell = { _ in told += 1 }
                nav.open(.passage(.init(verseID: 43_003_016)))
                nav.open(.plans)
                let before = nav.path
                note(other, isUnsaved: true, at: .init(nav), in: nav, levels)
                note(form, isUnsaved: true, at: .init(nav), in: nav, levels)
                nav.note(form, isUnsaved: true, isSaving: true, at: .init(nav))
                route(nav)
                await nav.looksAgain(3)
                XCTAssertEqual(told, 0)
                XCTAssertEqual(nav.path, before, "A form that saves holds a page like any other")
                note(other, isUnsaved: false, at: .init(nav), in: nav, levels)
                XCTAssertTrue(nav.settle())
                XCTAssertEqual(nav.path, before)
                nav.note(form, isUnsaved: fails, at: .init(nav))
                await nav.looksAgain()
                XCTAssertEqual(told, fails ? 1 : 0)
                XCTAssertEqual(nav.path == before, fails)
            }
        }
    }

    /// Notes that couldn't be saved are asked about in a window of its own,
    /// which no look at this one sees.
    func testNothingIsToldUnderAnAlertInAWindowOfItsOwn() async throws {
        let nav = AppNavigator(), form = AppNavigator.Form(), shown = Hosted(Text("Page").navigates(with: nav))
        defer { shown.close() }
        var told = 0
        nav.tell = { answered in told += 1; answered(true) }
        try await shown.eventually("the page") { nav.look()?.levels.count == 1 }
        nav.open(.plans)
        nav.note(form, isUnsaved: true, at: .init(nav))
        TopAlert(title: "Question", message: "", buttons: [("Answer", .default, {})]).show()
        nav.open(.search)
        try await Task.sleep(for: .seconds(1))
        XCTAssertEqual(told, 0)
        try await shown.choose("Answer")
        try await shown.eventually("the notice") { told == 1 }
        XCTAssertEqual(nav.path, [.plans], "Something is still unsaved")
        nav.note(form, isUnsaved: false, at: .init(nav))
        try await shown.eventually("the link") { nav.path.last == .search }
        XCTAssertEqual(told, 1)
    }

    /// Nothing but the looks says that a save has failed.
    func testASaveThatFailsIsToldOfByTheNextLook() async throws {
        let levels = ScriptedLevels(), nav = AppNavigator.seeing(levels), form = AppNavigator.Form()
        nav.open(.plans)
        note(form, isUnsaved: true, at: .init(nav), in: nav, levels)
        nav.note(form, isUnsaved: true, isSaving: true, at: .init(nav))
        var pauses = 0
        nav.pause = {
            pauses += 1
            if pauses == 4 { nav.note(form, isUnsaved: true, at: .init(nav)) }
        }
        let told = expectation(description: "It is told")
        nav.tell = { answered in
            XCTAssertEqual(pauses, 4)
            answered(false)
            told.fulfill()
        }
        nav.open(.search)
        await fulfillment(of: [told], timeout: 20)
        XCTAssertFalse(nav.settle())
    }

    func testNothingIsToldWhileASheetIsOnItsWay() async throws {
        let levels = ScriptedLevels(), nav = AppNavigator.seeing(levels), form = AppNavigator.Form()
        var told = 0
        nav.tell = { _ in told += 1 }
        nav.open(.plans)
        note(form, isUnsaved: true, at: .init(nav), in: nav, levels)
        nav.present(.importedDecks)
        levels.missing = { _ in true }
        nav.open(.search)
        nav.settle()
        XCTAssertNotNil(nav.presented)
        XCTAssertEqual(told, 0, "The sheet asked for isn't up")
        levels.missing = { _ in false }
        levels.isMoving = true
        await nav.looksAgain(3)
        XCTAssertEqual(told, 0, "It is sliding in")
        levels.isMoving = false
        nav.settle()
        XCTAssertEqual(told, 1)
    }

    /// While the notice is up nothing opens behind it and no other joins it,
    /// so its answer is for what waits by then.
    func testANoticesAnswerIsForWhatWaits() async throws {
        for (tapsAgain, opens) in [(false, true), (false, false), (true, true), (true, false)] {
            let levels = ScriptedLevels(), nav = AppNavigator.seeing(levels), form = AppNavigator.Form()
            var answers: [(Bool) -> Void] = []
            nav.tell = { answers.append($0) }
            nav.open(.plans)
            note(form, isUnsaved: true, at: .init(nav), in: nav, levels)
            nav.open(.search)
            nav.settle()
            if tapsAgain { nav.open(.decks) }
            await nav.looksAgain(3)
            XCTAssertEqual(answers.count, 1, "Another notice waits behind it")
            note(form, isUnsaved: false, at: .init(nav), in: nav, levels)
            XCTAssertTrue(nav.settle())
            XCTAssertEqual(nav.path, [.plans], "It opened behind the notice")
            answers[0](opens)
            await nav.looksAgain(2)
            XCTAssertEqual(nav.path, opens ? [.plans, tapsAgain ? .decks : .search] : [.plans])
            XCTAssertFalse(nav.settle(), "It still waits")

            // Told of again only for a new tap, and once what it was told of is answered.
            note(form, isUnsaved: true, at: .init(nav), in: nav, levels)
            nav.open(.bibles)
            nav.settle()
            XCTAssertEqual(answers.count, 2)
            nav.open(.commentaries)
            answers[1](true)
            await nav.looksAgain(3)
            XCTAssertEqual(answers.count, 2, "Told again of what the notice was up for")
        }
    }

    /// With nothing unsaved a tap doesn't even look, so nothing it can't see
    /// holds it up.
    func testAPageDoesNotWaitForWhatIsSliding() async throws {
        for route in Self.routes {
            let levels = ScriptedLevels(), nav = AppNavigator.seeing(levels), form = AppNavigator.Form()
            nav.open(.plans)
            note(form, isUnsaved: true, at: .init(nav), in: nav, levels)
            note(form, isUnsaved: false, at: .init(nav), in: nav, levels)
            levels.isMoving = true
            let before = nav.path, looks = levels.looks
            route(nav)
            XCTAssertNotEqual(nav.path, before)
            XCTAssertEqual(levels.looks, looks)
        }
    }

    /// With nothing in the way it opens there and then: over the page, a sheet
    /// of the page's that may close, and a preview over the article.
    func testATappedPassageOpensAtOnce() async throws {
        for tap in [Self.routes[0], Self.routes[2]] {
            for hasSheet in [false, true] {
                let levels = ScriptedLevels(), nav = AppNavigator.seeing(levels)
                nav.open(.passage(.init(verseID: 43_003_016)))
                nav.open(.writings)
                let sheet = AppNavigator.CoverHost(), preview = AppNavigator.CoverHost()
                sheet.position = .init(nav)
                sheet.position.page = .writings
                nav.coverAppeared(sheet)
                if hasSheet { levels.own = [{ sheet }] } else { levels.gone = [sheet] }
                nav.present(.article(.init(moduleID: "d", key: "a")))
                let article = try XCTUnwrap(nav.presented?.id)
                preview.position = .init(nav)
                preview.position.sheet = article
                preview.isChecked = false
                nav.coverAppeared(preview)
                levels.own.append { preview }
                tap(nav)
                XCTAssertTrue(Self.isReader(nav.path))
                XCTAssertNil(nav.presented)
                XCTAssertFalse(nav.settle(), "It still waits")
            }
        }
    }

    /// A sheet closed as the verse in it is tapped is on screen a moment more.
    func testAPassageOpensAtOnceFromASheetThatIsClosing() async throws {
        let nav = AppNavigator.untelling(), page = Page.Shown(), shown = Hosted(Page(shown: page, kind: .checked).navigates(with: nav))
        defer { shown.close() }
        func up(_ count: Int) -> Bool { nav.look()?.isMoving == false && nav.look()?.levels.count == count }
        try await shown.eventually("the page") { up(1) }
        nav.present(.importedDecks)
        try await shown.eventually("the first sheet") { up(2) }
        let first = try XCTUnwrap(nav.presented?.id)
        nav.isPresented(first).wrappedValue = false
        XCTAssertEqual(nav.look()?.levels.count, 2)
        nav.open(.passage(.init(verseID: 1_001_001)))
        XCTAssertTrue(Self.isReader(nav.path))
    }

    /// The reader in a full-screen book, whose sheet the book shows.
    func testABooksReaderSpeaksOnlyForWhatIsOverIt() async throws {
        let levels = ScriptedLevels(), window = AppNavigator.seeing(levels), reader = AppNavigator(), a = linked("a")
        window.open(.writing(.init(linked: a)))
        let writing = show(a, in: window), readers = AppNavigator.CoverHost(), books = AppNavigator.CoverHost()
        readers.position = .init(reader)
        books.position = .init(window)
        books.position.page = window.path.last
        books.isChecked = false
        reader.coverAppeared(readers)
        window.coverAppeared(books)
        window.seen = { marks in .init(levels: [marks.filter { $0 === writing }, marks.filter { $0 === readers || $0 === books }]) }
        await window.openWriting { a }.value
        XCTAssertNil(window.returned, "The reader's word closed the book's sheet")
        books.isChecked = true
        await window.looksAgain()
        XCTAssertEqual(window.returned?.writing, a.open)

        // The book's word is good for what is over the reader.
        let root = AppNavigator.Mark()
        reader.pause = { try? await Task.sleep(for: .seconds(60)) }
        reader.isRoot(on: root, in: window)
        reader.seen = { marks in .init(levels: [[], marks.filter { $0 === books }]) }
        for isChecked in [false, true] {
            books.isChecked = isChecked
            await reader.openWriting(asScreen: true) { a }.value
            XCTAssertEqual(reader.path.last?.writing, isChecked ? a.open : nil)
        }
        withExtendedLifetime((writing, root)) {}
    }

    /// The same on screen: a sheet the reader in a book's sheet shows, whose
    /// host is the window's.
    func testAWritingsPageClosesOnlyACheckedSheetOverABooksReader() async throws {
        struct Book: View {
            let reader: AppNavigator, page: Page.Shown, kind: Page.Sheet
            var body: some View {
                Text("Book").lampSheet(isPresented: .constant(true)) { Page(shown: page, kind: kind).navigates(with: reader) }
            }
        }
        for kind in [Page.Sheet.checked, .unchecked] {
            let window = AppNavigator.untelling(), reader = AppNavigator.untelling(), page = Page.Shown()
            let shown = Hosted(Book(reader: reader, page: page, kind: kind).navigates(with: window))
            defer { shown.close() }
            func up(_ count: Int) -> Bool { reader.look()?.isMoving == false && reader.look()?.levels.count == count }
            try await shown.eventually("the reader") { up(1) }
            page.sheet = true
            try await shown.eventually("its sheet") { up(2) }
            await reader.openWriting(asScreen: true) { self.linked("a") }.value
            XCTAssertEqual(reader.path.last?.writing != nil, kind == .checked, "\(kind)")
        }
    }

    /// Something of a view's own over a page, which says it survives links.
    private struct Page: View {
        final class Shown: ObservableObject {
            @Published var sheet = false
            @Published var alert = false
        }

        private struct Form: View {
            @State private var text = ""
            var body: some View { TextField("Words", text: $text) }
        }

        enum Sheet: CaseIterable { case checked, checkedPage, unchecked, raw }

        @ObservedObject var shown: Shown
        var kind = Sheet.checked

        var body: some View {
            Text("Page")
                .alert("Alert", isPresented: $shown.alert) { Button("OK") {} }
                .lampSheet(isPresented: lamps(true)) {
                    switch kind {
                    case .checked: Form().opensLinksOver()
                    case .checkedPage:
                        NavigationStack(path: .constant([1])) {
                            Text("List").navigationDestination(for: Int.self) { _ in Form().opensLinksOver() }
                        }
                    case .unchecked, .raw: Form()
                    }
                }
                .sheet(isPresented: lamps(false)) { Text("Sheet") }
        }

        private func lamps(_ isLamps: Bool) -> Binding<Bool> {
            Binding(get: { shown.sheet && (kind != .raw) == isLamps }, set: { if !$0, (kind != .raw) == isLamps { shown.sheet = false } })
        }
    }

    func testALinkOpensOverASheetAndLeavesWhatIsTypedInIt() async throws {
        for kind in [Page.Sheet.checked, .checkedPage, .unchecked] {
            let nav = AppNavigator.untelling(), page = Page.Shown(), shown = Hosted(Page(shown: page, kind: kind).navigates(with: nav))
            defer { shown.close() }
            // As upright, however the simulator was left.
            shown.window.traitOverrides.verticalSizeClass = .regular
            func up(_ count: Int) -> Bool { nav.look()?.isMoving == false && nav.look()?.levels.count == count }
            func field() -> UITextField? { shown.find(UITextField.self, in: shown.window.rootViewController?.presentedViewController?.view) }
            page.sheet = true
            try await shown.eventually("the sheet") { up(2) && field() != nil }
            field()?.insertText("Typed")
            nav.present(.importedDecks)
            try await shown.eventually("the link") { up(3) }
            XCTAssertFalse(nav.settle())
            nav.pop()
            try await shown.eventually("the sheet again") { up(2) }
            XCTAssertEqual(field()?.text, "Typed", "\(kind)")
        }
    }

    /// The same with the window as low as an iPhone's held sideways.
    func testALowWindowTakesALinkOverOnlyACheckedSheet() async throws {
        for kind in [Page.Sheet.checked, .checkedPage, .unchecked] {
            let nav = AppNavigator.untelling(), page = Page.Shown(), shown = Hosted(Page(shown: page, kind: kind).navigates(with: nav))
            defer { shown.close() }
            shown.window.traitOverrides.verticalSizeClass = .compact
            func up(_ count: Int) -> Bool { nav.look()?.isMoving == false && nav.look()?.levels.count == count }
            try await shown.eventually("the page") { up(1) && nav.look()?.sheetsHide == true }
            page.sheet = true
            try await shown.eventually("the sheet") { up(2) }
            nav.present(.importedDecks)
            guard kind == .unchecked else {
                XCTAssertNotNil(nav.presented?.host, "\(kind)")
                try await shown.eventually("the link") { up(3) }
                continue
            }
            XCTAssertNil(nav.presented)
            shown.window.traitOverrides.verticalSizeClass = .regular
            try await shown.eventually("the link, once it's upright") { up(3) }
        }
    }

    func testALinkOpensOnceAnAlertOrASheetWithNoHostHasGone() async throws {
        for isAlert in [true, false] {
            let nav = AppNavigator(), page = Page.Shown()
            let shown = Hosted(Page(shown: page, kind: .raw).navigates(with: nav))
            defer { shown.close() }
            func up(_ count: Int) -> Bool { nav.look()?.isMoving == false && nav.look()?.levels.count == count }
            try await shown.eventually("the page") { up(1) }
            if isAlert { page.alert = true } else { page.sheet = true }
            try await shown.eventually("what is over it") { up(2) }
            var looks = 0, told = 0
            nav.tell = { answered in told += 1; answered(true) }
            let pause = nav.pause
            nav.pause = { looks += 1; await pause() }
            nav.present(.importedDecks)
            try await shown.eventually("a few looks") { looks > 3 }
            XCTAssertNil(nav.presented)
            XCTAssertTrue(up(2), "It closed for the link")
            XCTAssertEqual(told, isAlert ? 0 : 1, "An alert says itself what it waits for")
            if isAlert { page.alert = false } else { page.sheet = false }
            try await shown.eventually("the link") { nav.presented != nil && up(2) }
        }
    }

    /// A host that shows nothing, as one the system refused.
    func testASheetTheSystemRefusedOpensWhereItCan() async throws {
        let nav = AppNavigator.untelling(), page = Page.Shown(), host = AppNavigator.CoverHost()
        host.position = .init(nav)
        let shown = Hosted(Page(shown: page).background { Marker(mark: host) }.navigates(with: nav))
        defer { shown.close() }
        try await shown.eventually("the page") { nav.look()?.levels.count == 1 }
        nav.coverAppeared(host)
        nav.present(.importedDecks)
        let refused = nav.presented
        XCTAssertEqual(refused?.host, host.id)
        try await shown.eventually("another try") { nav.presented?.id != refused?.id }
        nav.coverRemoved(host.id)
        try await shown.eventually("the link") { nav.presented != nil && nav.look()?.levels.count == 2 }
        XCTAssertNil(nav.presented?.host)
    }

    /// What is open, what opens over it, and the steps Back then offers.
    func testBackGoesOneLevelAtATimeOnEveryRoute() {
        let reader = AppNavigator.Screen.passage(.init(verseID: 43_011_001))
        let next = AppNavigator.Screen.passage(.init(verseID: 1_001_001))
        let book = AppNavigator.Screen.book(LampExactID("a")), other = AppNavigator.Screen.book(LampExactID("b"))
        let entry = AppNavigator.Screen.dictionaryEntry(.init(moduleID: "d", key: "a"))
        let link = AppNavigator.Screen.dictionaryEntry(.init(moduleID: "d", key: "b"))
        let piece = Devotional(meta: .init(id: "w", title: "On grace", created: 1, lastModified: 1))
        let writing = AppNavigator.Screen.writing(.init(linked: LinkedWriting(devotional: piece, moduleId: "m")))
        let list = "Dictionaries & Lexicons"
        let routes: [(name: String, opened: [AppNavigator.Screen], path: [AppNavigator.Screen], back: [String])] = [
            ("A place", [.books], [.books], ["Library"]),
            ("A book from the list", [.books, book], [.books, book], ["Books", "Library"]),
            ("A book from Continue", [book], [book], ["Library"]),
            ("A writing from the list", [.writings, writing], [.writings, writing], ["Writing", "Library"]),
            ("An entry from the list", [.dictionaries, entry], [.dictionaries, entry], [list, "Library"]),
            ("An entry's link to another", [.dictionaries, entry, link], [.dictionaries, link], [list, "Library"]),
            ("An entry's link to a book", [.dictionaries, entry, book], [.dictionaries, entry, book], ["Entry", list, "Library"]),
            ("A book after another", [.books, book, other], [.books, other], ["Books", "Library"]),
            ("A book's link to an entry, and its link to another book", [.books, book, entry, other], [.books, other],
             ["Books", "Library"]),
            ("The list again", [.books, book, .books], [.books], ["Library"]),
            ("Decks from Writing", [.writings, .decks], [.writings, .decks], ["Writing", "Library"]),
            ("A book from Search", [.search, book], [.search, book], ["Search", "Library"]),
            ("A book from Modules", [.modules(nil), book], [.modules(nil), book], ["Modules", "Library"]),
            ("A passage", [.books, book, reader], [reader], ["Library"]),
            ("Another passage", [reader, .dictionaries, entry, next], [next], ["Library"]),
            ("A place over the reader", [reader, .dictionaries], [reader, .dictionaries], ["John 11", "Library"]),
            ("An entry over the reader", [reader, .dictionaries, entry], [reader, .dictionaries, entry],
             [list, "John 11", "Library"]),
            ("A–Z from an entry over the reader", [reader, entry, .dictionaries], [reader, .dictionaries],
             ["John 11", "Library"]),
            ("A pinned writing over the reader", [reader, writing], [reader, writing], ["John 11", "Library"])
        ]
        for route in routes {
            let nav = AppNavigator()
            nav.select(.library)
            for (index, screen) in route.opened.enumerated() {
                // A value link writes the path itself. Both must agree.
                if index.isMultiple(of: 2) { nav.stack.append(screen) } else { nav.open(screen) }
            }
            XCTAssertEqual(nav.path, route.path, route.name)
            XCTAssertEqual(nav.backList.map(\.displayName), route.back, route.name)
            for depth in route.path.indices.reversed() {
                nav.pop()
                XCTAssertEqual(nav.path, Array(route.path.prefix(depth)), route.name)
            }
            XCTAssertEqual(nav.selectedTab, .library)
            XCTAssertTrue(nav.backList.isEmpty, route.name)
        }
    }

    func testEveryStepOfTheBackMenuLeadsWhereItSays() {
        let entry = AppNavigator.Screen.dictionaryEntry(.init(moduleID: "d", key: "a"))
        let whole: [AppNavigator.Screen] = [.passage(.init(verseID: 43_011_001)), .dictionaries, entry]
        for steps in 0..<3 {
            let nav = AppNavigator()
            for screen in whole { nav.open(screen) }
            nav.pop(to: nav.backList[steps])
            XCTAssertEqual(nav.path, Array(whole.prefix(2 - steps)))
        }
    }

    func testSettingsPageIsAStepLikeAnyOther() {
        let nav = AppNavigator()
        nav.select(.settings)
        let settings = nav.stack(for: .settings)
        settings.wrappedValue.append(.settingsPage(.modules))
        XCTAssertEqual(nav.backList.map(\.displayName), ["Settings"])
        let book = AppNavigator.Screen.book(LampExactID("a"))
        nav.open(book)
        XCTAssertEqual(nav.backList.map(\.displayName), ["Modules", "Settings"])
        nav.pop(to: nav.backList[0])
        XCTAssertEqual(settings.wrappedValue, [.settingsPage(.modules)])
        nav.open(book)
        nav.pop(to: nav.backList[1])
        XCTAssertTrue(settings.wrappedValue.isEmpty)
        XCTAssertEqual(nav.selectedTab, .settings)
    }

    func testOpeningAPassageReplacesTheWholePath() {
        let nav = AppNavigator()
        let first = AppNavigator.Screen.passage(.init(verseID: 43_010_001))
        let next = AppNavigator.Screen.passage(.init(verseID: 43_011_001))
        nav.open(first)
        nav.open(.books)
        nav.open(next)
        XCTAssertEqual(nav.path, [next])
        nav.popToRoot()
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
        XCTAssertEqual(passage.readingID, LampExactID("reading"))
    }

    /// Two plans start a reading at the same verse, and one of them two on
    /// one day. A widget's link opens, and so marks read, the one tapped.
    func testAWidgetsLinkOpensTheReadingOfItsOwnPlan() throws {
        func reading(_ id: String, _ ev: Int) -> ReadingMetaData {
            ReadingMetaData(id: id, index: 0, readingTime: 1, description: "John 11", genre: "",
                            sv: 43_011_001, ev: ev, chapterVerseCounts: [57])
        }
        let first = "M\u{2019}Cheyne", second = "a+b & c=1?external=1#%2F/\u{e9}e\u{301}"
        let plans = [
            PlanWithReadings(id: first, name: "", readings: [reading("\(first)_1_0_2026", 43_011_057)]),
            PlanWithReadings(id: second, name: "", readings: [
                reading("\(second)_1_0_2026", 43_011_016), reading("\(second)_1_1_2026", 43_011_057)
            ])
        ]
        // One Lamp knows of that isn't on this device.
        let absent = try XCTUnwrap(externalBibleApps.first { $0.application != nil && !$0.isInstalled }).name
        var external = "None"
        let links = DeepLinkManager(externalBible: { external })
        func opened(_ url: URL) throws -> AppNavigator.Passage {
            let nav = AppNavigator.seeing(), scene = UUID().uuidString
            nav.belongs(to: .init(scene: scene, isInFront: { true }, bringForward: { _ in true }))
            links.handleURL(url, scene: scene)
            links.openArrival(in: nav)
            guard case .passage(let passage) = nav.path.last else { throw CocoaError(.featureUnsupported) }
            XCTAssertTrue(passage.planMode)
            XCTAssertEqual(passage.verseID, 43_011_001)
            return passage
        }
        func chosen(_ passage: AppNavigator.Passage, in plans: [PlanWithReadings]) -> String? {
            let reader = SplitReaderView(passage, today: .constant(Date()))
            XCTAssertEqual(reader.initialVerseId, passage.verseID)
            XCTAssertEqual(reader.initialToolbarMode, .plan)
            return ReaderView.planReading(at: 43_011_001, of: reader.initialReading, in: plans)
                .map { plans[$0.plan].readings[$0.reading].id }
        }
        for plan in plans {
            for reading in plan.readings {
                let shown = WidgetReading(reading, planID: plan.id, isCompleted: false)
                let kept = try JSONDecoder().decode(WidgetReading.self, from: JSONEncoder().encode(shown))
                XCTAssertEqual(chosen(try opened(XCTUnwrap(kept.deepLinkURL)), in: plans), reading.id)

                let outside = try XCTUnwrap(kept.externalAppDeepLinkURL)
                guard case .reading(43_011_001, reading.ev, true) = LampbibleURL.parse(outside) else {
                    return XCTFail("Doesn't open in another app: \(outside)")
                }
                for app in ["None", absent] {
                    external = app
                    XCTAssertEqual(chosen(try opened(outside), in: plans), reading.id, app)
                }
                guard case .reading(_, _, false)? = kept.deepLinkURL.flatMap(LampbibleURL.parse) else { return XCTFail() }
            }
        }

        // The next day, or with the plan no longer followed.
        let gone = try opened(XCTUnwrap(WidgetReading(plans[1].readings[0], planID: second, isCompleted: false).deepLinkURL))
        XCTAssertNil(chosen(gone, in: [plans[0]]), "Another plan's reading stays unread")
        XCTAssertFalse(ReaderView.opensInPlanMode(at: gone.verseID, of: gone.reading, in: [plans[0]]))
        XCTAssertTrue(ReaderView.opensInPlanMode(at: gone.verseID, of: gone.reading, in: plans))
        // Its plan has others at that verse, none of them the one tapped.
        let other = PlanReadingLink(planID: second, readingID: "\(second)_9_1_2026")
        XCTAssertNil(ReaderView.planReading(at: 43_011_001, of: other, in: plans))
        XCTAssertFalse(ReaderView.opensInPlanMode(at: 43_011_001, of: other, in: plans))
        let planOnly = PlanReadingLink(planID: second, readingID: nil)
        XCTAssertEqual(ReaderView.planReading(at: 43_011_001, of: planOnly, in: plans).map { [$0.plan, $0.reading] }, [1, 0])

        // What an older version saved for the widget names the plan once.
        let saved = try JSONDecoder().decode(WidgetPlanData.self, from: JSONSerialization.data(withJSONObject: [
            "planId": second, "planName": "Second", "date": 0, "readings": plans[1].readings.map {
                ["id": $0.id, "description": "John 11", "sv": $0.sv, "ev": $0.ev, "readingTime": 1, "genre": "", "isCompleted": false]
            }
        ] as [String: Any]))
        XCTAssertEqual(saved.planName, "Second")
        XCTAssertEqual(saved.date, Date(timeIntervalSinceReferenceDate: 0))
        XCTAssertEqual(try saved.readings.map { chosen(try opened(XCTUnwrap($0.deepLinkURL)), in: plans) }, plans[1].readings.map(\.id))
        let again = try JSONDecoder().decode(WidgetPlanData.self, from: JSONEncoder().encode(saved))
        XCTAssertEqual(again.readings.map(\.deepLinkURL), saved.readings.map(\.deepLinkURL))

        // The links it had already made name none.
        let old = try JSONDecoder().decode(WidgetReading.self, from: Data(
            #"{"id":"r","description":"John 11","sv":43011001,"ev":43011057,"readingTime":1,"genre":"","isCompleted":false}"#.utf8
        ))
        XCTAssertEqual(old.deepLinkURL?.absoluteString, "lampbible://reading/43011001/43011057")
        XCTAssertEqual(old.externalAppDeepLinkURL?.absoluteString, "lampbible://reading/43011001/43011057?external=1")
        let unnamed = try opened(XCTUnwrap(old.deepLinkURL))
        XCTAssertNil(unnamed.planID)
        XCTAssertEqual(chosen(unnamed, in: plans), plans[0].readings[0].id)
        XCTAssertTrue(ReaderView.opensInPlanMode(at: unnamed.verseID, of: nil, in: plans))
        XCTAssertFalse(ReaderView.opensInPlanMode(at: 1_001_001, of: nil, in: plans), "It would open, and mark, the first of the day")
        XCTAssertTrue(ReaderView.opensInPlanMode(at: nil, of: nil, in: plans))
        XCTAssertFalse(ReaderView.opensInPlanMode(at: nil, of: nil, in: []))
    }

    /// Today's page can be on another day, with a reading at the same verse.
    /// A plan's link is about today all the same; a row of the page isn't.
    func testAPlansLinkIsAboutTodayWhateverDayThePageIsOn() throws {
        let calendar = Calendar.iso8601
        func reading(on day: Date) -> ReadingMetaData {
            ReadingMetaData(id: "plan_\(calendar.component(.dayOfYear, from: day))_0_2026", index: 0, readingTime: 1,
                            description: "Psalm 1", genre: "", sv: 19_001_001, ev: 19_001_006, chapterVerseCounts: [6])
        }
        let today = Date(), page = try XCTUnwrap(calendar.date(byAdding: .day, value: -1, to: today))
        func shown(_ screen: AppNavigator.Screen) throws -> (day: Date, reading: String?) {
            guard case .passage(let passage) = screen else { throw CocoaError(.featureUnsupported) }
            let reader = SplitReaderView(passage, today: .constant(page))
            let plans = [PlanWithReadings(id: "plan", name: "", readings: [reading(on: reader.date)])]
            return (reader.date, ReaderView.planReading(at: 19_001_001, of: reader.initialReading, in: plans)
                .map { plans[$0.plan].readings[$0.reading].id })
        }
        func link(to day: Date) -> PlanReadingLink { .init(planID: "plan", readingID: reading(on: day).id) }

        let tapped = try shown(ContentView.reader(verseID: 19_001_001, translationID: nil, planMode: true, reading: link(to: today)))
        XCTAssertTrue(Calendar.current.isDateInToday(tapped.day))
        XCTAssertEqual(tapped.reading, reading(on: today).id)
        // Tapped after midnight, on a widget that still shows the day before.
        let late = try shown(ContentView.reader(verseID: 19_001_001, translationID: nil, planMode: true, reading: link(to: page)))
        XCTAssertTrue(Calendar.current.isDateInToday(late.day))
        XCTAssertNil(late.reading)

        let row = try shown(ReadingsView.reader(at: reading(on: page), planID: "plan"))
        XCTAssertEqual(row.day, page)
        XCTAssertEqual(row.reading, reading(on: page).id)
        XCTAssertEqual(try shown(ContentView.reader(verseID: 19_001_001, translationID: nil, planMode: false)).day, page)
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
                let nav = AppNavigator.seeing()
                for step in path { nav.open(step) }
                for item in [AppNavigator.Item.readerChat(.init(id: "chat")), .importedDecks] {
                    nav.present(item)
                    XCTAssertNotNil(nav.sheet())
                    XCTAssertEqual(nav.path, path)
                    XCTAssertEqual(nav.backList.map(\.displayName), [screen.place!.displayName] + (path.count == 1 ? ["Today"] : ["John 11", "Today"]))
                    nav.pop()
                    XCTAssertNil(nav.presented)
                    XCTAssertEqual(nav.path, path)
                }
            }
        }
    }

    func testSheetLeavesTheContinueDeckOpen() {
        let nav = AppNavigator.seeing()
        let deck = showDeck(in: nav)
        nav.present(.importedDecks)
        XCTAssertNotNil(nav.sheet(on: deck.id))
        nav.pop()
        XCTAssertEqual(nav.cover?.id, Self.deck.id, "Deck was closed")
        nav.pop()
        XCTAssertNil(nav.cover)
    }

    func testChatOverAnImportedDeckLeavesItsLibraryMounted() throws {
        let levels = ScriptedLevels(), nav = AppNavigator.seeing(levels)
        nav.present(.importedDecks)
        let library = try XCTUnwrap(nav.sheet())
        let deck = AppNavigator.CoverHost()
        deck.position = .init(nav)
        deck.position.sheet = library.id
        nav.coverAppeared(deck)
        levels.own = [{ deck }]
        nav.present(.readerChat(.init(id: "chat")))
        let chat = try XCTUnwrap(nav.sheet(on: deck.id))
        XCTAssertEqual(nav.sheet()?.id, library.id)
        XCTAssertTrue(nav.isPresented(library.id).wrappedValue)
        nav.present(.readerChat(.init(id: "second")))
        let second = try XCTUnwrap(nav.sheet(on: deck.id))
        XCTAssertNotEqual(second.id, chat.id)
        nav.isPresented(second.id).wrappedValue = false
        XCTAssertEqual(nav.presented?.id, library.id)
        levels.own = []
        levels.gone = [deck]
        nav.present(.readerChat(.init(id: "next")))
        XCTAssertNil(nav.sheet(on: deck.id))
        XCTAssertNotEqual(try XCTUnwrap(nav.sheet()).id, library.id)
    }

    func testRemovingACoverDropsItsSheetAndRoutesTheNextLinkToTheScene() throws {
        let levels = ScriptedLevels(), nav = AppNavigator.seeing(levels)
        nav.present(.importedDecks)
        let root = try XCTUnwrap(nav.sheet())
        let deck = AppNavigator.CoverHost()
        deck.position = .init(nav)
        deck.position.sheet = root.id
        nav.coverAppeared(deck)
        levels.own = [{ deck }]
        nav.present(.readerChat(.init(id: "chat")))
        XCTAssertNotNil(nav.sheet(on: deck.id))
        XCTAssertFalse(nav.settle(), "It is up")
        nav.coverRemoved(deck.id)
        nav.coverRemoved(deck.id)
        levels.own = []
        levels.gone = [deck]
        XCTAssertEqual(nav.presented?.id, root.id)
        nav.present(.readerChat(.init(id: "next")))
        XCTAssertNil(nav.sheet(on: deck.id))
        XCTAssertNotEqual(try XCTUnwrap(nav.sheet()).id, root.id)
    }

    func testLinkBetweenHostDeinitAndRemovalGoesToTheNextLivePresenter() throws {
        for hasUnderlyingCover in [false, true] {
            let levels = ScriptedLevels(), nav = AppNavigator.seeing(levels)
            let underlying = AppNavigator.CoverHost()
            underlying.position = .init(nav)
            if hasUnderlyingCover { nav.coverAppeared(underlying) }
            nav.present(.importedDecks)
            var deck: AppNavigator.CoverHost? = .init()
            let id = try XCTUnwrap(deck?.id)
            deck?.position = .init(nav)
            deck?.position.sheet = nav.presented?.id
            nav.coverAppeared(try XCTUnwrap(deck))
            levels.own = [{ [weak deck] in deck }] + (hasUnderlyingCover ? [{ underlying }] : [])
            nav.present(.readerChat(.init(id: "old")))
            weak let released = deck
            deck = nil
            XCTAssertNil(released)

            // Still in the same main actor turn, ahead of deinit's Task.
            nav.present(.readerChat(.init(id: "new")))
            let link = try XCTUnwrap(nav.presented)
            nav.coverRemoved(id)
            XCTAssertNil(nav.sheet(on: id))
            XCTAssertEqual(nav.sheet(on: hasUnderlyingCover ? underlying.id : nil)?.id, link.id)
            nav.pop()
            XCTAssertNil(nav.presented)
        }
    }

    func testLateDismissalNamesOnlyItsOwnSheet() throws {
        let nav = AppNavigator.seeing()
        nav.present(.readerChat(.init(id: "first")))
        let first = try XCTUnwrap(nav.sheet())
        nav.present(.readerChat(.init(id: "second")))
        let second = try XCTUnwrap(nav.sheet())
        // SwiftUI can write back after drawing the replacement.
        XCTAssertFalse(nav.isPresented(first.id).wrappedValue)
        nav.isPresented(first.id).wrappedValue = false
        XCTAssertEqual(nav.sheet()?.id, second.id)
        XCTAssertTrue(nav.isPresented(second.id).wrappedValue)
        nav.isPresented(second.id).wrappedValue = false
        XCTAssertNil(nav.presented)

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
        nav.popToRoot()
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
        XCTAssertEqual(Set([step] + nav.backList).count, 2)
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
        let nav = AppNavigator.seeing()
        let reader = AppNavigator.Screen.passage(.init(
            verseID: 43_011_001, planMode: true, planID: LampExactID("plan")
        ))
        nav.open(reader)
        nav.open(.books)
        nav.pop()
        XCTAssertEqual(nav.path, [reader])
        nav.present(.importedDecks)
        nav.pop(to: nav.backList[0])
        XCTAssertNil(nav.presented)
        XCTAssertEqual(nav.path, [reader])
        nav.open(.search)
        nav.popToRoot()
        XCTAssertTrue(nav.path.isEmpty)
        nav.open(.search)
        nav.stack = []
        XCTAssertTrue(nav.backList.isEmpty)
        nav.pop()
        XCTAssertTrue(nav.path.isEmpty)
    }
}

import SwiftUI
import WebKit
import AVFoundation
import SwiftUI
import UIKit
import GRDB
@testable import LampCore
import LampModuleKit
import XCTest
import os
@testable import Lamp_Bible

/// A view in a window of its own, worked as a person would.
@MainActor
final class Hosted {
    let window: UIWindow

    init(_ view: some View) {
        let scene = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first
        window = scene.map { UIWindow(windowScene: $0) } ?? UIWindow(frame: UIScreen.main.bounds)
        window.rootViewController = UIHostingController(rootView: view)
        window.makeKeyAndVisible()
    }

    func close() {
        window.isHidden = true
        window.rootViewController = nil
        isRead = false
    }

    func find<V: UIView>(_ type: V.Type, in view: UIView? = nil) -> V? {
        let view = view ?? window
        return (view as? V) ?? view.subviews.lazy.compactMap { self.find(type, in: $0) }.first
    }

    /// Long, as a page can be slow to load on a busy Mac. It costs only a
    /// test that fails.
    func eventually(_ what: String, _ condition: () async throws -> Bool) async throws {
        let deadline = Date().addingTimeInterval(60)
        while try await !condition() {
            guard Date() < deadline else {
                XCTFail("timed out waiting for \(what)")
                throw CancellationError()
            }
            try await Task.sleep(for: .milliseconds(20))
        }
    }

    /// Presses a button in the top bar, once it's there to press.
    func press(_ title: String, in view: UIView? = nil) async throws {
        try await eventually(title) {
            let top = find(UINavigationBar.self, in: view)?.topItem
            let items = ((top?.trailingItemGroups ?? []) + (top?.leadingItemGroups ?? [])).flatMap(\.barButtonItems)
            guard let item = items.first(where: { $0.title == title }), item.isEnabled,
                  let target = item.target, let action = item.action else { return false }
            _ = target.perform(action, with: item)
            return true
        }
    }

    /// Chooses from the menu in the top bar, or presses a button in the
    /// bottom one, of the sheet that is up if there is one.
    func pick(_ title: String) async throws {
        func all<V: UIView>(_ type: V.Type, in view: UIView) -> [V] {
            ((view as? V).map { [$0] } ?? []) + view.subviews.flatMap { all(type, in: $0) }
        }
        func toolbar(_ controller: UIViewController) -> [UIBarButtonItem] {
            ((controller as? UINavigationController)?.topViewController?.toolbarItems ?? []) + controller.children.flatMap(toolbar)
        }
        try await eventually(title) {
            guard let root = window.rootViewController else { return false }
            let top = root.presentedViewController ?? root
            for item in toolbar(top) where item.title == title && item.isEnabled {
                guard let target = item.target, let action = item.action else { continue }
                _ = target.perform(action, with: item)
                return true
            }
            for button in all(UINavigationBar.self, in: top.view).flatMap({ all(UIButton.self, in: $0) }) {
                guard button.isEnabled, button.showsMenuAsPrimaryAction, let opens = button.contextMenuInteraction else { continue }
                // Filled only as it opens.
                button.performPrimaryAction()
                var found: UIAction?
                for _ in 0..<20 where found == nil {
                    try await Task.sleep(for: .milliseconds(50))
                    opens.updateVisibleMenu { menu in
                        found = found ?? menu.children.lazy.compactMap { $0 as? UIAction }.first { $0.title == title }
                        return menu
                    }
                }
                opens.dismissMenu()
                try await Task.sleep(for: .milliseconds(500))
                guard let found else { continue }
                found.performWithSender(nil, target: nil)
                return true
            }
            return false
        }
    }

    /// Whether it has the keyboard, or a touch would give it.
    func takesTyping(_ view: UIView) -> Bool {
        let center = view.convert(CGPoint(x: view.bounds.midX, y: view.bounds.midY), to: nil)
        return view.isFirstResponder || view.window?.hitTest(center, with: nil)?.isDescendant(of: view) == true
    }

    /// The alert that is up.
    var alert: UIAlertController? {
        func alert(_ controller: UIViewController?) -> UIAlertController? {
            guard let controller else { return nil }
            return controller as? UIAlertController ?? alert(controller.presentedViewController)
                ?? controller.children.lazy.compactMap(alert).first
        }
        return alertOverAll ?? alert(window.rootViewController)
    }

    /// One over everything has a window of its own.
    var alertOverAll: UIAlertController? { alertsOverAll.first }
    var alertsOverAll: [UIAlertController] {
        (window.windowScene?.windows ?? []).filter { $0.windowLevel == .alert && !$0.isHidden }
            .compactMap { $0.rootViewController?.presentedViewController as? UIAlertController }
    }

    /// Chooses from the alert that is up.
    func choose(_ title: String, justBefore: @MainActor () async throws -> Void = {}) async throws {
        try await eventually("the alert offering \(title)") { alert?.actions.contains { $0.title == title } == true }
        let shown = try XCTUnwrap(alert)
        try await justBefore()
        shown.dismiss(animated: false)
        try Self.press(title, in: shown)
    }

    /// The same, pressed as VoiceOver does. UIKit then closes the alert and
    /// runs the action as it does for a tap.
    func answer(_ title: String) async throws {
        try await eventually("an alert offering \(title)") {
            guard let alert, !alert.isBeingPresented, !alert.isBeingDismissed else { return false }
            return alert.actions.contains { $0.title == title }
                && spoken.contains { $0.accessibilityLabel == title && $0.accessibilityActivate() }
        }
    }

    static func press(_ title: String, in alert: UIAlertController) throws {
        let action = try XCTUnwrap(alert.actions.first { $0.title == title })
        typealias Handler = @convention(block) (UIAlertAction) -> Void
        let handler = try XCTUnwrap(action.value(forKey: "handler"))
        unsafeBitCast(handler as AnyObject, to: Handler.self)(action)
    }

    /// What a writing's mode menu offers under `title`, chosen by performing it.
    func modeChoice(_ title: String) async throws -> UIAction {
        func buttons(_ view: UIView) -> [UIButton] { ((view as? UIButton).map { [$0] } ?? []) + view.subviews.flatMap(buttons) }
        func actions(_ menu: UIMenu?) -> [UIAction] {
            (menu?.children ?? []).flatMap { ($0 as? UIAction).map { [$0] } ?? actions($0 as? UIMenu) }
        }
        var found: UIAction?
        try await eventually(title) {
            for button in buttons(window) where button.menu != nil && button.contextMenuInteraction != nil {
                button.performPrimaryAction()
                for _ in 0..<50 where actions(button.menu).isEmpty { try await Task.sleep(for: .milliseconds(20)) }
                found = actions(button.menu).first { $0.title == title }
                button.contextMenuInteraction?.dismissMenu()
                if found != nil { return true }
            }
            return false
        }
        return try XCTUnwrap(found)
    }

    /// What VoiceOver finds on screen. SwiftUI says only while something
    /// that reads the screen is on, and pages load slowly then. So it's off
    /// again once every view read has closed.
    var spoken: [NSObject] {
        if window.rootViewController != nil { isRead = true }
        func all(_ element: NSObject) -> [NSObject] {
            let count = element.accessibilityElementCount()
            let held = count == NSNotFound ? [] : (0..<count).compactMap { element.accessibilityElement(at: $0) as? NSObject }
            return [element] + (held + ((element as? UIView)?.subviews ?? [])).flatMap(all)
        }
        return all(window)
    }

    private var isRead = false {
        didSet {
            guard isRead != oldValue else { return }
            Self.readers += isRead ? 1 : -1
            if Self.readers == (isRead ? 1 : 0) { Self.readScreens(isRead) }
        }
    }

    private static var readers = 0

    private static func readScreens(_ on: Bool) {
        _ = endsReading
        guard let set = dlsym(dlopen("/usr/lib/libAccessibility.dylib", RTLD_NOW), "_AXSSetAutomationEnabled") else {
            return XCTFail("Nothing to read the screen with")
        }
        unsafeBitCast(set, to: (@convention(c) (Int32) -> Void).self)(on ? 1 : 0)
    }

    /// A run that ends with a view still open leaves it off too.
    private static let endsReading: Void = {
        atexit {
            guard let set = dlsym(dlopen("/usr/lib/libAccessibility.dylib", RTLD_NOW), "_AXSSetAutomationEnabled") else { return }
            unsafeBitCast(set, to: (@convention(c) (Int32) -> Void).self)(0)
        }
    }()

    /// Presses what VoiceOver calls `title`, in SwiftUI's own bars and lists.
    func tap(_ title: String) async throws {
        try await eventually(title) {
            spoken.first { $0.accessibilityLabel == title && $0.accessibilityTraits.contains(.button) }?.accessibilityActivate() == true
        }
    }

    /// The view of a type that a sheet was given to show.
    func shown<V>(_ type: V.Type, in controller: UIViewController?) -> V? {
        var level: [Any] = controller.map { [$0] } ?? [], met: Set<ObjectIdentifier> = []
        // Nearest first, and no object twice: they lead back to each other.
        for _ in 0..<24 {
            var next: [Any] = []
            for value in level {
                if let found = value as? V { return found }
                let mirror = Mirror(reflecting: value)
                if mirror.displayStyle == .class, !met.insert(ObjectIdentifier(value as AnyObject)).inserted { continue }
                next += mirror.children.map(\.value)
            }
            level = next
        }
        return nil
    }

    /// Whether a text view shows it, which VoiceOver reads as its value.
    func reads(_ words: String) -> Bool {
        func texts(_ view: UIView) -> [UITextView] { ((view as? UITextView).map { [$0] } ?? []) + view.subviews.flatMap(texts) }
        return texts(window).contains { $0.text.contains(words) }
    }

    func says(_ words: String) -> Bool { spoken.contains { $0.accessibilityLabel?.contains(words) == true } }

    // MARK: The Files sheet

    /// Its rows after the writing's own: the files, then Add File.
    var fileRows: Int {
        guard let list = find(UICollectionView.self), list.numberOfSections > 1 else { return 0 }
        return list.numberOfItems(inSection: 1)
    }

    func pickFileRow(_ item: Int) throws {
        let list = try XCTUnwrap(find(UICollectionView.self))
        let row = IndexPath(item: item, section: 1)
        list.delegate?.collectionView?(list, didSelectItemAt: row)
        list.delegate?.collectionView?(list, performPrimaryActionForItemAt: row)
    }

    func openFile(_ item: Int, of count: Int) async throws {
        let row = IndexPath(item: item, section: 1)
        try await eventually("the list") {
            fileRows == count + 1 && find(UICollectionView.self)?.cellForItem(at: row) != nil
        }
        try pickFileRow(item)
    }

    /// The document page's text, once it's there.
    func pageText() async -> String? {
        guard let page = find(WKWebView.self) else { return nil }
        return try? await page.evaluateJavaScript("window.editorAPI?.getContent()") as? String
    }

    /// Whether the document page can be typed in.
    func pageTakesTyping() async -> Bool? {
        try? await find(WKWebView.self)?
            .evaluateJavaScript("document.querySelector('.ProseMirror')?.isContentEditable === true") as? Bool
    }

    /// Typed on the page, which reports it a moment later, or not at all.
    func typeOnPage(_ mark: Int, reported: Bool = true) async throws {
        let edit = "window.editorAPI.insertFootnoteRef('\(mark)');"
        // The report waits on a timer the edit sets.
        let script = reported ? edit : """

            const later = window.setTimeout
            window.setTimeout = () => 0
            try { \(edit) } finally { window.setTimeout = later }
            """

        _ = try await XCTUnwrap(find(WKWebView.self)).evaluateJavaScript("(() => { \(script) })(); true")
    }
}

extension XCTestCase {
    /// Keeps a picture of every window up, in the run's results.
    @MainActor func keepShot(_ name: String, of shown: Hosted) {
        let windows = (shown.window.windowScene?.windows ?? [shown.window]).filter { !$0.isHidden }
            .sorted { $0.windowLevel < $1.windowLevel }
        let image = UIGraphicsImageRenderer(bounds: shown.window.bounds).image { _ in
            for window in windows { window.drawHierarchy(in: window.frame, afterScreenUpdates: true) }
        }
        let shot = XCTAttachment(image: image)
        shot.name = name
        shot.lifetime = .keepAlways
        add(shot)
    }
}

/// Holds a page as one too busy to answer, until it's let go. What it's asked
/// meanwhile waits.
@MainActor
final class StuckPage: NSObject, WKUIDelegate {
    /// True only once the page is on its alert.
    var isHeld: Bool { answer != nil }
    private var answer: (() -> Void)?
    private var isLetGo = false
    private var limit: Task<Void, Never>?

    /// Let go by itself after `limit`, so that a test of what mustn't wait
    /// for the page fails, and doesn't hang. Held until then: WebKit traps
    /// if its alert is never answered.
    init(_ page: WKWebView, upTo limit: Duration) {
        super.init()
        page.uiDelegate = self
        page.evaluateJavaScript("alert('')", completionHandler: nil)
        self.limit = Task {
            try? await Task.sleep(for: limit)
            letGo()
        }
    }

    func letGo() {
        isLetGo = true
        limit?.cancel()
        answer?()
        answer = nil
    }

    func webView(
        _ webView: WKWebView, runJavaScriptAlertPanelWithMessage message: String, initiatedByFrame frame: WKFrameInfo,
        completionHandler: @escaping @MainActor @Sendable () -> Void
    ) {
        if isLetGo || isHeld { completionHandler() } else { answer = completionHandler }
    }
}

/// Whether Lamp is in front, as a hosted view is told. Going to the
/// background saves at once.
@MainActor
final class ShownPhase: ObservableObject {
    @Published var phase = ScenePhase.active
}

struct InPhase<Content: View>: View {
    @ObservedObject var shown: ShownPhase
    let content: Content
    var body: some View { content.environment(\.scenePhase, shown.phase) }
}

/// The Files sheet as a writing's view presents it, whose ID a recovery changes.
@MainActor
final class ShownWriting: ObservableObject {
    @Published var id: String
    @Published var canEdit = true
    init(_ id: String) { self.id = id }
}

struct FilesHost: View {
    @ObservedObject var shown: ShownWriting
    let store: WritingStore
    var line: WritingSaveLine?
    var since = 0
    var body: some View {
        WritingFilesSheet(writingID: shown.id, writingTitle: "Writing", canEdit: shown.canEdit, fontSize: 16,
                          store: store, line: line, since: since)
    }
}

/// A message that outlives the sheet it was said over.
@MainActor
final class NoticeTests: XCTestCase {
    private final class Shown: ObservableObject { @Published var sheet = true }
    private struct Host: View {
        @ObservedObject var shown: Shown
        var body: some View { Text("Under").sheet(isPresented: $shown.sheet) { Text("Sheet") } }
    }

    func testANoticeOutlivesTheSheetUnderIt() async throws {
        for closing in [false, true] {
            let state = Shown(), shown = Hosted(Host(shown: state))
            defer { shown.close() }
            func sheet() -> UIViewController? { shown.window.rootViewController?.presentedViewController }
            try await shown.eventually("the sheet") { sheet()?.view.window != nil }
            if closing { state.sheet = false }
            Notice.say("One", "First")
            Notice.say("One", "First")
            Notice.say("Two", "Second")
            // As it comes in, or once it's up.
            try await Task.sleep(for: .milliseconds(closing ? 50 : 1_000))
            state.sheet = false
            try await shown.eventually("the sheet gone") { sheet() == nil }
            XCTAssertEqual(shown.alert?.title, "One")
            XCTAssertNotNil(shown.alert?.view.window)
            XCTAssertTrue(shown.window.isKeyWindow, "Sharing presents over the key one")
            // Said again while it is up.
            Notice.say("One", "First")
            try await Task.sleep(for: .seconds(1))
            try await shown.choose("OK")
            try await shown.eventually("the second") { shown.alert?.title == "Two" }
            XCTAssertEqual(shown.alert?.message, "Second")
            try await Task.sleep(for: .seconds(1))
            try await shown.choose("OK")
            try await Task.sleep(for: .seconds(1))
            XCTAssertNil(shown.alert, "closing \(closing)")
        }
    }

    /// Shown again when its own scene has closed, once another is in front,
    /// and answered once. A question and a notice take turns.
    func testAnAlertWhoseSceneClosesIsShownOnTheNext() async throws {
        let shown = Hosted(Text("Under"))
        defer { shown.close() }
        let scene = try XCTUnwrap(shown.window.windowScene)
        var answers: [String] = []
        TopAlert(title: "Replace?", message: "Question", buttons: [
            ("Replace", .default, { answers.append("replace") }), ("Keep", .cancel, { answers.append("keep") })
        ]).show()
        Notice.say("One", "First")
        try await shown.eventually("the question") { shown.alert?.view.window != nil }
        let first = try XCTUnwrap(shown.alert), itsWindow = try XCTUnwrap(first.view.window)
        XCTAssertEqual(first.title, "Replace?")
        try await Task.sleep(for: .seconds(1))
        XCTAssertEqual(shown.alertsOverAll.count, 1)

        NotificationCenter.default.post(name: UIScene.didDisconnectNotification, object: scene)
        XCTAssertEqual(shown.alertsOverAll, [], "Its scene has closed, with no other in front")
        NotificationCenter.default.post(name: UIScene.didActivateNotification, object: scene)
        try await shown.eventually("the question again") { shown.alert?.view.window != nil }
        XCTAssertFalse(shown.alert === first)
        XCTAssertEqual(shown.alert?.title, "Replace?")
        // Another scene coming forward leaves one still in sight.
        try Hosted.press("Replace", in: first)
        XCTAssertEqual(answers, [], "Left behind in \(itsWindow)")
        let again = shown.alert
        NotificationCenter.default.post(name: UIScene.didActivateNotification, object: scene)
        XCTAssertTrue(shown.alert === again)

        try await Task.sleep(for: .seconds(1))
        try await shown.choose("Keep")
        try await shown.eventually("the notice") { shown.alert?.title == "One" }
        XCTAssertEqual(answers, ["keep"])
        XCTAssertEqual(shown.alertsOverAll.count, 1)
        try await Task.sleep(for: .seconds(1))
        try await shown.choose("OK")
        try await Task.sleep(for: .seconds(1))
        XCTAssertNil(shown.alert)
        XCTAssertEqual(answers, ["keep"])
    }

    /// The window that asked may have closed, so its answer wakes them all.
    func testAnImportsAnswerWakesEveryWindow() throws {
        let links = DeepLinkManager()
        let deliveries = links.moduleFileDelivery
        links.answerImport(.keep)
        XCTAssertEqual(links.moduleFileDelivery, deliveries + 1)
    }
}

final class WritingStoreTests: XCTestCase {
    func testConvertedBlocksSaveUnchanged() async throws {
        let (database, _) = try UserModulesFixture.personal(in: self)
        try database.write { try $0.execute(sql: "UPDATE devotional_entries SET footnotes_json = NULL") }
        await LibraryConversion(database: database, phone: database.phone,
                                support: database.documentsURL.appendingPathComponent("Support"),
                                kinds: [.devotional], exceptionDefaults: conversionDefaults()).run(nil)
        XCTAssertTrue(database.isClaimed(.devotional))
        let library = database.phone.library
        let converted = try await library.heldWriting(id: "Café")
        let original = try XCTUnwrap(converted)
        let entry = try WritingStore.entry(original)
        let model = try XCTUnwrap(entry.toDevotional())
        XCTAssertNil(model.markdownContent)
        XCTAssertEqual(model.content.allBlocks.count, 3)
        let mapped = WritingStore.libraryWriting(model, moduleId: entry.moduleId, moduleName: original.moduleName)
        XCTAssertEqual(Data(mapped.content.utf8), Data(original.content.utf8))
        try await library.savePersonalDevotional(mapped)
        let stored = try await library.heldWriting(id: original.id)
        let saved = try XCTUnwrap(stored)
        func exported(_ writing: LampDevotional) throws -> Row {
            try DatabaseQueue().write { db in
                try db.execute(sql: LampPersonalWritingFile.schema)
                var row = try LampPersonalWritingFile.row(for: writing)
                row.lastModified = nil
                try LampPersonalWritingFile.write(row, into: db)
                return try XCTUnwrap(Row.fetchOne(db, sql: "SELECT * FROM devotional_entries"))
            }
        }
        XCTAssertEqual(try exported(original), try exported(saved))
    }

    private final class FixtureManager: ModuleSyncManager {
        let passes = OSAllocatedUnfairLock(initialState: 0)
        override func scheduleLibraryPass() async { passes.withLock { $0 += 1 } }
    }

    private func fixture(files: FileManager = .default) throws -> WritingStore {
        let database = try UserModulesFixture.empty(in: self, files: files)
        try database.saveModule(Module(id: "journal", type: .devotional, name: "Journal",
                                       filePath: "journal.lamp", isEditable: true))
        let manager = FixtureManager(database: database)
        addTeardownBlock { [load = manager.initialConflictLoad] in await load?.value }
        return WritingStore(database: database, manager: manager)
    }

    @discardableResult
    private func insert(
        _ id: String, in store: WritingStore, title: String = "Morning", date: String? = nil, second: Int? = 42
    ) throws -> DevotionalEntry {
        var row = DevotionalEntry(id: id, moduleId: "journal", monthDay: date, tags: ["quiet", "day"],
                                  title: title, content: "One alpha beta gamma three.", lastModified: second)
        row.lastModified = second
        row.category = "Study"
        try store.database.write { try row.insert($0) }
        return row
    }

    /// A writing in Journal, as the old store has it.
    private func row(
        _ id: String, title: String = "Morning", date: String? = nil, content: String = "One alpha beta gamma three.",
        second: Int? = 42
    ) -> DevotionalEntry {
        var row = DevotionalEntry(id: id, moduleId: "journal", monthDay: date, tags: ["quiet", "day"],
                                  title: title, content: "", lastModified: second)
        (row.contentJson, row.category) = (content, "Study")
        // Its own default is the time now.
        row.lastModified = second
        return row
    }

    /// Journal with these rows, moved into the library as the app moves them.
    @concurrent private func moved(
        _ rows: DevotionalEntry..., conflicts: [DevotionalConflict] = [], files: FileManager = .default
    ) async throws -> WritingStore {
        let database = try UserModulesFixture.empty(in: self, files: files)
        try database.saveModule(Module(id: "journal", type: .devotional, name: "Journal",
                                       filePath: "journal.lamp", isEditable: true))
        try database.write { db in for row in rows { try row.insert(db) } }
        if !conflicts.isEmpty {
            try database.replacePendingModuleConflicts(moduleId: "journal", type: .devotional, conflicts: conflicts, key: { $0.id })
        }
        try await UserModulesFixture.move([.devotional], in: database)
        let manager = FixtureManager(database: database)
        await manager.initialConflictLoad?.value
        return WritingStore(database: database, manager: manager)
    }

    /// The library's own file, for what core has no call to break or watch.
    private func file(of store: WritingStore) throws -> DatabaseQueue {
        try DatabaseQueue(path: store.database.phone.library.rootURL.appendingPathComponent("UserData.sqlite").path)
    }

    private func passes(_ store: WritingStore) -> Int {
        (store.manager as? FixtureManager)?.passes.withLock { $0 } ?? -1
    }

    /// Leaves the library's file one that nothing can be read from. Core makes
    /// a table that has gone again, so taking one away would fail no read.
    private func spoil(_ store: WritingStore) throws {
        try Data(repeating: 1, count: 4_096).write(
            to: store.database.phone.library.rootURL.appendingPathComponent("UserData.sqlite")
        )
    }

    /// Journal's writings, as core reads them.
    @concurrent private func library(_ store: WritingStore) async throws -> [LampDevotional] {
        try await store.database.phone.library.devotionals(moduleID: "journal")
    }

    /// Another device's copy of a writing here, as a sync takes it in.
    @concurrent private func arrive(
        _ text: String, _ second: Int, id: String = "abc", title: String = "Held", in store: WritingStore
    ) async throws {
        try await store.database.phone.library.savePersonalDevotional(LampDevotional(
            id: id, moduleID: "journal", moduleName: "Journal", title: title, content: text,
            created: Date(timeIntervalSince1970: 1), lastModified: Date(timeIntervalSince1970: TimeInterval(second)),
            isEditable: true
        ), preserveLastModified: true)
    }

    @MainActor private func operations(_ store: WritingStore) -> [(String, @MainActor () async throws -> Void)] {
        [
            ("writing", { _ = try await store.writing(id: "abc", in: "journal") }),
            ("held", { _ = try await store.held(spelled: "ABC") }),
            ("storedSecond", { _ = try await store.storedSecond(id: "abc") }),
            ("canEdit", { _ = try await store.canEdit(moduleId: "journal") }),
            ("titles", { _ = try await store.titles() }),
            ("modificationDates", { _ = try await store.modificationDates() }),
            ("list", { _ = try await store.list(moduleId: "journal", sort: .titleAZ) }),
            ("all", { _ = try await store.all(moduleId: "journal") }),
            ("usedCategories", { _ = try await store.usedCategories() }),
        ]
    }

    @MainActor func testEveryReadRunsOffMain() async throws {
        var store = try await moved(row("abc"))
        let old = OSAllocatedUnfairLock(initialState: [String]())
        let probes = OSAllocatedUnfairLock(initialState: 0)
        store.afterRead = {
            XCTAssertFalse(Thread.isMainThread)
            probes.withLock { $0 += 1 }
        }
        try store.database.write { db in
            db.trace { event in
                let said = "\(event)"
                old.withLock { $0.append(said) }
            }
        }
        defer { try? store.database.write { $0.trace() } }
        for (name, read) in operations(store) {
            old.withLock { $0.removeAll() }
            probes.withLock { $0 = 0 }
            try await read()
            XCTAssertEqual(old.withLock { $0 }, [], name)
            XCTAssertEqual(probes.withLock { $0 }, 1, name)
        }
    }

    @concurrent private func claimedStore(files: FileManager = .default) async throws -> WritingStore {
        let store = try fixture(files: files)
        await store.manager.initialConflictLoad?.value
        try insert("abc", in: store, title: "Old", second: 1)
        try store.database.write { try store.database.recordClaim(.devotional, in: $0) }
        let library = store.database.phone.library
        _ = try await library.createEditableModule(kind: .devotional, name: "Journal", id: "journal")
        var writing = draft("Held")
        writing.meta.tags = ["quiet", "day"]
        writing.meta.categoryValue = "Study"
        try await library.savePersonalDevotional(
            WritingStore.libraryWriting(writing, moduleId: "journal", moduleName: "Journal"),
            preserveLastModified: true
        )
        return store
    }

    func testContinueUsesEditsInOtherWritingModulesFromTheOwningStore() async throws {
        let other = try await moved(row("abc", second: 1))
        let dates = try await other.modificationDates()
        XCTAssertEqual(dates.first { $0.id == "abc" }?.modified, Date(timeIntervalSince1970: 1))
        let claimed = try await claimedStore()
        let held = try await claimed.modificationDates()
        XCTAssertEqual(held.first { $0.id == "abc" }?.modified, Date(timeIntervalSince1970: 42))
    }

    func testClaimReadsOnlyLibraryAndLeavesOldTablesUntouched() async throws {
        let store = try await claimedStore()
        let library = store.database.phone.library
        var mine = draft("Mine", id: "mine")
        mine.meta.categoryValue = "Prayer"
        try await library.savePersonalDevotional(
            WritingStore.libraryWriting(mine, moduleId: WritingCollection.id, moduleName: "My Writing")
        )
        var book = draft("Published", id: "published")
        book.meta.categoryValue = "Reading"
        let installed = WritingStore.libraryWriting(book, moduleId: "daily", moduleName: "Daily")
        let file = store.database.documentsURL.appendingPathComponent("daily.lamp")
        try LampPersonalWritingFile.archive([installed], moduleID: "daily", name: "Daily").write(to: file)
        try await library.install(from: file)
        let observer = try DatabaseQueue(path: store.database.fileURL.path)
        func version() throws -> Int {
            try observer.read { try XCTUnwrap(Int.fetchOne($0, sql: "PRAGMA data_version")) }
        }
        let before = try version()
        let row = try await store.writing(id: "mine", in: WritingCollection.id)
        XCTAssertEqual(row?.moduleId, WritingCollection.id)
        XCTAssertEqual(row?.title, "Mine")
        let held = try await store.held(spelled: "AbC")
        XCTAssertEqual(held?.title, "Held")
        let second = try await store.storedSecond(id: "abc")
        XCTAssertEqual(second, 42)
        let titles = try await store.titles()
        XCTAssertEqual(titles, .init(held: [LampExactID("abc"): "Held", LampExactID("mine"): "Mine"]))
        let list = try await store.list(moduleId: "journal", sort: .titleAZ)
        XCTAssertEqual(list.writings.map(\.meta.title), ["Held"])
        XCTAssertEqual(list.tags, ["day", "quiet"])
        XCTAssertEqual(list.categories, ["study"])
        let all = try await store.all(moduleId: "daily")
        XCTAssertEqual(all.map(\.title), ["Published"])
        let categories = try await store.usedCategories()
        XCTAssertEqual(Set(categories), ["study", "prayer", "Reading"])
        for id in [WritingCollection.id, "journal", "daily", "missing"] {
            let editable = try await store.canEdit(moduleId: id)
            XCTAssertEqual(editable, id == WritingCollection.id || id == "journal", id)
        }
        XCTAssertEqual(try version(), before)
    }

    func testClaimedMarkdownFootnotesAppearOnce() async throws {
        let store = try await claimedStore()
        let body = "First[^1] and second[^2].\n\n[^1]: Morning light\n[^2]: Evening star"
        var writing = draft()
        writing.markdownContent = body
        writing.footnotes = MarkdownDevotionalConverter.parseFootnotes(from: body)
        let mapped = WritingStore.libraryWriting(writing, moduleId: "journal", moduleName: "Journal")
        XCTAssertNil(mapped.footnotes)
        try await store.database.phone.library.savePersonalDevotional(mapped)
        let row = try await store.writing(id: "abc", in: "journal")
        let model = try XCTUnwrap(row?.toDevotional())
        XCTAssertEqual(model.footnotes?.map(\.id), ["1", "2"])
        XCTAssertEqual(model.footnotes?.map(\.plainText), ["Morning light", "Evening star"])
        let share = model.markdownContent ?? MarkdownDevotionalConverter.contentToMarkdown(model)
        XCTAssertEqual(share, body)
        for text in [share, MarkdownConverter.devotionalEntryMarkdown(model)] {
            for words in ["Morning light", "Evening star"] {
                XCTAssertEqual(text.components(separatedBy: words).count, 2, text)
            }
        }
    }

    // MARK: Footnotes in a field of their own

    private static let macBlocks = #"[{"content":{"annotations":[{"data":{"style":"italic"},"end":7,"start":0,"type":"emphasis"}],"footnote_refs":[{"id":"one","offset":14}],"text":"Opening words."},"type":"paragraph"},{"content":{"text":"Second part."},"type":"paragraph"}]"#
    private static let macBlocksText = "Opening words.\n\nSecond part."

    /// A writing as the Mac stores one made with its Footnotes field.
    @concurrent private func storeFromMac(
        _ footnotes: String?, body: String = "Opening words.[^one]", blocks: String? = nil, id: String = "mac",
        in store: WritingStore
    ) async throws {
        _ = try await store.database.phone.library.savePersonalDevotional(LampDevotional(
            id: id, moduleID: "journal", moduleName: "Journal", title: "From the Mac", content: body,
            contentJSON: blocks, footnotes: footnotes, isEditable: true
        ))
    }

    /// Opened, edited and saved as the writing's editor does it.
    @concurrent private func edit(
        _ id: String = "mac", in store: WritingStore, title: String? = nil, _ change: @Sendable (String) -> String = { $0 }
    ) async throws {
        let entry = try await store.writing(id: id, in: "journal")
        var writing = try XCTUnwrap(entry?.toDevotional())
        let base = writing.meta.lastModified, opened = Devotional.Opened(writing)
        if let title { writing.meta.title = title }
        try writing.take(change(opened.text), from: opened)
        guard case .saved = try await store.saveHeld(writing, moduleId: "journal", over: base) else {
            return XCTFail("Not saved")
        }
    }

    @concurrent private func held(_ id: String = "mac", in store: WritingStore) async throws -> LampDevotional {
        let writing = try await store.database.phone.library.heldWriting(id: id)
        return try XCTUnwrap(writing)
    }

    /// The forms the Mac's field takes.
    private static let macFootnotes = [
        "[^one]: A footnote.",
        "[^one]: First.\n\n    Its second paragraph.\n[^two]: Second.\n\n[^b/3]: Third, on\nanother line.",
        "Just a remark.",
        "Some remarks.\n\nAnd more.\n\n[^one]: A footnote.",
    ]

    func testAnEditKeepsTheFootnotesInAFieldOfTheirOwn() async throws {
        for field in Self.macFootnotes {
            let store = try await claimedStore()
            try await storeFromMac(field, in: store)
            try await edit(in: store) { $0.replacingOccurrences(of: "words", with: "lines") }
            let worded = try await held(in: store)
            XCTAssertEqual(worded.content, "Opening lines.[^one]")
            XCTAssertEqual(worded.footnotes, field)
            try await edit(in: store, title: "Renamed")
            let renamed = try await held(in: store)
            XCTAssertEqual(renamed.title, "Renamed")
            XCTAssertEqual(renamed.footnotes, field)
        }
    }

    func testABodysDefinitionIsUsedOverTheFieldsOfItsLabel() async throws {
        let store = try await claimedStore()
        let rest = "[^two]: Second.\n\n    More.\n[^three]: Third."
        try await storeFromMac("[^one]: Old.\n" + rest, in: store)
        try await edit(in: store) { $0 + "\n\n[^one]: New." }
        let defined = try await held(in: store)
        XCTAssertEqual(defined.content, "Opening words.[^one]\n\n[^one]: New.")
        // The field's own words weren't on the page, so they aren't dropped.
        XCTAssertEqual(defined.footnotes, "[^one]: Old.\n" + rest)
        // Deleted from the body, only the body's goes.
        try await edit(in: store) { $0.replacingOccurrences(of: "\n\n[^one]: New.", with: "") }
        let deleted = try await held(in: store)
        XCTAssertEqual(deleted.content, "Opening words.[^one]")
        XCTAssertEqual(deleted.footnotes, "[^one]: Old.\n" + rest)

        // Where the field only repeated the body's, it's gone from both.
        try await storeFromMac("[^one]: Same.\n" + rest, body: "Read.[^one]\n\n[^one]: Same.", id: "both", in: store)
        try await edit("both", in: store) { $0.replacingOccurrences(of: "\n\n[^one]: Same.", with: "") }
        let both = try await held("both", in: store)
        XCTAssertEqual(both.footnotes, rest)
    }

    /// Words before a colon after a marker aren't a definition.
    func testAMarkerBeforeAColonDefinesNothing() async throws {
        let store = try await claimedStore()
        try await storeFromMac("[^one]: A footnote.", body: "As he said[^one]: never.", in: store)
        try await edit(in: store) { $0 + " Again." }
        let saved = try await held(in: store)
        XCTAssertEqual(saved.footnotes, "[^one]: A footnote.")
    }

    func testFootnotesTheBodyDefinesStayInItAlone() async throws {
        let store = try await claimedStore()
        let body = "Read.[^1] And.[^2]\n\n[^1]: First.\n\n    Its second paragraph.\n\n[^2]: Second."
        var writing = draft(id: "mac")
        try writing.take(body, from: Devotional.Opened(writing))
        try await store.saveNew(writing, moduleId: "journal", publishing: false)
        let new = try await held(in: store)
        XCTAssertEqual(new.content, body)
        XCTAssertNil(new.footnotes)
        try await edit(in: store) { $0.replacingOccurrences(of: "\n\n[^2]: Second.", with: "") }
        let deleted = try await held(in: store)
        XCTAssertFalse(deleted.content.contains("Second."))
        XCTAssertNil(deleted.footnotes)
        // A copy of the words this app read out of the body is no more than that.
        try await storeFromMac("First.\n\nSecond.", body: body, id: "copied", in: store)
        try await edit("copied", in: store) { $0 + "\n" }
        let copied = try await held("copied", in: store)
        XCTAssertNil(copied.footnotes)
    }

    /// The field of a writing kept as blocks is shown beneath them, and goes back.
    func testAWritingKeptAsBlocksPutsItsFootnotesBackInTheField() async throws {
        for field in Self.macFootnotes {
            let store = try await claimedStore()
            try await storeFromMac(field, body: Self.macBlocksText, blocks: Self.macBlocks, in: store)
            try await edit(in: store) { $0.replacingOccurrences(of: "Second part", with: "Later part") }
            let saved = try await held(in: store)
            XCTAssertEqual(saved.footnotes, field)
            XCTAssertTrue(LampSyncJSONComparison.sameValue(
                saved.contentJSON, Self.macBlocks.replacingOccurrences(of: "Second part", with: "Later part")
            ), saved.contentJSON ?? "")
        }

        let store = try await claimedStore()
        let field = "[^one]: First.\n\n    More.\n[^two]: Second."
        func fresh() async throws {
            try await storeFromMac(field, body: Self.macBlocksText, blocks: Self.macBlocks, in: store)
        }
        try await fresh()
        try await edit(in: store) { $0.replacingOccurrences(of: "Second.", with: "Another.") }
        var saved = try await held(in: store)
        XCTAssertEqual(saved.footnotes, "[^one]: First.\n\n    More.\n[^two]: Another.")
        XCTAssertTrue(LampSyncJSONComparison.sameValue(saved.contentJSON, Self.macBlocks), saved.contentJSON ?? "")
        try await edit(in: store) { $0 + "\n\n[^3]: Added." }
        saved = try await held(in: store)
        XCTAssertEqual(saved.footnotes, "[^one]: First.\n\n    More.\n[^two]: Another.\n\n[^3]: Added.")
        try await fresh()
        try await edit(in: store) { $0.replacingOccurrences(of: "\n\n[^two]: Second.", with: "") }
        saved = try await held(in: store)
        XCTAssertEqual(saved.footnotes, "[^one]: First.\n\n    More.")
        try await edit(in: store) { String($0[..<($0.range(of: "\n\n[^one]")!.lowerBound)]) }
        saved = try await held(in: store)
        XCTAssertNil(saved.footnotes)
        XCTAssertTrue(LampSyncJSONComparison.sameValue(saved.contentJSON, Self.macBlocks), saved.contentJSON ?? "")

        // Words written under them are the text's.
        try await fresh()
        try await edit(in: store) { $0 + "\n\nAfterword." }
        saved = try await held(in: store)
        XCTAssertEqual(saved.footnotes, field)
        XCTAssertEqual(saved.content, "Opening words.\n\nSecond part.\n\nAfterword.")

        // One with no footnotes yet takes its first.
        try await storeFromMac(nil, body: Self.macBlocksText, blocks: Self.macBlocks, id: "first", in: store)
        try await edit("first", in: store) { $0 + "\n\n[^one]: Added.\n\n    More." }
        saved = try await held("first", in: store)
        XCTAssertEqual(saved.footnotes, "[^one]: Added.\n\n    More.")
        XCTAssertTrue(LampSyncJSONComparison.sameValue(saved.contentJSON, Self.macBlocks), saved.contentJSON ?? "")
    }

    @MainActor func testARecoveredWritingAndAKeptCopyHaveTheFieldsFootnotes() async throws {
        // Beneath blocks the second of a label isn't on the page.
        let left = "[^two]: Kept.\n\n    More.\n[^one]: See [Map](lamp-media://mac/map.png).", gone = "[^one]: First."
        let field = left.replacingOccurrences(of: "\n[^one]", with: "\n\(gone)\n[^one]")
        for blocks in [nil, Self.macBlocks] {
            let store = try await claimedStore()
            try await storeFromMac(field, body: blocks == nil ? "Opening words.[^one]" : Self.macBlocksText,
                                   blocks: blocks, in: store)
            let entry = try await store.writing(id: "mac", in: "journal")
            var writing = try XCTUnwrap(entry?.toDevotional())
            let opened = Devotional.Opened(writing)
            let text = opened.text.replacingOccurrences(of: "words", with: "lines")
                .replacingOccurrences(of: "\n\n" + gone, with: "")
            try writing.take(text, from: opened)
            // A field that wasn't on the page is all there.
            let left = blocks == nil ? field : left

            let kept = await DevotionalView.keepAsCopy(writing, moduleId: "journal", publishing: false, store: store)
            let copy = try await held(XCTUnwrap(kept).id, in: store)
            XCTAssertEqual(copy.footnotes, left)

            let line = WritingSaveLine(moduleId: "journal", writingID: "mac", store: store)
            try await loseJournalElsewhere(store)
            let edit = WritingSaveLine.Edit(writing: writing, markdown: text, opened: opened)
            let moved = left.replacingOccurrences(of: "[Map](lamp-media://mac/map.png)", with: "Map")
            for _ in 0..<2 {
                // The second was in line, under the ID it had.
                _ = try await line.saveHeld(edit, moduleId: "journal", over: writing.meta.lastModified,
                                            snapshot: line.takeSnapshot(), store: store)
                let recovered = try await held(XCTUnwrap(line.recovery).writing.id, in: store)
                XCTAssertTrue(recovered.content.hasPrefix("Opening lines."), recovered.content)
                XCTAssertFalse(recovered.content.contains("First."), recovered.content)
                XCTAssertEqual(recovered.footnotes, moved)
            }
            // The page goes on from there, and its text can be taken again.
            var followed = line.followingRecovery(edit)
            for _ in 0..<2 {
                XCTAssertEqual(followed.writing.footnotesText, moved)
                var again = followed.writing
                try again.take(followed.markdown, from: followed.opened)
                followed = WritingSaveLine.Edit(writing: again, markdown: followed.markdown, opened: followed.opened)
            }
        }
    }

    /// As the old store had them, moved, then edited.
    func testAMovedWritingKeepsTheFieldsFootnotes() async throws {
        for field in Self.macFootnotes {
            var old = row("mac", content: "Opening words.[^one]")
            old.footnotesJson = try XCTUnwrap(LampPersonalFile.jsonFragment(field))
            let store = try await moved(old)
            let arrived = try await held(in: store)
            XCTAssertEqual(arrived.footnotes, field)
            try await edit(in: store) { $0.replacingOccurrences(of: "words", with: "lines") }
            let saved = try await held(in: store)
            XCTAssertEqual(saved.content, "Opening lines.[^one]")
            XCTAssertEqual(saved.footnotes, field)
        }
    }

    /// Sent to another device, put aside as a conflict, or brought in as
    /// Markdown, they arrive as they were written.
    func testSharedAndImportedFootnotesKeepTheirForm() async throws {
        let store = try await claimedStore()
        for (i, field) in Self.macFootnotes.enumerated() {
            try await storeFromMac(field, id: "mac\(i)", in: store)
            let entry = try await store.writing(id: "mac\(i)", in: "journal")
            let writing = try XCTUnwrap(entry?.toDevotional())
            let data = try JSONEncoder().encode(writing)
            let json = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
            XCTAssertEqual(json["footnotes"] as? [String], [field], "as the Mac shares them")
            var received = try JSONDecoder().decode(Devotional.self, from: data)
            XCTAssertEqual(received, writing)
            received.meta.id = "shared\(i)"
            try await store.saveNew(received, moduleId: "journal", publishing: false)
            let shared = try await held("shared\(i)", in: store)
            XCTAssertEqual(shared.footnotes, field)
        }
        // This app's own list, which the library would keep as words alone.
        var listed = draft(id: "listed")
        listed.markdownContent = "Read.[^one]"
        listed.footnotes = [DevotionalFootnote(id: "one", content: .plain("A footnote."))]
        try await store.saveNew(listed, moduleId: "journal", publishing: false)
        let saved = try await held("listed", in: store)
        XCTAssertEqual(saved.footnotes, "[^one]: A footnote.")

        let markdown = "# Writing\n\n## Imported\n\nRead.[^1] And.[^2]\n\n### Footnotes\n\n[^2]: Second.\n\n[^1]: First.\n    More."
        _ = try await MarkdownConverter.importDevotionalsFromMarkdown(markdown, moduleId: "journal", store: store)
        let all = try await store.all(moduleId: "journal")
        let imported = try await held(XCTUnwrap(all.first { $0.title == "Imported" }).id, in: store)
        XCTAssertEqual(imported.footnotes, "[^2]: Second.\n\n[^1]: First.\n    More.")
    }

    /// The page writes the text its own way, as it does for each edit made on it.
    @MainActor func testAFootnoteAddedOnThePageLeavesTheFieldsAsTheyWere() async throws {
        let store = try await claimedStore()
        let (web, bridge) = try await editor()
        defer { web.configuration.userContentController.removeScriptMessageHandler(forName: "tiptapBridge") }
        bridge.setMode("edit")
        let field = "[^one]: First.\n\n    More.\n[^2]: Second."
        for blocks in [nil, Self.macBlocks] {
            try await storeFromMac(field, body: blocks == nil ? "Opening words.[^one]" : Self.macBlocksText, blocks: blocks, in: store)
            let entry = try await store.writing(id: "mac", in: "journal")
            let writing = try XCTUnwrap(entry?.toDevotional())
            let text = Devotional.Opened(writing).text
            bridge.load(text)
            bridge.insertFootnote("Added.", avoiding: writing.takenFootnoteNumbers(in: text))
            let read = try await web.evaluateJavaScript("window.editorAPI.getContent()") as? String
            let page = try XCTUnwrap(read)
            XCTAssertTrue(page.contains("[^3]: Added."), page)
            try await edit(in: store) { _ in page }
            let saved = try await held(in: store)
            XCTAssertEqual(saved.footnotes, blocks == nil ? field : field + "\n\n[^3]: Added.")
            XCTAssertEqual(saved.content.contains("[^3]: Added."), blocks == nil, saved.content)
            XCTAssertFalse(saved.content.contains("---"), saved.content)
        }
    }

    /// The page numbers footnotes itself, and keeps a number it has shown.
    @MainActor func testANewFootnoteTakesNoNumberThePageShows() async throws {
        let store = try await claimedStore()
        let (web, bridge) = try await editor()
        defer { web.configuration.userContentController.removeScriptMessageHandler(forName: "tiptapBridge") }
        bridge.setMode("edit")
        func page() async throws -> String {
            let read = try await web.evaluateJavaScript("window.editorAPI.getContent()") as? String
            return try XCTUnwrap(read)
        }
        let field = "[^one]: First.\n\n[^two]: Second."
        for blocks in [nil, Self.macBlocks] {
            // In the body, or beneath blocks.
            try await storeFromMac(blocks == nil ? nil : field,
                                   body: blocks == nil ? "Read.[^one] And.[^two]\n\n" + field : Self.macBlocksText,
                                   blocks: blocks, in: store)
            let entry = try await store.writing(id: "mac", in: "journal")
            let writing = try XCTUnwrap(entry?.toDevotional())
            let text = Devotional.Opened(writing).text
            bridge.load(text)
            bridge.insertFootnote("Added.", avoiding: writing.takenFootnoteNumbers(in: text))
            var shown = try await page()
            XCTAssertTrue(shown.contains("[^3]: Added."), shown)
            for words in ["[^one]: First.", "[^two]: Second."] { XCTAssertTrue(shown.contains(words), shown) }
            try await edit(in: store) { [shown] _ in shown }
            let saved = try await held(in: store)
            XCTAssertEqual(saved.footnotes, blocks == nil ? nil : field + "\n\n[^3]: Added.")
            XCTAssertEqual(LampDevotionalFootnotes.numbered(content: saved.content, footnotes: saved.footnotes).footnotes.count, 3)

            // With the first gone, the second is still shown as 2.
            bridge.load(text)
            _ = try await web.evaluateJavaScript("window.editorAPI.removeFootnote('one'); true")
            shown = try await page()
            XCTAssertFalse(shown.contains("First."), shown)
            bridge.insertFootnote("Added.", avoiding: writing.takenFootnoteNumbers(in: shown))
            shown = try await page()
            XCTAssertTrue(shown.contains("[^3]: Added.") && shown.contains("[^two]: Second."), shown)
        }
    }

    func testTheNumbersANewFootnoteCannotHave() {
        var writing = draft()
        XCTAssertEqual(writing.takenFootnoteNumbers(in: "One.[^2]"), [0, 2])
        writing.footnotesText = "[^one]: First.\n[^4]: Fourth."
        XCTAssertEqual(writing.takenFootnoteNumbers(in: "One.[^2]"), [0, 1, 2, 4])
        writing.footnotesText = nil
        writing.footnotes = [DevotionalFootnote(id: "7", content: .plain("Listed."))]
        XCTAssertEqual(writing.takenFootnoteNumbers(in: "One."), [0, 1, 7])
    }

    /// The largest number there is has none after it.
    @MainActor func testAFootnoteIsAddedBesideTheLargestNumber() async throws {
        let (web, bridge) = try await editor()
        defer { web.configuration.userContentController.removeScriptMessageHandler(forName: "tiptapBridge") }
        bridge.setMode("edit")
        var writing = draft()
        writing.footnotesText = "[^\(Int.max)]: Last."
        bridge.load("One.[^\(Int.max)]")
        bridge.insertFootnote("Added.", avoiding: writing.takenFootnoteNumbers(in: "One.[^\(Int.max)]"))
        let read = try await web.evaluateJavaScript("window.editorAPI.getContent()") as? String
        XCTAssertTrue(try XCTUnwrap(read).contains("[^2]: Added."), read ?? "")
    }

    /// This app's own list says as much for itself as the field's text does.
    func testAListedFootnoteStaysWhereTheBodySaysOtherwise() async throws {
        let body = "Read.[^a] And.[^b]\n\n[^a]: New.\n\n[^b]: Same.\n\n    More."
        let list = [("a", "Old."), ("b", "Same."), ("b", "Same.\n\nMore.")]
            .map { DevotionalFootnote(id: $0.0, content: .plain($0.1)) }
        // Received from another device.
        let store = try await claimedStore()
        var received = draft(id: "mac")
        received.markdownContent = body
        received.footnotes = list
        try await store.saveNew(received, moduleId: "journal", publishing: false)
        var saved = try await held(in: store)
        XCTAssertEqual(saved.footnotes, "[^a]: Old.\n\n[^b]: Same.")
        XCTAssertEqual(saved.content, body)
        // Edited: the body's words change, and then go.
        for change in ["[^a]: Newer.", ""] {
            try await edit(in: store) { $0.replacing(/\[\^a\]: New.*/, with: change) }
            saved = try await held(in: store)
            XCTAssertEqual(saved.footnotes, "[^a]: Old.\n\n[^b]: Same.")
        }
    }

    /// An earlier version listed whatever stood after `[^label]:` in the body.
    /// Only a list that's all of that, and nothing else, came from there.
    func testAListSaysNothingOnlyWhereItsAllReadFromTheBody() async throws {
        let store = try await moved()
        let said = "As he said[^a]: never.", note = "[^a]: Different."
        for (i, body) in ["\(said)\n\n\(note)", "\(note)\n\n\(said)"].enumerated() {
            for (kind, list, expected) in [
                ("read", try XCTUnwrap(MarkdownDevotionalConverter.parseFootnotes(from: body)), nil),
                ("its own", [DevotionalFootnote(id: "a", content: .plain("never."))], "[^a]: never."),
            ] as [(String, [DevotionalFootnote], String?)] {
                var row = self.row("\(kind) \(i)", content: body)
                row.footnotesJson = StoredJSON.string(list)
                try await store.saveNew(XCTUnwrap(row.toDevotional()), moduleId: "journal", publishing: false)
                try await edit(row.id, in: store, title: "Renamed")
                try await edit(row.id, in: store) { $0.replacingOccurrences(of: "never", with: "always") }
                let saved = try await held(row.id, in: store)
                XCTAssertEqual(saved.title, "Renamed", "\(kind), \(body)")
                XCTAssertEqual(saved.footnotes, expected, "\(kind), \(body)")
            }
        }
    }

    /// Only the first of a label is shown, so only that one is edited.
    func testAnEditTouchesOnlyTheDefinitionShown() async throws {
        let store = try await claimedStore()
        let field = "[^a]: First.\n[^b]: Other.\n[^a]: Different."
        for (words, becomes) in [("", "[^b]: Other.\n[^a]: Different."),
                                 ("[^a]: Changed.", "[^a]: Changed.\n[^b]: Other.\n[^a]: Different.")] {
            try await storeFromMac(field, body: Self.macBlocksText, blocks: Self.macBlocks, in: store)
            try await edit(in: store) { $0.replacingOccurrences(of: "[^a]: First.", with: words) }
            let saved = try await held(in: store)
            XCTAssertEqual(saved.footnotes, becomes)
        }
        // Beside a body that said the same as the first.
        try await storeFromMac(field, body: "Read.[^a]\n\n[^a]: First.", in: store)
        try await edit(in: store) { $0.replacingOccurrences(of: "\n\n[^a]: First.", with: "") }
        let beside = try await held(in: store)
        XCTAssertEqual(beside.footnotes, "[^b]: Other.\n[^a]: Different.")
    }

    /// An example of a footnote isn't one.
    func testADefinitionInCodeIsAnExample() async throws {
        let examples = ["```\n[^a]: Example.\n```", "~~~\n[^a]: Example.\n~~~", "\t[^a]: Example."]
        for example in examples {
            XCTAssertTrue(Devotional.footnotes(definedIn: "Write:\n\n\(example)\n\nSo.").isEmpty, example)
            let file = "Write:\n\n\(example)\n\nRead.[^a]\n\n[^a]: Real note."
            let read = MarkdownDevotionalConverter.parseMarkdown(file)
            XCTAssertEqual(read.markdownContent, file)
            XCTAssertEqual(read.footnotes?.map(\.plainText), ["Real note."], example)

            // Taking the example out says nothing of the field's footnote.
            let store = try await claimedStore()
            try await storeFromMac("[^a]: Example.\n[^b]: Other.", body: "Write:\n\n\(example)\n\nRead.[^a]", in: store)
            try await edit(in: store) { $0.replacingOccurrences(of: example + "\n\n", with: "") }
            let saved = try await held(in: store)
            XCTAssertEqual(saved.content, "Write:\n\nRead.[^a]")
            XCTAssertEqual(saved.footnotes, "[^a]: Example.\n[^b]: Other.")

            // Blocks have no code. Core leaves the line out of them, so it's
            // kept as a note, where the real one still comes first.
            try await storeFromMac("[^a]: Real note.", body: Self.macBlocksText, blocks: Self.macBlocks, in: store)
            try await edit(in: store) { $0.replacingOccurrences(of: "\n\n[^a]", with: "\n\n\(example)\n\n[^a]") }
            let blocks = try await held(in: store)
            XCTAssertEqual(blocks.footnotes, "[^a]: Real note.\n\n[^a]: Example.", example)
            // The same where both come in one edit.
            try await storeFromMac(nil, body: Self.macBlocksText, blocks: Self.macBlocks, in: store)
            try await edit(in: store) { $0 + "\n\n\(example)\n\n[^a]: Real note." }
            let both = try await held(in: store)
            XCTAssertEqual(both.footnotes, "[^a]: Real note.\n\n[^a]: Example.", example)
        }
    }

    func testAParagraphBreakIsAChange() async throws {
        let store = try await claimedStore()
        let joined = "[^a]: First.\n    Second.", apart = "[^a]: First.\n\n    Second."
        for (from, to) in [(joined, apart), (apart, joined)] {
            try await storeFromMac(from, body: Self.macBlocksText, blocks: Self.macBlocks, in: store)
            try await edit(in: store) { String($0[..<$0.range(of: "[^a]")!.lowerBound]) + to }
            let saved = try await held(in: store)
            XCTAssertEqual(saved.footnotes, to)
        }
        // The body's paragraphs aren't the field's lines.
        try await storeFromMac(joined, body: "Read.[^a]\n\n\(apart)", id: "both", in: store)
        try await edit("both", in: store) { $0.replacingOccurrences(of: "\n\n\(apart)", with: "") }
        let both = try await held("both", in: store)
        XCTAssertEqual(both.footnotes, joined)
    }

    /// The library holds a list from this app as its words alone. They're the
    /// body's own only where its definitions say them, each of its own label.
    func testAPlainFieldIsTheBodysOnlyWhereItsDefinitionsSaySo() async throws {
        let store = try await claimedStore()
        let bodies = [
            ("As he said[^one]: never.", "never."),
            ("Read.[^one]\n\n[^one]: First.\n\n    More.\n[^one]: Second.", "First.\n\nSecond."),
        ]
        for (body, field) in bodies {
            try await storeFromMac(field, body: body, in: store)
            try await edit(in: store) { $0.replacingOccurrences(of: "never", with: "always").replacingOccurrences(of: "Second", with: "Last") }
            let saved = try await held(in: store)
            XCTAssertEqual(saved.footnotes, field, body)
        }
    }

    /// A rule is the person's own: the page draws its own above footnotes.
    func testARuleIsKeptAsItsWritten() async throws {
        let store = try await claimedStore()
        for end in ["\n", "\r\n"] {
            try await storeFromMac("[^one]: First.", body: Self.macBlocksText, blocks: Self.macBlocks, in: store)
            let entry = try await store.writing(id: "mac", in: "journal")
            var writing = try XCTUnwrap(entry?.toDevotional())
            let opened = Devotional.Opened(writing)
            let body = "*Opening* words.[^one]\n\nSecond part."
            XCTAssertEqual(opened.text, body + "\n\n[^one]: First.")
            // A rule of their own above the footnote, which then goes, each
            // text saved twice without opening it again.
            for text in [body + "\n\n---\n\n[^one]: First.", body + "\n\n---"] {
                let text = text.replacingOccurrences(of: "\n", with: end)
                var saves: [DevotionalEntry] = []
                for _ in 0..<2 {
                    try writing.take(text, from: opened)
                    saves.append(DevotionalEntry(from: writing, moduleId: "journal"))
                }
                XCTAssertEqual(saves[0].contentJson, saves[1].contentJson)
                XCTAssertEqual(saves[0].footnotesJson, saves[1].footnotesJson)
                XCTAssertEqual(writing.content.allBlocks.map { $0.content?.text }, ["Opening words.", "Second part.", "---"])
                XCTAssertEqual(writing.footnotesText, text.contains("First") ? "[^one]: First." : nil)
            }
        }
        for file in ["Read.\n\n---", "Read.\r\n\r\n---\r\n"] {
            let read = MarkdownDevotionalConverter.parseMarkdown(file)
            XCTAssertEqual(MarkdownDevotionalConverter.contentToMarkdown(read), "Read.\n\n---")
        }
    }

    /// A Markdown file with footnotes is kept as it's written.
    func testAMarkdownFilesFootnotesAreKeptWhole() async throws {
        let text = "Read.[^1]\n\n---\n\n[^1]: First.\n\n    More."
        for top in ["", "---\ntitle: \"Read\"\n---\n\n"] {
            for end in ["\n", "\r\n"] {
                let read = MarkdownDevotionalConverter.parseMarkdown((top + text).replacingOccurrences(of: "\n", with: end))
                XCTAssertEqual(read.markdownContent, text)
                XCTAssertEqual(read.footnotes, [DevotionalFootnote(id: "1", content: .plain("First.\n\nMore."))])
                let store = try await claimedStore()
                try await store.saveNew(read, moduleId: "journal", publishing: false)
                let saved = try await held(read.id, in: store)
                XCTAssertEqual(saved.content, text)
                XCTAssertNil(saved.footnotes)
                // Sent out again, they're there once.
                let sent = MarkdownDevotionalConverter.devotionalToMarkdown(read)
                XCTAssertEqual(sent.components(separatedBy: "First.").count, 2, sent)
            }
        }
    }

    // MARK: Footnotes through a session of the editor

    /// The bodies a writing can have, as they're stored. Those kept as
    /// Markdown define note a.
    private static let sessionMarkdown = "Opening words.[^a] And.[^b]\n\nSecond part.\n\n[^a]: Alpha body."
    private static let sessionParagraph = StoredJSON.string(DevotionalContent.blocks([.paragraph(sessionMarkdown)]))
    private static let sessionBlocks = #"[{"content":{"annotations":[{"data":{"style":"italic"},"end":7,"start":0,"type":"emphasis"}],"footnote_refs":[{"id":"b","offset":14}],"text":"Opening words."},"type":"paragraph"},{"content":{"text":"Second part."},"type":"paragraph"}]"#
    private static let sessionSections = #"{"introduction":[{"content":{"footnote_refs":[{"id":"b","offset":14}],"text":"Opening words."},"type":"paragraph"}],"sections":[{"blocks":[{"content":{"text":"Second part."},"type":"paragraph"}],"id":"s","level":2,"title":"Middle"}]}"#

    /// What the footnotes field can hold, as it's stored, and the notes in it.
    private static let sessionFields: [(name: String, stored: String?, notes: [(label: String, words: String)])] = [
        ("no field", nil, []),
        ("one definition", text("[^b]: Beta field."), [("b", "Beta field.")]),
        ("a second paragraph", text("[^b]: Beta field.\n\n    Epsilon too.\n[^c]: Gamma field."),
         [("b", "Beta field. Epsilon too."), ("c", "Gamma field.")]),
        ("a label twice", text("[^b]: Beta field.\n[^c]: Gamma field.\n[^b]: Delta hidden."),
         [("b", "Beta field."), ("c", "Gamma field."), ("b", "Delta hidden.")]),
        ("plain words", text("Omega remark."), [("", "Omega remark.")]),
        ("words above definitions", text("Omega remark.\n\nSigma too.\n\n[^b]: Beta field."),
         [("", "Omega remark. Sigma too."), ("b", "Beta field.")]),
        ("a list, the body's words", #"[{"content":"Alpha body.","id":"a"}]"#, [("a", "Alpha body.")]),
        ("a list, other words", #"[{"content":"Kappa listed.","id":"a"}]"#, [("a", "Kappa listed.")]),
        ("a list, the body's words under b", #"[{"content":"Alpha body.","id":"b"}]"#, [("b", "Alpha body.")]),
    ]
    private static func text(_ field: String) -> String { StoredJSON.string(field) ?? "" }

    /// What the person does first. The label is the first note's on the page.
    private enum SessionEdit: String, CaseIterable {
        case nothing, title, word, delete, change, add, addA = "add another a", addB = "add another b"

        func callAsFunction(_ page: String, first label: String?) -> String {
            func replacingFirst(_ with: String) -> String {
                guard let label, let start = page.range(of: "\n\n[^\(label)]:") else { return page }
                let end = page[start.upperBound...].range(of: "\n\n[^")?.lowerBound
                    ?? page[start.upperBound...].range(of: "\n[^")?.lowerBound ?? page.endIndex
                return page.replacingCharacters(in: start.lowerBound..<end, with: with)
            }
            switch self {
            case .nothing, .title: return page
            case .word: return page.replacingOccurrences(of: "Second", with: "Later")
            case .delete: return replacingFirst("")
            case .change: return replacingFirst("\n\n[^\(label ?? "")]: Zeta changed.")
            case .add: return page + "\n\n[^9]: Nu added."
            case .addA: return page + "\n\n[^a]: Nu added."
            case .addB: return page + "\n\n[^b]: Nu added."
            }
        }
    }

    /// A writing open in the editor, which takes many saves of one page.
    private struct Session {
        let store: WritingStore, id: String
        var writing: Devotional
        let opened: Devotional.Opened

        init(_ id: String, in store: WritingStore) async throws {
            (self.id, self.store) = (id, store)
            let entry = try await store.writing(id: id, in: "journal")
            writing = try XCTUnwrap(entry?.toDevotional())
            opened = Devotional.Opened(writing)
        }

        /// Saves what the page holds, and gives the row. The view can take
        /// the text more than once for one save.
        mutating func save(_ page: String, _ name: String) async throws -> DevotionalEntry {
            var taken: [DevotionalEntry] = []
            for _ in 0..<2 {
                try writing.take(page, from: opened)
                taken.append(DevotionalEntry(from: writing, moduleId: "journal"))
            }
            XCTAssertEqual(taken[0].contentJson, taken[1].contentJson, "\(name): taken twice")
            XCTAssertEqual(taken[0].footnotesJson, taken[1].footnotesJson, "\(name): taken twice")
            guard case .saved(let second) = try await store.saveHeld(writing, moduleId: "journal", over: writing.meta.lastModified) else {
                XCTFail("\(name): not saved")
                return taken[1]
            }
            writing.meta.lastModified = second
            let row = try await store.writing(id: id, in: "journal")
            return try XCTUnwrap(row)
        }
    }

    /// The notes a text defines, in core's reading, as label and words.
    private func notes(_ content: String, _ field: String? = nil) -> [String: String] {
        let read = LampDevotionalFootnotes.numbered(content: content, footnotes: field)
        return Dictionary(read.footnotes.map { ($0.label, words($0.content)) }) { first, _ in first }
    }

    private func words(_ text: String) -> String { text.split(whereSeparator: \.isWhitespace).joined(separator: " ") }

    /// Opened once, edited and saved, edited elsewhere and saved again, then
    /// reopened and saved as it is. A failure is named for its field, first
    /// edit and step.
    @MainActor private func checkSessions(ofBody body: String, definesA: Bool) async throws {
        let store = try await claimedStore()
        for (place, field) in Self.sessionFields.enumerated() {
            for edit in SessionEdit.allCases {
                let name = "\(field.name) / \(edit.rawValue)"
                let id = "\(place)-\(edit)"
                var row = DevotionalEntry(id: id, moduleId: "journal", title: "Session", content: "", lastModified: 42)
                (row.contentJson, row.footnotesJson) = (body, field.stored)
                try await store.saveNew(XCTUnwrap(row.toDevotional()), moduleId: "journal", publishing: false)

                var session = try await Session(id, in: store)
                let shown = LampDevotionalFootnotes.numbered(content: session.opened.text, footnotes: nil).footnotes
                let first = shown.first { session.opened.text.contains("\n\n[^\($0.label)]:") }
                let page = edit(session.opened.text, first: first?.label)
                if edit == .title { session.writing.meta.title = "Renamed" }
                _ = try await session.save(page, name)
                let last = page.replacingOccurrences(of: "Opening", with: "Opened")
                let saved = try await session.save(last, name)
                let again = try await session.save(last, name)
                var reopened = try await Session(id, in: store)
                let after = try await reopened.save(reopened.opened.text, name)
                for (step, other) in [("saved again", again), ("reopened", after)] {
                    XCTAssertEqual(other.contentJson, saved.contentJson, "\(name): \(step)")
                    XCTAssertEqual(other.footnotesJson, saved.footnotesJson, "\(name): \(step)")
                }

                // Every note opened or typed and not deleted is there once.
                var kept = field.notes.map { "\($0.label): \($0.words)" }
                if definesA, !kept.contains("a: Alpha body.") { kept.insert("a: Alpha body.", at: 0) }
                var expected = kept.map { String($0.drop { $0 != ":" }.dropFirst(2)) }
                if let first, [.delete, .change].contains(edit), let gone = expected.firstIndex(of: words(first.content)) {
                    expected.remove(at: gone)
                    if edit == .change { expected.append("Zeta changed.") }
                }
                if [.add, .addA, .addB].contains(edit) { expected.append("Nu added.") }
                expected += ["Opened", edit == .word ? "Later part." : "Second part."]
                let stored = saved.contentJson + "\n" + (saved.footnotesJson ?? "")
                for word in ["Alpha", "Beta", "Epsilon", "Gamma", "Delta", "Omega", "Sigma", "Kappa", "Zeta", "Nu", "Opened", "part"] {
                    XCTAssertEqual(
                        stored.components(separatedBy: word).count - 1,
                        expected.filter { $0.contains(word) }.count, "\(name): \(word) in \(stored)"
                    )
                }

                // Every note on the page has its words under its label.
                let writing = try XCTUnwrap(saved.toDevotional())
                let own = writing.footnotesText ?? MarkdownDevotionalConverter.footnotesToMarkdown(writing.ownFootnotes)
                let held = notes(MarkdownDevotionalConverter.bodyToMarkdown(writing), own), seen = notes(reopened.opened.text)
                for (label, note) in notes(last) {
                    XCTAssertEqual(seen[label], note, "\(name): \(label) once reopened, in \(reopened.opened.text)")
                    // Words above the definitions have no label of their own.
                    guard label != "1" else { continue }
                    XCTAssertEqual(held[label], note, "\(name): \(label) as stored, in \(stored)")
                }
            }
        }
    }

    @MainActor func testSessionsOfAMarkdownWriting() async throws {
        try await checkSessions(ofBody: Self.sessionMarkdown, definesA: true)
    }

    @MainActor func testSessionsOfALoneParagraph() async throws {
        try await checkSessions(ofBody: XCTUnwrap(Self.sessionParagraph), definesA: true)
    }

    /// The library keeps a lone plain paragraph as its Markdown, so its
    /// footnotes are read against it in the old table too.
    func testALoneParagraphHasTheFootnotesOfItsMarkdown() throws {
        for field in Self.sessionFields {
            let read = try [Self.sessionMarkdown, XCTUnwrap(Self.sessionParagraph)].map { body in
                var row = DevotionalEntry(id: "read", moduleId: "journal", title: "Read", content: "", lastModified: 42)
                (row.contentJson, row.footnotesJson) = (body, field.stored)
                return try XCTUnwrap(row.toDevotional(), field.name)
            }
            XCTAssertEqual(read[0].footnotes, read[1].footnotes, field.name)
            XCTAssertEqual(read[0].footnotesText, read[1].footnotesText, field.name)
        }
    }

    @MainActor func testSessionsOfAWritingKeptAsBlocks() async throws {
        try await checkSessions(ofBody: Self.sessionBlocks, definesA: false)
    }

    @MainActor func testSessionsOfAWritingKeptAsSections() async throws {
        try await checkSessions(ofBody: Self.sessionSections, definesA: false)
    }

    /// What was on the page is known until another writing is: words taken
    /// out, saved, and put back leave the writing as it was.
    func testWordsPutBackLeaveTheWritingAsItWas() throws {
        for (kind, body) in [("Markdown", Self.sessionMarkdown), ("blocks", Self.sessionBlocks), ("sections", Self.sessionSections)] {
            for field in Self.sessionFields {
                var row = DevotionalEntry(id: "back", moduleId: "journal", title: "Back", content: "", lastModified: 42)
                (row.contentJson, row.footnotesJson) = (body, field.stored)
                var writing = try XCTUnwrap(row.toDevotional())
                let opened = Devotional.Opened(writing)
                func stored(_ text: String) throws -> [String?] {
                    try writing.take(text, from: opened)
                    let row = DevotionalEntry(from: writing, moduleId: "journal")
                    return [row.contentJson, row.footnotesJson]
                }
                let first = try stored(opened.text)
                _ = try stored("Nothing left.")
                XCTAssertEqual(try stored(opened.text), first, "\(kind) / \(field.name)")
            }
        }
    }

    /// Every shape, given to the page and read back from it.
    @MainActor func testThePageGivesBackEveryNoteItsGiven() async throws {
        let (web, bridge) = try await editor()
        defer { web.configuration.userContentController.removeScriptMessageHandler(forName: "tiptapBridge") }
        bridge.setMode("edit")
        for (kind, body) in [("Markdown", Self.sessionMarkdown), ("blocks", Self.sessionBlocks), ("sections", Self.sessionSections)] {
            for field in Self.sessionFields {
                let name = "\(kind) / \(field.name)"
                var row = DevotionalEntry(id: "page", moduleId: "journal", title: "Page", content: "", lastModified: 42)
                (row.contentJson, row.footnotesJson) = (body, field.stored)
                var writing = try XCTUnwrap(row.toDevotional())
                let opened = Devotional.Opened(writing)
                bridge.load(opened.text)
                let read = try await web.evaluateJavaScript("window.editorAPI.getContent()") as? String
                let page = try XCTUnwrap(read, name)
                XCTAssertEqual(notes(page), notes(opened.text), "\(name): \(page)")
                // In the page's order, which is that of the markers.
                XCTAssertEqual(words(page).split(separator: " ").sorted(), words(opened.text).split(separator: " ").sorted(), name)
                try writing.take(page, from: opened)
                let saved = DevotionalEntry(from: writing, moduleId: "journal")
                XCTAssertEqual(saved.footnotesJson, kind == "Markdown" && field.name == "a list, the body's words" ? nil : field.stored, name)
            }
        }
    }

    /// Several lines typed for one note are its lines, set in beneath the first.
    @MainActor func testANoteOfSeveralLinesKeepsItsWords() async throws {
        let (web, bridge) = try await editor()
        defer { web.configuration.userContentController.removeScriptMessageHandler(forName: "tiptapBridge") }
        bridge.setMode("edit")
        for (note, lines) in [("First. Second.", "First. Second."), ("First.\nSecond.", "First.\n    Second."),
                              (" First.\r\n\n  Second.\n", "First.\n    \n    Second.")] {
            bridge.load("Read.")
            bridge.insertFootnote(note, avoiding: [0])
            let read = try await web.evaluateJavaScript("window.editorAPI.getContent()") as? String
            XCTAssertEqual(read, "[^1]Read.\n\n[^1]: \(lines)")
            XCTAssertEqual(notes(read ?? ""), ["1": "First. Second."], note)
            bridge.load(read ?? "")
            let again = try await web.evaluateJavaScript("window.editorAPI.getContent()") as? String
            XCTAssertEqual(again, read)
        }
    }

    /// The first note's number deleted, its words are still that note, in a
    /// writing kept either way.
    @MainActor func testANoteKeepsItsWordsWhenItsNumberIsDeleted() async throws {
        let (web, bridge) = try await editor()
        defer { web.configuration.userContentController.removeScriptMessageHandler(forName: "tiptapBridge") }
        bridge.setMode("edit")
        for blocks in [false, true] {
            var writing = draft()
            let field = "[^one]: Keep these words.\n\n    More.\n[^two]: Other."
            if blocks {
                writing.content = try JSONDecoder().decode(DevotionalContent.self, from: Data(Self.macBlocks.utf8))
                writing.markdownContent = nil
                writing.footnotesText = field
            } else {
                writing.markdownContent = "Opening words.[^one]\n\n\(field)"
            }
            let opened = Devotional.Opened(writing)
            bridge.load(opened.text)
            let read = try await web.evaluateJavaScript("""
                (() => {
                  const { commands, state } = document.querySelector('.ProseMirror').editor
                  state.doc.descendants((node, at) => {
                    if (node.type.name === 'footnoteDefinition') commands.deleteRange({ from: at + 1, to: at + 5 })
                  })
                  return [document.querySelector('.footnote-definition').textContent, window.editorAPI.getContent()]
                })()
                """) as? [String]
            XCTAssertEqual(read?.first?.hasPrefix("Keep these words."), true, "\(read ?? [])")
            try writing.take(XCTUnwrap(read?.last), from: opened)
            let entry = DevotionalEntry(from: writing, moduleId: "journal")
            let page = try Devotional.Opened(XCTUnwrap(entry.toDevotional())).text
            XCTAssertEqual(notes(page), ["one": "Keep these words. More.", "two": "Other."], page)
        }
    }

    /// The view that writes gives the page its text as a document of its
    /// own, and another in its place, so no undo brings back the last.
    @MainActor func testNoUndoGoesBackPastTheTextThePageWasGiven() async throws {
        let shown = PageHost.Shown(text: "Mercy came.", mode: .visual)
        let hosted = Hosted(PageHost(shown: shown))
        defer { hosted.close() }
        try await hosted.eventually("the page") { await hosted.pageText() == "Mercy came." && shown.coordinator != nil }
        let bridge = try XCTUnwrap(shown.coordinator)
        func undo() async throws -> String? {
            _ = try await XCTUnwrap(hosted.find(WKWebView.self))
                .evaluateJavaScript("document.querySelector('.ProseMirror').editor.commands.undo()")
            return await hosted.pageText()
        }
        let first = try await undo()
        XCTAssertEqual(first, "Mercy came.")
        let newer = "One bright day.[^a]\n\n[^a]: Newer."
        let review = LampWritingReview(writingID: "w").markingAssistantChange(from: "One dark day.[^a]\n\n[^a]: Newer.", to: newer)
        bridge.setReviewMarks(review.markedMarkdown(in: newer),
                              changes: review.changes(in: newer, ranges: review.highlightedRanges(in: newer)))
        bridge.load(newer)
        let marked = try await XCTUnwrap(hosted.find(WKWebView.self))
            .evaluateJavaScript("document.querySelector('.review-mark')?.textContent") as? String
        XCTAssertEqual(marked, "bright")
        let second = try await undo()
        XCTAssertEqual(second, newer)
        shown.mode = .markdown
        try await hosted.eventually("Markdown") {
            try await hosted.find(WKWebView.self)?.evaluateJavaScript(
                "document.getElementById('markdown-editor').style.display") as? String == "block"
        }
        bridge.load("#### Four")
        let raw = await hosted.pageText()
        XCTAssertEqual(raw, "#### Four")
    }

    /// Typed in Markdown and left before the page's pause is up, the text is
    /// reported as it was typed, and nothing after it says otherwise.
    @MainActor func testLeavingMarkdownReportsWhatWasTyped() async throws {
        let shown = PageHost.Shown(text: "Mercy came.", mode: .markdown)
        let hosted = Hosted(PageHost(shown: shown))
        defer { hosted.close() }
        try await hosted.eventually("Markdown") {
            try await hosted.find(WKWebView.self)?.evaluateJavaScript(
                "document.getElementById('markdown-editor')?.style.display") as? String == "block"
        }
        for typed in ["#### Four\n\n__Bold__[^a]\n\n[^a]: Pasted.", "Then *this*."] {
            _ = try await XCTUnwrap(hosted.find(WKWebView.self)).evaluateJavaScript("""
                (() => {
                  const area = document.getElementById('markdown-editor')
                  area.value = \(XCTUnwrap(StoredJSON.string(typed)))
                  area.dispatchEvent(new Event('input'))
                })(); true
                """)
            shown.reading = true
            try await hosted.eventually("the report") { shown.text == typed }
            try await Task.sleep(for: .milliseconds(500))
            XCTAssertEqual(shown.text, typed)
            XCTAssertEqual(shown.reports, [typed])
            // Taken in the turn it comes, before any answer the page gives after it.
            shown.coordinator?.onContentChanged?("Next.")
            XCTAssertEqual(shown.text, "Next.")
            shown.reports = []
            shown.reading = false
            try await hosted.eventually("Markdown again") {
                try await hosted.find(WKWebView.self)?.evaluateJavaScript(
                    "document.getElementById('markdown-editor').style.display") as? String == "block"
            }
        }
    }

    /// A made-up writing's own view, on a store of its own.
    @MainActor private func hostedWriting(_ text: String) async throws -> (Hosted, WritingStore, id: String) {
        let id = UUID().uuidString, store = try await moved(row(id, title: "Hosted", content: text))
        let entry = try await store.writing(id: id, in: "journal")
        let writing = try XCTUnwrap(entry?.toDevotional())
        let hosted = Hosted(NavigationStack {
            DevotionalView(devotional: writing, moduleId: "journal", store: store, since: store.database.personalWrites.count)
        })
        try await hosted.eventually("the page") { await hosted.pageText()?.isEmpty == false }
        return (hosted, store, id)
    }

    /// Edits a hosted writing's page: `insert` adds words at its end, or takes them out again.
    @MainActor private func type(_ words: String, insert: Bool = true, in hosted: Hosted, markdown: Bool) async throws {
        _ = try await XCTUnwrap(hosted.find(WKWebView.self)).callAsyncJavaScript("""
            if (markdown) {
              const area = document.getElementById('markdown-editor')
              area.value = insert ? area.value + words : area.value.replace(words, '')
              area.dispatchEvent(new Event('input'))
              return
            }
            const { commands, state } = document.querySelector('.ProseMirror').editor
            let at = null
            state.doc.descendants((node, from) => {
              if (node.isText && insert && at === null) at = from + node.nodeSize
              if (node.isText && !insert && node.text.includes(words)) at = from + node.text.indexOf(words)
            })
            if (insert) commands.insertContentAt(at, words)
            else commands.deleteRange({ from: at, to: at + words.length })
            """, arguments: ["words": words, "insert": insert, "markdown": markdown], in: nil, contentWorld: .page)
    }

    @MainActor private func startEditing(_ hosted: Hosted, _ mode: String) async throws {
        try await hosted.modeChoice(mode).performWithSender(nil, target: nil)
        try await hosted.eventually(mode) {
            try await hosted.find(WKWebView.self)?.evaluateJavaScript("""
                document.getElementById('markdown-editor').style.display === 'block' ? 'Markdown Edit'
                  : document.querySelector('.ProseMirror').isContentEditable ? 'Visual Edit' : ''
                """) as? String == mode
        }
    }

    /// Shared before a save, and before the page has reported: the file has
    /// the words on the page, and nothing taken out of them.
    @MainActor func testASharedWritingHasTheWordsOnThePage() async throws {
        DevotionalView.autosaveIsHeld = true
        var given: [URL] = []
        DevotionalSharingManager.sharesInstead = { given.append($0) }
        defer {
            DevotionalView.autosaveIsHeld = false
            DevotionalSharingManager.sharesInstead = nil
        }
        enum Read: CaseIterable { case never, before, after }
        for mode in ["Visual Edit", "Markdown Edit"] {
            for reading in Read.allCases {
                given = []
                let name = "\(mode), read \(reading)"
                let (hosted, store, id) = try await hostedWriting("Opening words. Between us only.")
                defer { hosted.close() }
                try await startEditing(hosted, mode)
                let share = try await hosted.modeChoice("Share Writing File"), read = try await hosted.modeChoice("Read")
                let page = try XCTUnwrap(hosted.find(WKWebView.self))
                // The page reports only as editing ends.
                _ = try await page.evaluateJavaScript("window.later = window.setTimeout; window.setTimeout = () => 1; true")
                try await type(" Between us only.", insert: false, in: hosted, markdown: mode == "Markdown Edit")
                _ = try await page.evaluateJavaScript("window.setTimeout = window.later; true")
                // Both are asked of the page before it can answer either.
                let stuck = reading == .never ? nil : StuckPage(page, upTo: .seconds(4))
                try await hosted.eventually("the page stuck, \(name)") { stuck?.isHeld != false }
                if reading == .before {
                    read.performWithSender(nil, target: nil)
                    try await Task.sleep(for: .milliseconds(150))
                }
                share.performWithSender(nil, target: nil)
                if reading == .after {
                    try await Task.sleep(for: .milliseconds(150))
                    read.performWithSender(nil, target: nil)
                }
                if stuck != nil { try await Task.sleep(for: .milliseconds(150)) }
                stuck?.letGo()
                try await hosted.eventually("the file, \(name)") { !given.isEmpty }
                let url = try XCTUnwrap(given.first)
                defer { try? FileManager.default.removeItem(at: url) }
                let file = try String(contentsOf: url, encoding: .utf8)
                XCTAssertTrue(file.contains("Opening words."), name)
                XCTAssertFalse(file.contains("Between us"), name)
                guard reading == .never else { continue }
                // Nothing was saved for it.
                let stored = try await text(store, id)
                XCTAssertEqual(stored, "Opening words. Between us only.", name)
            }
        }
    }

    @MainActor func testAPictureTakenOutOfTheTextIsNotShared() async throws {
        DevotionalView.autosaveIsHeld = true
        var given: URL?
        DevotionalSharingManager.sharesInstead = { given = $0 }
        defer {
            DevotionalView.autosaveIsHeld = false
            DevotionalSharingManager.sharesInstead = nil
        }
        let store = try await claimedStore(), link = "![Map](lamp-media://abc/map.png)"
        try store.ensureMediaFolder(writingId: "abc", moduleId: "journal")
        try Data([1]).write(to: store.mediaFolder(writingId: "abc", moduleId: "journal").appendingPathComponent("map.png"))
        try await arrive("Opening words. \(link)", 100, in: store)
        let entry = try await store.writing(id: "abc", in: "journal")
        let writing = try XCTUnwrap(entry?.toDevotional())
        XCTAssertEqual(writing.media?.map(\.filename), ["map.png"])
        let hosted = Hosted(NavigationStack {
            DevotionalView(devotional: writing, moduleId: "journal", store: store, since: store.database.personalWrites.count)
        })
        defer { hosted.close() }
        try await hosted.eventually("the page") { await hosted.pageText()?.isEmpty == false }
        try await startEditing(hosted, "Markdown Edit")
        let share = try await hosted.modeChoice("Share Writing File")
        try await type(link, insert: false, in: hosted, markdown: true)
        share.performWithSender(nil, target: nil)
        try await hosted.eventually("the file") { given != nil }
        let url = try XCTUnwrap(given)
        defer { try? FileManager.default.removeItem(at: url) }
        // With a picture listed it would be an archive.
        let file = try String(contentsOf: url, encoding: .utf8)
        XCTAssertTrue(file.contains("Opening words."))
        XCTAssertFalse(file.contains("map.png"))
    }

    /// A page that doesn't answer may hold more taken out: said, and nothing
    /// is given.
    @MainActor func testAPageThatDoesNotAnswerSharesNothing() async throws {
        var given: [URL] = []
        DevotionalSharingManager.sharesInstead = { given.append($0) }
        defer { DevotionalSharingManager.sharesInstead = nil }
        let (hosted, _, _) = try await hostedWriting("Opening words.")
        defer { hosted.close() }
        try await startEditing(hosted, "Visual Edit")
        let share = try await hosted.modeChoice("Share Writing File")
        _ = hosted.spoken
        let stuck = StuckPage(try XCTUnwrap(hosted.find(WKWebView.self)), upTo: .seconds(20))
        defer { stuck.letGo() }
        try await hosted.eventually("the page stuck") { stuck.isHeld }
        share.performWithSender(nil, target: nil)
        try await hosted.eventually("what happened") { hosted.says("Not Shared") }
        XCTAssertTrue(stuck.isHeld)
        XCTAssertEqual(given.count, 0)
        // It slides in.
        try await Task.sleep(for: .milliseconds(800))
        keepShot("writing-not-shared", of: hosted)
    }

    /// Shared, and closed before the page answers: nothing comes up over
    /// what's shown next, nor writes over a file it's sharing.
    @MainActor func testAWritingClosedAsItIsSharedSharesNothing() async throws {
        var given: [URL] = []
        DevotionalSharingManager.sharesInstead = { given.append($0) }
        defer { DevotionalSharingManager.sharesInstead = nil }
        let store = try await claimedStore(), shown = HeldHost.Shown()
        let (hosted, line) = try await openHeld(store, in: shown)
        defer { hosted.close() }
        try await startEditing(hosted, "Visual Edit")
        let share = try await hosted.modeChoice("Share Writing File")
        let page = try XCTUnwrap(hosted.find(WKWebView.self))
        let stuck = StuckPage(page, upTo: .seconds(4))
        try await hosted.eventually("the page stuck") { stuck.isHeld }
        share.performWithSender(nil, target: nil)
        try await Task.sleep(for: .milliseconds(100))
        shown.isOpen = false
        try await hosted.eventually("the view to go") { line.putBack == nil }
        stuck.letGo()
        // Answered after what the share asked.
        _ = try await page.evaluateJavaScript("true")
        try await Task.sleep(for: .milliseconds(200))
        XCTAssertEqual(given.count, 0)
    }

    /// Editing is over for the view before the page has been told, and the
    /// page still holds words it hasn't reported.
    @MainActor func testAWritingSharedBeforeThePageKnowsEditingIsOverHasItsWords() async throws {
        DevotionalView.autosaveIsHeld = true
        var given: [URL] = []
        DevotionalSharingManager.sharesInstead = { given.append($0) }
        defer {
            DevotionalView.autosaveIsHeld = false
            DevotionalSharingManager.sharesInstead = nil
        }
        let (hosted, _) = try await openHeld(try await claimedStore())
        defer { hosted.close() }
        try await startEditing(hosted, "Visual Edit")
        let share = try await hosted.modeChoice("Share Writing File")
        try await hosted.modeChoice("Read").performWithSender(nil, target: nil)
        try await hosted.eventually("reading") { await hosted.pageTakesTyping() == false }
        // As the page is before it's told.
        let page = try XCTUnwrap(hosted.find(WKWebView.self))
        let bridge = try XCTUnwrap(page.navigationDelegate as? TipTapEditorCoordinator)
        bridge.setMode("edit")
        _ = try await page.evaluateJavaScript("window.later = window.setTimeout; window.setTimeout = () => 1; true")
        try await type(" Later.", in: hosted, markdown: false)
        _ = try await page.evaluateJavaScript("window.setTimeout = window.later; true")
        share.performWithSender(nil, target: nil)
        try await Task.sleep(for: .milliseconds(500))
        bridge.setMode("read")
        try await hosted.eventually("the file") { !given.isEmpty }
        let url = try XCTUnwrap(given.first)
        defer { try? FileManager.default.removeItem(at: url) }
        XCTAssertTrue(try String(contentsOf: url, encoding: .utf8).contains("Text of Held Later."))
    }

    /// The list keeps a picture whose link was taken out of the text. What's
    /// shared goes without it, but for one linked to anywhere else.
    func testASharedWritingLeavesOutPicturesNothingLinksTo() {
        func ref(_ id: String, _ file: String, _ type: DevotionalMediaType = .image) -> DevotionalMediaReference {
            .init(id: id, type: type, filename: file, mimeType: type == .image ? "image/png" : "audio/mp4")
        }
        let text = """
            50% done ![A](media/kept) ![B](media/by%20file) ![C](lamp-media://abc/a'b'c'd'e'f'g.png)
            ![D](media/roadmap.png "map.png, title and all") ![E](<media/e e>) [Talk](media/spoken)
            ![H](lamp-media://abc/plan.png 'public'.png) ![I](media/lamp-media://abc/block.png "Shown")
            ![J](lamp-media://abc/quoted.png 'Its title') [Source](https://example.org/gone) media/prose gone.png
            [Open](media/unfinished ![K](media/beside) ![a [b] c](media/nested) taken out: ](media/bare)
            [Open](media/unfinished
            ![L](media/below)
            """
        let linked = [
            ref("kept", "1.png"), ref("by file", "2.png"), ref("lamp-media://abc/a'b'c'd'e'f'g.png", "a'b'c'd'e'f'g.png"),
            ref("roadmap.png", "3.png"), ref("e e", "4.png"), ref("spoken", "5.m4a", .audio),
            ref("lamp-media://abc/plan.png 'public'.png", "plan.png 'public'.png"),
            ref("lamp-media://abc/block.png", "block.png"), ref("lamp-media://abc/quoted.png", "quoted.png"), ref("noted", "6.png"),
            ref("beside", "13.png"), ref("nested", "14.png"), ref("below", "15.png"),
        ]
        let others = [
            // The page goes by the ID, and not by the file's name.
            ref("private", "kept"), ref("map.png", "7.png"), ref(#"roadmap.png "map.png, title and all""#, "8.png"),
            ref("title", "9.png"), ref("gone", "gone.png"), ref("prose", "10.png"), ref("kep", "11.png"),
            ref("heard", "12.m4a", .audio), ref("lamp-media://abc/plan.png", "plan.png"), ref("bare", "16.png"),
            ref("unfinished", "17.png"),
        ]
        var writing = draft("Held")
        writing.footnotesText = "[^1]: ![G](media/noted)"
        writing.media = linked + others
        writing.leaveOutMedia(notLinkedIn: text)
        XCTAssertEqual(writing.media?.map(\.id), linked.map(\.id))
        writing.footnotesText = nil
        writing.leaveOutMedia(notLinkedIn: "Words.")
        XCTAssertNil(writing.media)
    }

    /// A writing kept as blocks links to its files by its page's text alone:
    /// a picture's block, and a link within a paragraph.
    func testFilesOfAWritingKeptAsBlocksAreShared() throws {
        let json = #"[{"type":"paragraph","content":{"text":"See Map","annotations":[{"type":"link","start":4,"end":7,"data":{"url":"media/pic"}}]}},{"type":"image","mediaId":"lamp-media://abc/map.png"}]"#
        var writing = draft("Held")
        writing.markdownContent = nil
        writing.content = try JSONDecoder().decode(DevotionalContent.self, from: Data(json.utf8))
        writing.media = ["pic", "lamp-media://abc/map.png", "other"].map {
            .init(id: $0, type: .image, filename: "\($0.suffix(3)).png", mimeType: "image/png")
        }
        let shown = Devotional.Opened(writing).text
        XCTAssertTrue(shown.contains("](media/pic)"), shown)
        XCTAssertTrue(shown.contains("](media/lamp-media://abc/map.png)"), shown)
        writing.leaveOutMedia(notLinkedIn: shown)
        XCTAssertEqual(writing.media?.map(\.id), ["pic", "lamp-media://abc/map.png"])
    }

    /// The page is slow with its last report while another device's version
    /// is ready to be shown: the edit is kept beside that version.
    @MainActor func testAReportOnItsWayAsANewerWritingIsTakenInLosesNeither() async throws {
        for mode in ["Visual Edit", "Markdown Edit"] {
            let (hosted, store, id) = try await hostedWriting("Opening words.[^a]\n\n[^a]: Alpha body.")
            defer { hosted.close() }
            try await startEditing(hosted, mode)
            let read = try await hosted.modeChoice("Read")
            try await type(" Typed here.", in: hosted, markdown: mode == "Markdown Edit")
            let newer = "Opening words.[^a]\n\nFrom elsewhere.[^b]\n\n[^a]: Alpha body.\n[^b]: Beta body."
            try await arrive(newer, 100, id: id, title: "Hosted", in: store)
            hosted.find(WKWebView.self)?.evaluateJavaScript(
                "(() => { const end = Date.now() + 1500; while (Date.now() < end) {} })()", completionHandler: nil)
            read.performWithSender(nil, target: nil)
            NotificationCenter.default.post(name: .writingsDidChange, object: nil)

            try await hosted.eventually("both") { try await self.library(store).count == 2 }
            try await hosted.eventually("the newer one") { await hosted.pageText() == newer }
            try await Task.sleep(for: .milliseconds(500))
            let rows = try await library(store)
            XCTAssertEqual(rows.first { $0.id == id }?.content, newer, mode)
            XCTAssertEqual(rows.first { $0.id == id }?.lastModified, Date(timeIntervalSince1970: 100), mode)
            let copy = try XCTUnwrap(rows.first { $0.id != id })
            XCTAssertTrue(copy.content.contains("Typed here.") && copy.content.contains("Alpha body."), copy.content)
            XCTAssertFalse(copy.content.contains("elsewhere"), copy.content)
        }
    }

    /// The page writes a writing its own way, without its comment. That's
    /// saved for an edit, and not for one taken back before it was reported.
    @MainActor func testAnEditTakenBackBeforeItsReportedSavesNothing() async throws {
        let text = "Visible.\n\n<!-- keep this source -->"
        for mode in ["Visual Edit", "Markdown Edit"] {
            let markdown = mode == "Markdown Edit"
            let (hosted, store, id) = try await hostedWriting(text)
            defer { hosted.close() }
            for pause in [Duration.zero, .milliseconds(600)] {
                try await startEditing(hosted, mode)
                let read = try await hosted.modeChoice("Read")
                try await type("x", in: hosted, markdown: markdown)
                try await type("x", insert: false, in: hosted, markdown: markdown)
                try await Task.sleep(for: pause)
                read.performWithSender(nil, target: nil)
                try await hosted.eventually("reading") { await hosted.pageTakesTyping() == false }
                try await Task.sleep(for: .seconds(1))
                let rows = try await library(store)
                XCTAssertEqual(rows.map(\.content), [text], "\(mode), \(pause)")
                XCTAssertEqual(rows.first?.lastModified, Date(timeIntervalSince1970: 42), "\(mode), \(pause)")
            }

            func stored() async throws -> String { try await self.text(store, id) ?? "" }
            // The comment put back and deleted, each reported: that's its writer's doing.
            if markdown {
                try await startEditing(hosted, mode)
                for insert in [true, false] {
                    try await type("\n\n<!-- keep this source -->", insert: insert, in: hosted, markdown: true)
                    try await Task.sleep(for: .milliseconds(600))
                }
                try await hosted.modeChoice("Read").performWithSender(nil, target: nil)
                try await hosted.eventually("the comment deleted") { try await stored() == "Visible." }
            }

            // Saved, and only then taken back: that's an edit of what was saved.
            try await startEditing(hosted, mode)
            try await type(" Added.", in: hosted, markdown: markdown)
            try await hosted.eventually("the save") { try await stored().contains("Added.") }
            try await type(" Added.", insert: false, in: hosted, markdown: markdown)
            try await hosted.modeChoice("Read").performWithSender(nil, target: nil)
            try await hosted.eventually("the second save") { try await !stored().contains("Added.") }
            let left = try await stored()
            XCTAssertTrue(left.contains("Visible."), mode)
        }
    }

    /// The visual editor can't show a comment. Turning to it from Markdown
    /// and typing nothing leaves one put back, or just written, as it was.
    @MainActor func testTurningToTheVisualEditorKeepsWhatItCantShow() async throws {
        let comment = "\n\n<!-- keep this source -->"
        for (text, written, saved) in [("Visible.\(comment)", comment, true), ("Visible.", comment, false),
                                       ("Visible.", "\n\nNew words.\(comment)", true)] {
            let name = "\(text), \(written), \(saved)", whole = "Visible.\(written)"
            let (hosted, store, id) = try await hostedWriting(text)
            defer { hosted.close() }
            func stored() async throws -> String { try await self.text(store, id) ?? "" }
            try await startEditing(hosted, "Markdown Edit")
            let visual = try await hosted.modeChoice("Visual Edit"), read = try await hosted.modeChoice("Read")
            try await type(written, in: hosted, markdown: true)
            // Reported and saved before it's left, or neither.
            if saved {
                try await Task.sleep(for: .milliseconds(600))
                try await hosted.eventually("the save") { try await stored().contains("keep this source") }
            }
            visual.performWithSender(nil, target: nil)
            if saved { try await Task.sleep(for: .milliseconds(600)) }
            read.performWithSender(nil, target: nil)
            try await hosted.eventually("reading") { await hosted.pageTakesTyping() == false }
            try await hosted.eventually("the comment, \(name)") { try await stored() == whole }
            try await Task.sleep(for: .seconds(1))
            let kept = try await stored()
            XCTAssertEqual(kept, whole, name)

            // Typed there, it's an edit as ever.
            try await startEditing(hosted, "Markdown Edit")
            try await startEditing(hosted, "Visual Edit")
            try await type(" More.", in: hosted, markdown: false)
            read.performWithSender(nil, target: nil)
            try await hosted.eventually("the words typed") { try await stored().contains(" More.") }
        }
    }

    /// Loads the page again, as WebKit does once iOS has ended its process,
    /// and waits until it's there and holds a text.
    @MainActor private func reload(_ hosted: Hosted) async throws {
        let web = try XCTUnwrap(hosted.find(WKWebView.self))
        _ = try await web.evaluateJavaScript("window.isTheLastPage = true")
        web.reload()
        try await hosted.eventually("the page again") {
            try await web.evaluateJavaScript(
                "!window.isTheLastPage && document.readyState === 'complete' && !!window.editorAPI?.getContent()") as? Bool == true
        }
    }

    /// A page loaded again is given what the view holds, saved or not, and
    /// what's done on it next is done to that.
    @MainActor func testAPageLoadedAgainHasWhatWasTyped() async throws {
        for (saved, typed) in [(true, ""), (true, "!"), (false, "")] {
            let name = "\(saved), \(typed)"
            let (hosted, store, id) = try await hostedWriting("Opening words.")
            defer { hosted.close() }
            func stored() async throws -> String { try await self.text(store, id) ?? "" }
            try await startEditing(hosted, "Visual Edit")
            let read = try await hosted.modeChoice("Read")
            try await type(" Later.", in: hosted, markdown: false)
            if saved {
                try await hosted.eventually("the save") { try await stored() == "Opening words. Later." }
            } else {
                try await Task.sleep(for: .milliseconds(600))
            }
            try await reload(hosted)
            let page = await hosted.pageText(), editable = await hosted.pageTakesTyping()
            XCTAssertEqual(page, "Opening words. Later.", name)
            XCTAssertEqual(editable, true, name)
            if !typed.isEmpty { try await type(typed, in: hosted, markdown: false) }
            read.performWithSender(nil, target: nil)
            try await hosted.eventually("reading") { await hosted.pageTakesTyping() == false }
            try await Task.sleep(for: .seconds(1))
            let kept = try await stored()
            XCTAssertEqual(kept, "Opening words. Later.\(typed)", name)
        }
    }

    /// The text takes all the room a short writing leaves, so a tap below it
    /// writes, and no more than that, so the page has nowhere to scroll.
    @MainActor func testAShortWritingFillsThePageWhileEdited() async throws {
        let (hosted, _, _) = try await hostedWriting("Opening words.")
        defer { hosted.close() }
        let web = try XCTUnwrap(hosted.find(WKWebView.self))
        for mode in ["Visual Edit", "Markdown Edit", "Visual Edit"] {
            try await startEditing(hosted, mode)
            guard mode == "Visual Edit" else { continue }
            try await hosted.eventually("a page that's all text") {
                try await web.evaluateJavaScript("""
                    (() => { const page = document.querySelector('#tiptap-editor'), text = page.querySelector('.tiptap');
                        const room = parseFloat(getComputedStyle(page).paddingBottom);
                        return Math.abs(page.getBoundingClientRect().bottom - room - text.getBoundingClientRect().bottom) < 1
                            && text.getBoundingClientRect().height > 100
                            && document.documentElement.scrollHeight <= document.documentElement.clientHeight })()
                    """) as? Bool == true
            }
        }
    }

    /// The text begins as far below the bar and the title, and ends as far
    /// above the controls, in a page loaded again.
    @MainActor func testAPageLoadedAgainStandsWhereItDid() async throws {
        let (hosted, _, _) = try await hostedWriting("Opening words.")
        defer { hosted.close() }
        let web = try XCTUnwrap(hosted.find(WKWebView.self)), scroll = web.scrollView
        func place() async throws -> [CGFloat] {
            let paddings = try await web.evaluateJavaScript("""
                (() => { const style = getComputedStyle(document.querySelector('#tiptap-editor'));
                    return [parseFloat(style.paddingTop), parseFloat(style.paddingBottom)] })()
                """) as? [Double] ?? []
            return paddings.map { CGFloat($0) } + [scroll.contentInset.top, scroll.contentOffset.y]
        }
        for mode in ["Read", "Visual Edit"] {
            if mode != "Read" { try await startEditing(hosted, mode) }
            // The title's height reaches the page a moment after its text.
            var stood = try await place()
            for _ in 0..<20 {
                try await Task.sleep(for: .milliseconds(250))
                let now = try await place()
                if now == stood { break }
                stood = now
            }
            XCTAssertEqual(scroll.contentOffset.y, -scroll.contentInset.top, mode)
            XCTAssertGreaterThan(stood[0], 40, "\(mode): room for the title")
            try await reload(hosted)
            try await hosted.eventually("\(mode) to stand as it did: \(stood)") { try await place() == stood }
            try await Task.sleep(for: .seconds(1))
            let after = try await place()
            XCTAssertEqual(after, stood, mode)
        }
    }

    /// A newer version taken in is what the page is given when it loads
    /// again; and one that comes while there's no page waits for it.
    @MainActor func testAPageLoadedAgainHasTheNewerVersionTakenIn() async throws {
        let (hosted, store, id) = try await hostedWriting("Opening words.")
        defer { hosted.close() }
        func arrive(_ text: String, _ second: Int) async throws {
            try await self.arrive(text, second, id: id, title: "Hosted", in: store)
            NotificationCenter.default.post(name: .writingsDidChange, object: nil)
        }
        try await arrive("From elsewhere.", 100)
        try await hosted.eventually("the newer one") { await hosted.pageText() == "From elsewhere." }
        try await reload(hosted)
        let page = await hosted.pageText()
        XCTAssertEqual(page, "From elsewhere.")

        hosted.find(WKWebView.self)?.reload()
        try await arrive("Newer still.", 200)
        try await hosted.eventually("the newest") { await hosted.pageText() == "Newer still." }

        try await startEditing(hosted, "Visual Edit")
        try await type("!", in: hosted, markdown: false)
        try await hosted.modeChoice("Read").performWithSender(nil, target: nil)
        try await hosted.eventually("the save") {
            try await self.library(store).map(\.content) == ["Newer still.!"]
        }
    }

    /// In Markdown the page has the text as it was typed, with what the
    /// visual editor can't show. Taking that out is an edit, though the page
    /// that went began without it.
    @MainActor func testAPageLoadedAgainInMarkdownHasTheTextAsTyped() async throws {
        let comment = "\n\n<!-- keep this source -->"
        let (hosted, store, id) = try await hostedWriting("Visible.")
        defer { hosted.close() }
        func stored() async throws -> String { try await self.text(store, id) ?? "" }
        try await startEditing(hosted, "Markdown Edit")
        let read = try await hosted.modeChoice("Read")
        try await type(comment, in: hosted, markdown: true)
        try await hosted.eventually("the save") { try await stored() == "Visible.\(comment)" }
        try await reload(hosted)
        let page = await hosted.pageText()
        XCTAssertEqual(page, "Visible.\(comment)")
        let shown = try await hosted.find(WKWebView.self)?
            .evaluateJavaScript("document.getElementById('markdown-editor').style.display") as? String
        XCTAssertEqual(shown, "block")
        read.performWithSender(nil, target: nil)
        try await hosted.eventually("reading") { await hosted.pageTakesTyping() == false }
        try await Task.sleep(for: .seconds(1))
        let kept = try await stored()
        XCTAssertEqual(kept, "Visible.\(comment)")

        try await startEditing(hosted, "Markdown Edit")
        let begun = await hosted.pageText()
        XCTAssertEqual(begun, "Visible.")
        try await reload(hosted)
        try await type(comment, insert: false, in: hosted, markdown: true)
        try await hosted.eventually("the comment gone") { try await stored() == "Visible." }
    }

    /// The page's navigation delegate, there for the turn another page
    /// begins to load: `heard` is handed what tells the coordinator of it.
    private final class LoadsWatched: NSObject, WKNavigationDelegate {
        let bridge: TipTapEditorCoordinator, heard: (_ tell: () -> Void) -> Void
        init(_ bridge: TipTapEditorCoordinator, heard: @escaping (_ tell: () -> Void) -> Void) { (self.bridge, self.heard) = (bridge, heard) }
        func webView(_ webView: WKWebView, didStartProvisionalNavigation navigation: WKNavigation!) {
            heard { bridge.webView(webView, didStartProvisionalNavigation: navigation) }
        }
    }

    /// Between a page's going and the next one's having its text, it says
    /// nothing, rather than that the writing is empty.
    @MainActor func testAPageLoadingAgainAnswersNothingUntilItHasItsText() async throws {
        guard #available(iOS 26, *) else { throw XCTSkip("Needs Task.immediate") }
        let shown = PageHost.Shown(text: "Mercy came.", mode: .visual)
        let hosted = Hosted(PageHost(shown: shown))
        defer { hosted.close() }
        try await hosted.eventually("the page") { await hosted.pageText() == "Mercy came." && shown.coordinator != nil }
        let bridge = try XCTUnwrap(shown.coordinator), web = try XCTUnwrap(hosted.find(WKWebView.self))
        shown.reading = true
        try await hosted.eventually("reading") { await hosted.pageTakesTyping() == false }
        var overtaken: [String?] = [], loading: [String?] = [], between: [String?] = [], ready: [String?] = [], handedOn: Bool?
        let watched = LoadsWatched(bridge) { tell in
            bridge.getContent { overtaken.append($0) }
            tell()
            bridge.getContent { loading.append($0) }
            Task.immediate { handedOn = await bridge.hasReportedItsEdits() }
        }
        web.navigationDelegate = watched
        let give = bridge.onReady
        bridge.onReady = {
            give?()
            bridge.getContent { ready.append($0) }
        }
        web.reload()
        try await hosted.eventually("its text") {
            bridge.getContent { between.append($0) }
            return !ready.isEmpty && !overtaken.isEmpty
        }
        withExtendedLifetime(watched) {}
        XCTAssertEqual(overtaken, [nil])
        XCTAssertEqual(loading, [nil])
        XCTAssertEqual(handedOn, false)
        XCTAssertEqual(ready, ["Mercy came."])
        XCTAssertTrue(between.allSatisfy { $0 == nil || $0 == "Mercy came." }, "\(between)")
        XCTAssertEqual(shown.text, "Mercy came.")
    }

    /// A page can be given another document only once it's told that editing
    /// is over, and what it was holding has been handed on.
    @MainActor func testAPageHandsOnItsEditsBeforeItSaysItHas() async throws {
        let (web, bridge) = try await editor()
        defer { web.configuration.userContentController.removeScriptMessageHandler(forName: "tiptapBridge") }
        var reports: [String] = []
        bridge.onContentChanged = { reports.append($0) }
        bridge.setMode("edit")
        bridge.load("Mercy came.")
        _ = try await web.evaluateJavaScript("document.querySelector('.ProseMirror').editor.commands.insertContentAt(12, ' Typed.')")
        let editing = await bridge.hasReportedItsEdits()
        XCTAssertFalse(editing)
        XCTAssertEqual(reports, [])
        bridge.setMode("read")
        let over = await bridge.hasReportedItsEdits()
        XCTAssertTrue(over)
        XCTAssertEqual(reports, ["Mercy came. Typed."])
    }

    /// The writing's page as its view has it.
    private struct PageHost: View {
        @MainActor final class Shown: ObservableObject {
            @Published var text: String
            @Published var mode: DevotionalEditMode
            @Published var reading = false
            var reports: [String] = []
            var coordinator: TipTapEditorCoordinator?
            init(text: String, mode: DevotionalEditMode) { (self.text, self.mode) = (text, mode) }
        }
        @ObservedObject var shown: Shown
        var body: some View {
            TipTapEditorView<EmptyView>(
                markdownContent: Binding(get: { shown.text }, set: { shown.reports.append($0); shown.text = $0 }),
                fontSize: 16, editMode: shown.mode, viewMode: shown.reading ? .read : .edit,
                onCoordinatorReady: { shown.coordinator = $0 }
            )
        }
    }

    /// A newer writing lands while a save waits, and more is typed before the
    /// save hears of it: the copy kept beside the newer one has all of it.
    @MainActor func testACopyKeptBesideANewerWritingHasWhatWasTypedWhileItsSaveWaited() async throws {
        let store = try await claimedStore()
        for body in [Self.sessionMarkdown, Self.sessionBlocks] {
            let id = UUID().uuidString
            var row = DevotionalEntry(id: id, moduleId: "journal", title: "Mine", content: "", lastModified: 42)
            (row.contentJson, row.footnotesJson) = (body, Self.text("[^b]: Beta field."))
            try await store.saveNew(XCTUnwrap(row.toDevotional()), moduleId: "journal", publishing: false)
            var session = try await Session(id, in: store)
            let base = session.writing.meta.lastModified
            let first = session.opened.text + "\n\n[^8]: First words."
            try session.writing.take(first, from: session.opened)

            let line = WritingSaveLine(moduleId: "journal", writingID: id, store: store)
            let (waiting, wait) = AsyncStream.makeStream(of: Void.self), (typed, type) = AsyncStream.makeStream(of: Void.self)
            var held = store
            held.beforeWrite = {
                wait.finish()
                for await _ in typed {}
            }
            let save = Task { [held, session] in
                try await line.saveHeld(.init(writing: session.writing, markdown: first, opened: session.opened),
                                        moduleId: "journal", over: base, snapshot: line.takeSnapshot(), store: held)
            }
            for await _ in waiting {}
            var newer = try await Session(id, in: store)
            _ = try await newer.save(newer.opened.text.replacingOccurrences(of: "words.", with: "newer."), "newer")
            // The view's writing is as the save took it; its text is as last reported.
            let last = first + "\n\n[^9]: Last words."
            type.finish()
            let written = try await save.value
            XCTAssertEqual(written, .newer)
            let edit = WritingSaveLine.Edit(writing: session.writing, markdown: last, opened: session.opened)
            let kept = await DevotionalView.keepAsCopy(
                edit, moduleId: "journal", publishing: false, store: store, since: store.database.personalWrites.count)
            let copy = try await Session(XCTUnwrap(kept).id, in: store).writing
            let own = copy.footnotesText ?? MarkdownDevotionalConverter.footnotesToMarkdown(copy.ownFootnotes)
            let held8 = notes(MarkdownDevotionalConverter.bodyToMarkdown(copy), own)
            XCTAssertEqual(held8["8"], "First words.")
            XCTAssertEqual(held8["9"], "Last words.")
            XCTAssertEqual(held8["b"], "Beta field.")
            let stored = try await Session(id, in: store).opened.text
            XCTAssertTrue(stored.contains("newer.") && !stored.contains("words."), stored)
        }
    }

    /// Words above the definitions are read under a number none has. An edit
    /// that frees a lower one leaves them the one their marker has.
    func testWordsAboveTheDefinitionsKeepTheirNumber() throws {
        let field = "A separate remark.\n\nMore of it.\n\n[^1]: First source."
        for (body, change) in [
            (Self.sessionBlocks, { (text: String) in text.replacingOccurrences(of: "\n\n[^1]: First source.", with: "") }),
            ("Read.[^1] And.[^2]\n\n[^1]: First source.", { $0.replacingOccurrences(of: "\n\n[^1]: First source.", with: "") }),
        ] {
            var row = DevotionalEntry(id: "above", moduleId: "journal", title: "Above", content: "", lastModified: 42)
            (row.contentJson, row.footnotesJson) = (body, Self.text(field))
            for _ in 0..<2 {
                var writing = try XCTUnwrap(row.toDevotional())
                XCTAssertEqual(writing.ownFootnotes?.first { $0.plainText.hasPrefix("A separate") }?.id, "2")
                let opened = Devotional.Opened(writing)
                try writing.take(change(opened.text), from: opened)
                let last = row.lastModified
                row = DevotionalEntry(from: writing, moduleId: "journal")
                row.lastModified = last
            }
            XCTAssertEqual(row.footnotesJson, Self.text("[^2]: A separate remark.\n    \n    More of it."))
        }
        // Nothing else of the field deleted, they stay as they were written.
        XCTAssertEqual(FootnoteDefinitions(field).leavingOut([]), field)
    }

    /// A listed note with something of its own on its words says more than
    /// the body does with the same words. A plain one says no more.
    func testAListedNoteSayingMoreThanItsWordsStays() async throws {
        let store = try await moved()
        let accented = "e\u{301} source"
        let link = #"{"data":{"url":"https://example.com/one"},"end":9,"start":3,"type":"link"}"#
        // The field is Markdown, which says neither a quote's source nor a
        // mark that names no words.
        for (i, (words, content, field)) in [
            (accented, #"{"annotations":[\#(link)],"text":"\#(accented)"}"#, "[^a]: e\u{301} [source](https://example.com/one)"),
            ("Peace.", #"{"annotations":[{"data":{"source":"Letter 12"},"end":6,"start":0,"type":"quote"}],"text":"Peace."}"#, nil),
            ("See.", #"{"footnote_refs":[{"id":"b","offset":3}],"text":"See."}"#, "[^a]: See[^b]."),
            // An annotation that ends before it starts is nothing to write.
            ("abc", #"{"annotations":[{"data":{"url":"https://example.com"},"end":1,"start":2,"type":"link"}],"text":"abc"}"#, nil),
            ("Alpha.", #""Alpha.""#, nil),
        ].enumerated() as EnumeratedSequence<[(String, String, String?)]> {
            var row = self.row("listed \(i)", content: "Read.[^a]\n\n[^a]: \(words)")
            row.footnotesJson = #"[{"content":\#(content),"id":"a"}]"#
            try await store.saveNew(XCTUnwrap(row.toDevotional()), moduleId: "journal", publishing: false)
            try await edit(row.id, in: store, title: "Renamed")
            let kept = try await held(row.id, in: store)
            XCTAssertEqual(kept.title, "Renamed", words)
            XCTAssertEqual(kept.content, "Read.[^a]\n\n[^a]: \(words)", words)
            XCTAssertEqual(kept.footnotes, field, words)
        }
    }

    /// Offsets count code points, and marks go in around the words they name.
    func testMarksOnWordsAreWrittenByCodePoint() throws {
        let field = #"""
            {"annotations":[{"data":{"style":"bold"},"end":2,"start":0,"type":"emphasis"},
              {"data":{"url":"https://example.com"},"end":9,"start":3,"type":"link"},
              {"data":{"style":"bold"},"end":4,"start":7,"type":"emphasis"}],
             "footnote_refs":[{"id":"a","offset":2},{"id":"b","offset":9},{"id":"c","offset":10}],"text":"e\u0301 source"}
            """#
        let read = try JSONDecoder().decode(DevotionalTextField.self, from: Data(field.utf8))
        XCTAssertEqual(MarkdownDevotionalConverter.fieldToMarkdown(read), "**e\u{301}**[^a] [source](https://example.com)[^b]")

        // A reference among a link's words follows the link, in its order.
        let link = #"""
            {"annotations":[{"data":{"url":"https://example.org"},"end":9,"start":0,"type":"link"}],
             "footnote_refs":[{"id":"a","offset":0},{"id":"b","offset":4},{"id":"c","offset":6},{"id":"d","offset":9},{"id":"e","offset":12}],
             "text":"Read more of it."}
            """#
        let linked = try JSONDecoder().decode(DevotionalTextField.self, from: Data(link.utf8))
        XCTAssertEqual(MarkdownDevotionalConverter.fieldToMarkdown(linked), "[^a][Read more](https://example.org)[^b][^c][^d] of[^e] it.")

        // Two at one place keep the list's order.
        let pair = #"{"footnote_refs":[{"id":"c","offset":4},{"id":"b","offset":4},{"id":"a","offset":0}],"text":"word"}"#
        let paired = try JSONDecoder().decode(DevotionalTextField.self, from: Data(pair.utf8))
        XCTAssertEqual(MarkdownDevotionalConverter.fieldToMarkdown(paired), "[^a]word[^c][^b]")
    }

    /// A reference past the end of its text is nowhere, however far.
    func testAReferenceFarPastItsTextIsLeftOut() throws {
        let field = #"""
            {"annotations":[{"data":{"style":"bold"},"end":4,"start":0,"type":"emphasis"}],
             "footnote_refs":[{"id":"a","offset":9223372036854775807},{"id":"b","offset":5},{"id":"c","offset":-1}],"text":"Read"}
            """#
        let read = try JSONDecoder().decode(DevotionalTextField.self, from: Data(field.utf8))
        XCTAssertEqual(MarkdownDevotionalConverter.fieldToMarkdown(read), "**Read**")
    }

    /// This app reads definitions itself, to put them back as they were
    /// written. It has to read the same ones core does.
    func testDefinitionsAreReadAsCoreReadsThem() {
        let fields = [
            "[^a]: One.", "[^a]: One.\n\n    Two.\n[^b]: Three.\nFour.", "   [^a]: One.\n\t[^b]: Two.", "[^two words]: One.\n[^b]: Two.",
            "Words.\n\nMore.\n\n[^2]: Two.\n[^1]: One.\n[^2]: Again.", "Words.", "[^a]:\n    One.\n\n\n[^b]: Two.", "\n[^a]: [^b]: One.",
        ]
        for field in fields {
            let read = LampDevotionalFootnotes.numbered(content: "", footnotes: field)
            var list = FootnoteDefinitions(field).list ?? []
            if !read.preamble.isEmpty {
                let first = list.removeFirst()
                XCTAssertEqual(words(first.plainText), words(read.preamble), field)
                XCTAssertFalse(read.footnotes.contains { $0.label == first.id }, field)
            }
            XCTAssertEqual(list.map(\.id), read.footnotes.map(\.label), field)
            XCTAssertEqual(list.map { words($0.plainText) }, read.footnotes.map { words($0.content) }, field)
        }
        for body in fields + ["Read.\n\n[^a]: One.\n\n    Two.\n\nThen.\n\n[^b]: Three.\n\tFour.", "Said[^a]: never."] {
            let read = LampDevotionalFootnotes.numbered(content: body, footnotes: nil).footnotes
            var seen: Set<String> = []
            let first = Devotional.footnotes(definedIn: body).filter { seen.insert($0.id).inserted }
            XCTAssertEqual(Set(first.map { "\($0.id): \(words($0.plainText))" }),
                           Set(read.map { "\($0.label): \(words($0.content))" }), body)
        }
    }

    /// Core's block reader leaves some lines out. A file with one stays as
    /// Markdown, and any other is taken in as blocks.
    func testAFileStaysMarkdownOnlyWhereBlocksWouldLoseALine() throws {
        let files = [
            ("Read.\n\nHeld.", false), ("[^a] Held.", false), ("As he said[^a]: Held.", false), ("> [^a]: Held.", false),
            (#"{"text":"First.","comment":"Held."}"#, false), ("![Held](lamp-media://old/map.png)", false),
            ("[John 3:16](lampbible://verse/43003016) Held.", false),
            ("Read.[^a]\n\n[^a]: Held.", true), ("```\n\t[^a]: Held.\n```", true), ("[^a] see [Smith]: Held.", true),
            ("Read.\r\n[^two words]: Held.", true),
        ]
        for (file, stays) in files {
            for top in ["", "---\ntitle: \"Read\"\n---\n"] {
                let core = try LampPortableDevotionalContent.blocksJSON(from: file)
                XCTAssertEqual(String(decoding: core, as: UTF8.self).contains("Held"), !stays, "core on \(file)")
                let read = MarkdownDevotionalConverter.parseMarkdown(top + file)
                XCTAssertEqual(read.markdownContent, stays ? file.replacingOccurrences(of: "\r\n", with: "\n") : nil, file)
                XCTAssertTrue(Devotional.Opened(read).text.contains("Held"), file)
            }
        }
    }

    /// Two rules with words between them aren't metadata.
    func testOnlyMetadataIsTakenFromTheTopOfAFile() {
        let opening = "Opening words.[^a]\n\n[^a]: Keep this."
        for file in ["----\n\n\(opening)\n\n---\n\nClosing words.", "---\n\n\(opening)\n\n---\n\nClosing words.",
                     "---\nNote: this too.\nOpening words.\n---\n[^a]: Keep this.", "---\n[^a]: Keep this.\n\nNo second rule.",
                     "---\nPrayer: Hear us.\n---\n[^a]: Keep this.", "---\nauthor: Me\n  [^a]: Keep this.\n---\nClosing words.",
                     "---\nseries:\n  order: Hear us.\n---\n[^a]: Keep this.",
                     "---\nseries:\n  prayer: Hear us.\n---\nClosing words.[^a]\n\n[^a]: Keep this.",
                     "---\nPrayer: Hear us.\n  Always.\n- words\n---\n[^a]: Keep this."] {
            let read = MarkdownDevotionalConverter.parseMarkdown(file)
            XCTAssertEqual(read.markdownContent, file)
            XCTAssertEqual(read.meta.title, "Untitled")
        }
        let series = MarkdownDevotionalConverter.parseMarkdown("---\nseries:\n  order: 2\n---\n\nClosing words.")
        XCTAssertEqual(series.meta.series?.order, 2)
        XCTAssertEqual(Devotional.Opened(series).text, "Closing words.")
        for metadata in ["title: \"Read\"", "aliases: Other\nTitle: Read", "\ntitle: Read\n# Mine\ntags:\n- one\n  - two\nseries:\n  name: \"S\"\ncreated-on: 2026"] {
            let read = MarkdownDevotionalConverter.parseMarkdown("---\n\(metadata)\n---\n\nClosing words.")
            XCTAssertEqual(read.meta.title, "Read", metadata)
            XCTAssertEqual(Devotional.Opened(read).text, "Closing words.", metadata)
        }
    }

    /// The editor's text decides the footnotes in one place.
    func testOnlyOnePlaceSettlesAnEditsFootnotes() throws {
        let app = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("Lamp Bible/View")
        let code = try String(contentsOf: app.appendingPathComponent("DevotionalView.swift"), encoding: .utf8)
        XCTAssertFalse(code.contains("parseFootnotes"))
        XCTAssertFalse(code.contains("devotional.footnotes = "))
        XCTAssertEqual(code.components(separatedBy: ".take(").count, 5)
        // What the page was opened with changes only with what's on the page.
        let made = code.split(separator: "\n").map { $0.trimmingCharacters(in: .whitespaces) }.filter { $0.hasPrefix("opened = ") }
        XCTAssertEqual(made, ["opened = .init(devotional)", "opened = .init(stored)", "opened = current.opened"])
    }

    func testClaimedListMatchesOldCollations() async throws {
        let rows = ["Zulu", "zebra", "Élan", "e\u{301}cho", "apple", "Beta"].enumerated().map { i, title in
            row("row\(i)", title: title, date: i < 4 ? "2025-01-01" : nil, second: 50 + i)
        }
        let store = try await moved(rows[0], rows[1], rows[2], rows[3], rows[4], rows[5])
        // As SQLite's collations put them in the old store.
        let orders: [DevotionalSortOption: [Int]] = [
            .titleAZ: [4, 5, 3, 2, 1, 0], .titleZA: [0, 1, 2, 3, 5, 4], .lastModified: [5, 4, 3, 2, 1, 0],
            .dateNewest: [0, 3, 1, 2, 5, 4], .dateOldest: [5, 4, 0, 3, 1, 2],
        ]
        XCTAssertEqual(orders.count, DevotionalSortOption.allCases.count)
        for sort in DevotionalSortOption.allCases {
            let list = try await store.list(moduleId: "journal", sort: sort)
            XCTAssertEqual(list.writings.map(\.meta.id), orders[sort]?.map { "row\($0)" }, sort.rawValue)
        }
        let all = try await store.all(moduleId: "journal")
        XCTAssertEqual(all.map(\.id), orders[.dateOldest]?.map { "row\($0)" })
    }

    func testInstalledNullSecondStaysNilAndSortsLast() async throws {
        let store = try await claimedStore()
        let rows = ["Undated", "Dated"].map { title -> LampPersonalWritingFile.Row in
            var row = DevotionalEntry(from: draft(title, id: title), moduleId: "daily")
                .writingFileRow(moduleID: "daily")
            if title == "Undated" { row.lastModified = nil }
            return row
        }
        let file = store.database.documentsURL.appendingPathComponent("daily.lamp")
        try LampPersonalWritingFile.archive(rows: rows, moduleID: "daily", name: "Daily").write(to: file)
        try await store.database.phone.library.install(from: file)
        let list = try await store.list(moduleId: "daily", sort: .lastModified)
        XCTAssertEqual(list.writings.map(\.meta.title), ["Dated", "Undated"])
        let opened = try await store.writing(id: "Undated", in: "daily")
        XCTAssertNil(try XCTUnwrap(opened).lastModified)
        let elsewhere = try await store.writing(id: "Undated", in: "journal")
        XCTAssertNil(elsewhere)
    }

    func testHeldWinsOverLingeringInstall() async throws {
        let store = try await claimedStore()
        let library = store.database.phone.library
        let root = library.rootURL
        let other = LampLibrary(rootURL: root.appendingPathComponent("other"))
        let file = root.appendingPathComponent("journal.lamp")
        let stale = WritingStore.libraryWriting(draft("Stale"), moduleId: "journal", moduleName: "Journal")
        try LampPersonalFile.archive(
            kind: .devotional, moduleID: "journal", schema: LampPersonalFile.metaSchema + "\n" + LampPersonalWritingFile.schema
        ) { db in
            try LampPersonalWritingFile.write([stale], moduleID: "journal", name: "Journal", into: db)
            try db.execute(sql: "UPDATE module_meta SET is_editable = 0")
        }.write(to: file)
        try await other.install(from: file)
        let db = try XCTUnwrap(other.installedDatabaseURL(moduleID: "journal"))
        let folder = root.appendingPathComponent("Databases")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        try FileManager.default.copyItem(at: db, to: folder.appendingPathComponent(db.lastPathComponent))
        let installed = try await library.devotional(moduleID: "journal", id: "abc")
        XCTAssertEqual(installed?.title, "Stale")
        let search = ModuleSearch(database: store.database)
        let page = try await search.searchByKind(query: "Text", filter: .init(types: [.devotional]))
        XCTAssertEqual(page.results.map(\.title), ["Held"])
        let opened = try await store.writing(id: "abc", in: "journal")
        let held = try await store.held(spelled: "abc")
        let list = try await store.list(moduleId: "journal", sort: .titleAZ)
        let rows = try await store.all(moduleId: "journal")
        XCTAssertEqual(opened?.title, "Held")
        XCTAssertEqual(held?.title, "Held")
        XCTAssertEqual(list.writings.map(\.meta.title), ["Held"])
        XCTAssertEqual(rows.map(\.title), ["Held"])
    }

    @concurrent func testClaimedWritingSearchAndTagsOpenOnlyLiveRows() async throws {
        let store = try await claimedStore()
        let library = store.database.phone.library
        let search = ModuleSearch(database: store.database)
        let filter = ModuleSearchFilter(types: [.devotional])
        _ = try await search.searchByKind(query: "Held", filter: filter)
        try await library.deleteEditableModuleWriting(moduleID: "journal", id: "abc")
        var fresh = draft("Brook", id: "new")
        fresh.meta.tags = ["river"]
        try await library.savePersonalDevotional(WritingStore.libraryWriting(
            fresh, moduleId: WritingCollection.id, moduleName: "My Writing"
        ))
        let deleted = try await search.searchByKind(query: "Held", filter: filter)
        let old = try await search.searchByKind(query: "Old", filter: filter)
        XCTAssertTrue(deleted.results.isEmpty)
        XCTAssertTrue(old.results.isEmpty)
        let tags = await search.getAllDevotionalTags()
        XCTAssertEqual(tags, ["river"])
        let mine = ModuleSearchFilter(types: [.devotional], moduleIds: [WritingCollection.id])
        let page = try await search.searchByKind(query: "Brook", filter: mine)
        let hit = try XCTUnwrap(page.results.first)
        XCTAssertEqual(hit.moduleId, WritingCollection.id)
        XCTAssertEqual(hit.tags, ["river"])
        let opened = try await store.writing(id: hit.id, in: hit.moduleId)
        XCTAssertEqual(opened?.title, "Brook")
        let tagged = try await search.searchByKind(query: "", filter: .init(types: [.devotional], tags: ["river"]))
        XCTAssertEqual(tagged.results.map(\.id), ["new"])
    }

    @concurrent func testClaimedWritingWithoutPreparedFilesNeverOffersFrozenSource() async throws {
        let store = try await claimedStore()
        let search = ModuleSearch(database: store.database)
        let sources = search.sources(
            query: "", request: ModuleSearch.request(query: "", filter: .default), filter: .default,
            personal: [:], highlights: .init(), translations: { [] }, unsearched: { _ in }, missedHighlight: { _ in }
        )
        XCTAssertTrue(try sources.databases(.devotional).isEmpty)
        XCTAssertTrue(try sources.databases(.notes).isEmpty)
    }

    @concurrent func testWritingSearchDetailsBelongToTheHitModule() async throws {
        let queue = try DatabaseQueue()
        try await queue.write { db in
            try db.execute(sql: """
                CREATE TABLE devotional_entries(module_id TEXT, id TEXT, subtitle TEXT, tags TEXT, date TEXT);
                INSERT INTO devotional_entries VALUES ('one','abc','First','east','01-01'), ('two','abc','Second','west','02-02');
                """)
            let hits = ["two", "one"].map {
                LampModuleSearchResult(id: "devotional:\($0):abc", kind: .devotional, moduleID: $0,
                                       moduleName: $0, title: "Reading", snippet: "")
            }
            let results = try ModuleSearch.devotionalResults(from: hits, in: db)
            XCTAssertEqual(results.map(\.title), ["Reading: Second", "Reading: First"])
            XCTAssertEqual(results.map(\.tags), [["west"], ["east"]])
            XCTAssertEqual(results.map(\.monthDay), ["02-02", "01-01"])
        }
    }

    @concurrent func testClaimedWritingSearchFailureLeavesNotes() async throws {
        let store = try await claimedStore()
        let library = store.database.phone.library
        try await store.database.write { try store.database.recordClaim(.notes, in: $0) }
        try await library.setPersonalVerseNote(reference: 1_001_001, content: "Old testament")
        // A damaged index file is rebuilt automatically. A folder that can't
        // be emptied in its place fails even the rebuild, and leaves the
        // notes' own index alone.
        let files = FileManager.default
        let index = library.rootURL.appendingPathComponent("Indexes/PersonalDevotionals.sqlite")
        try files.createDirectory(at: index, withIntermediateDirectories: true)
        try Data([1]).write(to: index.appendingPathComponent("held"))
        try files.setAttributes([.posixPermissions: 0o500], ofItemAtPath: index.path)
        addTeardownBlock { try files.setAttributes([.posixPermissions: 0o700], ofItemAtPath: index.path) }
        do {
            _ = try await library.searchDatabases(of: .devotional)
            XCTFail("Writing index must be unreadable")
        } catch {}
        let search = ModuleSearch(database: store.database)
        let page = try await search.searchByKind(query: "Old", filter: .init(types: [.devotional, .notes]))
        XCTAssertEqual(page.results.map(\.moduleType), [.notes])
        let tags = await search.getAllDevotionalTags()
        XCTAssertEqual(tags, [])
    }

    @concurrent func testClaimedWritingSearchSkipsThrowingFileAndReusesReaders() async throws {
        let store = try await claimedStore()
        try await installWriting(store, id: "daily")
        let url = try XCTUnwrap(store.database.phone.library.installedDatabaseURL(moduleID: "daily"))
        let search = ModuleSearch(database: store.database)
        let opens = OSAllocatedUnfairLock(initialState: [URL: Int]())
        for attempt in 1...2 {
            let page = try await search.searchByKind(query: "Text", filter: .init(types: [.devotional])) { file in
                opens.withLock { $0[file, default: 0] += 1 }
                if file == url, attempt == 2 { throw CocoaError(.fileReadUnknown) }
                return try LampLibrary.openSearchDatabase(at: file)
            }
            XCTAssertEqual(opens.withLock { Array($0.values) }, [attempt, attempt])
            XCTAssertEqual(page.results.map(\.id).sorted(), attempt == 1 ? ["abc", "reading"] : ["abc"])
            XCTAssertTrue(page.results.first?.snippet.contains("<mark>Text</mark>") == true)
        }
    }

    func testClaimedStampUsesLibraryBody() async throws {
        let store = try await claimedStore()
        let library = store.database.phone.library
        // Markdown that itself illustrates a paragraph wrapper. Hashing
        // the phone row unwraps the example a second time.
        let example = #"[{"type":"paragraph","content":{"text":"example"}}]"#
        let writing = LampDevotional(id: "example", moduleID: "journal", moduleName: "Journal",
                                     title: "Example", content: example,
                                     lastModified: Date(timeIntervalSince1970: 12345), isEditable: true)
        try await library.savePersonalDevotional(writing, preserveLastModified: true)
        let copy = try await library.heldWriting(id: "example")
        let digest = try XCTUnwrap(LampAgentRemoteWritingRevision.digest(of: XCTUnwrap(copy)))
        let stamp = await AgentRemoteWritingStamp.current(writingID: "example", store: store)
        XCTAssertEqual(stamp?.revision, 12345)
        XCTAssertEqual(stamp?.digest, digest)
        let other = await AgentRemoteWritingStamp.current(writingID: "EXAMPLE", store: store)
        XCTAssertNil(other, "Another writing, which isn't here")
    }

    func testHeldAndLinkedWritingPreferExactSpelling() async throws {
        let store = try await moved(row("abc"))
        let lower = try await store.held(spelled: "ABC")
        XCTAssertEqual(lower?.id, "abc")
        let link = await LinkedWriting.load(id: "ABC", opensAssistant: true, store: store)
        XCTAssertEqual(link?.id, "abc")
        XCTAssertEqual(link?.moduleId, "journal")
        XCTAssertEqual(link?.opensAssistant, true)
        try await arrive("Capitals", 43, id: "ABC", in: store)
        let exact = try await store.held(spelled: "abc")
        let upper = try await store.held(spelled: "Abc")
        let absent = try await store.held(spelled: "gone")
        XCTAssertEqual(exact?.id, "abc")
        XCTAssertEqual(upper?.id, "ABC")
        XCTAssertNil(absent)
    }

    /// Journal's "abc", and "published" in an installed module, Daily.
    @concurrent private func storeWithInstalledWriting() async throws -> WritingStore {
        let store = try await moved(row("abc"))
        let page = WritingStore.libraryWriting(draft("Published", id: "published"), moduleId: "daily", moduleName: "Daily")
        let file = store.database.documentsURL.appendingPathComponent("daily.lamp")
        try LampPersonalWritingFile.archive([page], moduleID: "daily", name: "Daily").write(to: file)
        try await store.database.phone.library.install(from: file)
        return store
    }

    func testAChatsWritingIsTheOneWithItsExactID() async throws {
        let store = try await storeWithInstalledWriting()
        func load(_ id: String, isInstalled: Bool = false) async throws -> LinkedWriting? {
            try await LinkedWriting.load(chatOf: id, isInstalled: isInstalled, on: "Study", store: store)
        }
        let held = try await load("abc")
        XCTAssertEqual(held?.id, "abc")
        XCTAssertEqual(held?.moduleId, "journal")
        XCTAssertEqual(held?.opensAssistant, true)
        XCTAssertEqual(held?.chosen, .init(mac: "Study"))
        let other = try await load("ABC")
        XCTAssertNil(other, "Another writing, which isn't here")
        try await arrive("Capitals", 43, id: "ABC", in: store)
        let upper = try await load("ABC"), lower = try await load("abc")
        XCTAssertEqual(upper?.id, "ABC")
        XCTAssertEqual(lower?.id, "abc")

        let installed = try await load("published", isInstalled: true)
        XCTAssertEqual(installed?.moduleId, "daily")
        XCTAssertEqual(installed?.chosen, .init(mac: "Study", isInstalled: true))
        for (id, isInstalled) in [("published", false), ("PUBLISHED", true), ("abc", true)] {
            let none = try await load(id, isInstalled: isInstalled)
            XCTAssertNil(none, id)
        }
    }

    // MARK: A chat chosen in Chats

    private func summary(about id: String, _ title: String, own: Bool = true) -> LampAgentRemoteChatSummary {
        .init(id: "writing:" + id, title: "Asked", subtitle: title, kind: LampAgentRemoteChatSummary.writing, writingID: id,
              provider: "claude", providerName: "Claude", acceptsMessages: own)
    }

    private var readerSummary: LampAgentRemoteChatSummary {
        var chat = LampAgentRemoteChatSummary(
            id: "reader", title: "Grace", subtitle: "Romans 5:20", kind: LampAgentRemoteChatSummary.reader,
            provider: "claude", providerName: "Claude", acceptsMessages: true
        )
        chat.reading = .init(verse: 45_005_020, chapter: 45_005_000, translationID: "BSB")
        return chat
    }

    /// Why a writing didn't open, as Chats keeps it.
    @MainActor private final class Said {
        var message: UnopenedWriting?
        var binding: Binding<UnopenedWriting?> { Binding { self.message } set: { self.message = $0 } }
    }

    @MainActor private func open(
        _ id: String, _ title: String = "Held", own: Bool = true, in nav: AppNavigator, _ store: WritingStore
    ) async throws -> String? {
        let said = Said()
        await (try XCTUnwrap(ListedChat(summary(about: id, title, own: own))))
            .openWriting(id, in: nav, on: "Study", store: store, failed: said.binding).value
        return said.message?.message
    }

    /// This device, paired with these Macs and with nothing of its own kept.
    @MainActor private func client(pairedWith macs: LoopbackMac...) throws -> AgentRemoteClient {
        let keys = ["agentRemote.lastHostID", "agentRemote.lastHostName", "agentRemote.lastPairing"]
        let before = keys.map { UserDefaults.standard.object(forKey: $0) }
        let memory = AgentRemoteMemory(storage: AgentRemoteTests.InMemorySecrets()), suite = TemporaryDefaults()
        let book = AgentRemoteAddressBook(defaults: suite.defaults)
        for mac in macs {
            memory.remember(mac.remembered)
            book.keep(try XCTUnwrap(LampAgentRemoteAddress.parse(mac.address)), name: mac.remembered.name)
        }
        let client = AgentRemoteClient(memory: memory, addressBook: book)
        addTeardownBlock { @MainActor in
            client.stop()
            macs.forEach { $0.stop() }
            for (key, value) in zip(keys, before) { UserDefaults.standard.set(value, forKey: key) }
            withExtendedLifetime(suite) {}
        }
        return client
    }

    @MainActor private func wait(for client: AgentRemoteClient, _ isDone: @escaping (AgentRemoteClient) -> Bool) async {
        let done = expectation(description: "The client is there")
        done.assertForOverFulfill = false
        // It tells of a change before it is made.
        let seen = client.objectWillChange.sink { DispatchQueue.main.async { if isDone(client) { done.fulfill() } } }
        if isDone(client) { done.fulfill() }
        await fulfillment(of: [done], timeout: 20)
        seen.cancel()
    }

    @MainActor private func nextTurns() async {
        for _ in 0..<5 { await withCheckedContinuation { done in DispatchQueue.main.async { done.resume() } } }
    }

    @MainActor func testAWritingsChatOpensOverChatsAndGoesBackThere() async throws {
        let store = try await storeWithInstalledWriting()
        for (id, own) in [("abc", true), ("published", false)] {
            let nav = AppNavigator.seeing()
            nav.open(.chats)
            let failure = try await open(id, own: own, in: nav, store)
            XCTAssertNil(failure)
            XCTAssertEqual(nav.path.map(\.place), [.chats, .writing])
            XCTAssertNil(nav.presented)
            guard case .writing(let writing)? = nav.path.last else { return XCTFail("No writing") }
            XCTAssertEqual(writing.linked.id, id)
            XCTAssertTrue(writing.linked.opensAssistant)
            nav.pop()
            XCTAssertEqual(nav.path, [.chats])
        }
    }

    @MainActor func testAWritingsChatSaysWhyItDoesNotOpen() async throws {
        let store = try await storeWithInstalledWriting(), here = LibrarySyncPass.here, nav = AppNavigator.seeing()
        nav.open(.chats)
        let gone = try await open("ABC", "Sunday", in: nav, store)
        XCTAssertEqual(gone, "“Sunday” isn’t on \(here). It may not have synced yet, or it may have been deleted.")
        let elsewhere = try await open("abc", "Daily Light", own: false, in: nav, store)
        XCTAssertEqual(elsewhere, "“Daily Light” isn’t in the modules on \(here).")
        let early = try await open("abc", in: nav, try fixture())
        XCTAssertEqual(early, ModuleDatabase.KindNotReady(kind: .devotional).localizedDescription)
        XCTAssertEqual(nav.path, [.chats])
    }

    /// Going back as its writing is read, or AI features turned off by then:
    /// it neither opens nor says why.
    @MainActor func testAWritingsChatGivenUpNeitherOpensNorSaysWhy() async throws {
        for id in ["abc", "gone"] {
            for goesBack in [true, false] {
                var store = try await storeWithInstalledWriting(), aiEnabled = true
                let nav = AppNavigator.seeing(aiEnabled: { aiEnabled })
                nav.open(.chats)
                store.afterRead = { @MainActor in if goesBack { nav.pop() } else { aiEnabled = false } }
                let failure = try await open(id, in: nav, store)
                XCTAssertNil(failure)
                XCTAssertEqual(nav.path, goesBack ? [] : [.chats])
            }
        }
    }

    /// Holds whatever passes it until it is opened.
    @MainActor private final class Gate {
        private(set) var reached = 0
        private(set) var isGivenUp = false
        private var isOpen = false, waiting: [CheckedContinuation<Void, Never>] = []
        func pass() async {
            reached += 1
            guard !isOpen else { return }
            await withTaskCancellationHandler {
                await withCheckedContinuation { waiting.append($0) }
            } onCancel: {
                Task { @MainActor in self.isGivenUp = true }
            }
        }
        func open() {
            isOpen = true
            waiting.forEach { $0.resume() }
            waiting = []
        }
    }

    /// Chats in a window of its own, from a Mac that lists a reader's chat,
    /// "Grace", and a writing's, "Held".
    @MainActor private final class HostedChats {
        let hosted: Hosted, nav: AppNavigator, client: AgentRemoteClient, pane: PhoneStudyPane
        private let suite = TemporaryDefaults()
        /// Holds the reader chat's translation, and the writing, until let go.
        let translation = Gate(), writing = Gate()

        init(client: AgentRemoteClient, store: WritingStore, nav: AppNavigator) {
            var store = store
            store.afterRead = { [writing] in await writing.pass() }
            (self.nav, self.client) = (nav, client)
            pane = PhoneStudyPane(defaults: suite.defaults, aiEnabled: true)
            nav.open(.chats)
            hosted = Hosted(ChatsView(client: client, pane: pane, store: store, resolve: { [translation] id in
                await translation.pass()
                return id
            }).navigates(with: nav).defaultAppStorage(suite.defaults))
        }

        func tap(_ title: String) async throws {
            try await hosted.eventually(title) {
                hosted.spoken.first { $0.accessibilityLabel?.hasPrefix(title) == true && $0.accessibilityTraits.contains(.button) }?
                    .accessibilityActivate() == true
            }
        }
    }

    @MainActor private func hostedChats(_ levels: ScriptedLevels? = nil) async throws -> HostedChats {
        let mac = try await LoopbackMac("Study", chats: [readerSummary, summary(about: "abc", "Held")])
        let client = try client(pairedWith: mac)
        client.connect(to: mac.host)
        await wait(for: client) { !$0.chats.isEmpty }
        return HostedChats(client: client, store: try await storeWithInstalledWriting(), nav: .seeing(levels))
    }

    /// Each chosen while the other is on its way.
    @MainActor func testTheChatChosenLastOpens() async throws {
        var chats = try await hostedChats()
        try await chats.tap("Held")
        try await chats.hosted.eventually("the writing") { chats.writing.reached == 1 }
        let given = chats.nav.writingLoad
        try await chats.tap("Grace")
        try await chats.hosted.eventually("the translation") { chats.translation.reached == 1 }
        chats.writing.open()
        await given?.value
        XCTAssertEqual(chats.nav.path, [.chats], "The writing opened")
        chats.translation.open()
        try await chats.hosted.eventually("the reader") { chats.nav.path.map(\.place) == [.reader] }
        XCTAssertEqual(chats.client.openChatID, "reader")
        chats.hosted.close()

        chats = try await hostedChats()
        try await chats.tap("Grace")
        try await chats.hosted.eventually("the translation") { chats.translation.reached == 1 }
        try await chats.tap("Held")
        chats.translation.open()
        await nextTurns()
        XCTAssertEqual(chats.nav.path, [.chats])
        chats.writing.open()
        try await chats.hosted.eventually("the writing") { chats.nav.path.map(\.place) == [.chats, .writing] }
        guard case .writing(let page)? = chats.nav.path.last else { return XCTFail("No writing") }
        XCTAssertEqual(page.linked.chosen.mac, chats.client.chatsHostSecret)
        XCTAssertNil(chats.client.openChatID)
        chats.hosted.close()
    }

    @MainActor func testAReaderChatChosenInAWindowSinceClosedDoesNotOpen() async throws {
        let chats = try await hostedChats()
        try await chats.tap("Grace")
        try await chats.hosted.eventually("the translation") { chats.translation.reached == 1 }
        chats.hosted.close()
        try await chats.hosted.eventually("it being given up") { chats.translation.isGivenUp }
        chats.translation.open()
        await nextTurns()
        XCTAssertEqual(chats.nav.path, [.chats])
        XCTAssertNil(chats.client.openChatID)
        XCTAssertFalse(chats.pane.study.isChatOpen)
    }

    /// Nothing keeps the navigator of a window closed while a writing chosen
    /// there waits for what is in front.
    @MainActor func testAClosedWindowsChatIsLetGo() async throws {
        weak var closed: AppNavigator?
        do {
            let levels = ScriptedLevels(), chats = try await hostedChats(levels)
            chats.writing.open()
            closed = chats.nav
            levels.isCovered = true
            try await chats.tap("Held")
            try await chats.hosted.eventually("the writing") { chats.writing.reached == 1 }
            await chats.nav.writingLoad?.value
            XCTAssertTrue(chats.nav.settle(), "It isn't waited for")
            XCTAssertEqual(chats.nav.path, [.chats])
            chats.hosted.close()
        }
        for _ in 0..<100 where closed != nil { await nextTurns() }
        XCTAssertNil(closed)
    }

    // MARK: The Mac a chat was chosen on

    @MainActor private static let chatID = "writing:abc", startKey = AgentRemoteClient.newChatKey(writing: "abc")

    @MainActor private func assistant(
        on mac: LoopbackMac?, _ client: AgentRemoteClient, store: WritingStore? = nil, id: String = "abc",
        isInstalled: Bool = false, selection: String? = nil
    ) throws -> Hosted {
        var writing = AgentRemoteWriting(id: id, moduleID: "journal", title: "Held", selection: selection)
        writing.chosen = .init(mac: mac?.remembered.hostSecret, isInstalled: isInstalled)
        return Hosted(AskAssistantSheet(writing: writing, client: client, store: try store ?? fixture()))
    }

    @MainActor private func connect(_ client: AgentRemoteClient, to mac: LoopbackMac) async {
        client.connect(to: mac.host, chosen: false)
        await wait(for: client) { $0.phase == .connected(mac.host.name) && $0.hasCurrentList }
    }

    /// The last panel to go ends the connection.
    @MainActor private func close(_ hosted: Hosted, _ client: AgentRemoteClient) async {
        hosted.close()
        await wait(for: client) { $0.phase == .stopped }
    }

    /// AI features on for this test, whatever the setting, as a demo turns
    /// them on, without the demo.
    @MainActor private func turnAIOn() {
        func tell() { NotificationCenter.default.post(name: .userDatabaseDidChange, object: nil) }
        // Made when first asked for, and told of nothing before.
        _ = AIFeatures.shared
        UserDefaults.standard.set("on", forKey: "AgentRemoteDemo")
        tell()
        UserDefaults.standard.removeObject(forKey: "AgentRemoteDemo")
        XCTAssertTrue(AIFeatures.shared.isEnabled)
        addTeardownBlock { @MainActor in tell() }
    }

    /// The writing's own page, as a navigator opens it.
    private struct Pages: View {
        @Bindable var nav: AppNavigator
        let client: AgentRemoteClient, store: WritingStore

        var body: some View {
            NavigationStack(path: $nav.stack) {
                Color.clear.navigationDestination(for: AppNavigator.Screen.self) { screen in
                    if case .writing(let writing) = screen { page(writing.linked) }
                }
            }
            .navigates(with: nav)
        }

        private func page(_ linked: LinkedWriting) -> DevotionalView {
            var page = DevotionalView(devotional: linked.devotional, moduleId: linked.moduleId, store: store,
                                      openedAfter: linked.openedAfter, since: linked.since)
            page.assistantClient = client
            return page
        }
    }

    private static let missing = "The Mac this chat is on wasn’t found."

    /// Two Macs each have a chat about the writing. The one chosen in Chats
    /// is shown on its own Mac alone, unless the person chooses the other.
    @MainActor func testAWritingsChatIsNotTakenToAnotherMac() async throws {
        turnAIOn()
        for (id, own) in [("abc", true), ("published", false)] {
            let study = try await LoopbackMac("Study", chats: [summary(about: id, "Held", own: own)])
            let kitchen = try await LoopbackMac("Kitchen", chats: [summary(about: id, "Held", own: own)])
            let client = try client(pairedWith: study, kitchen), chatID = "writing:" + id
            let store = try await storeWithInstalledWriting(), nav = AppNavigator(aiEnabled: { true }), said = Said()
            await connect(client, to: study)
            let hosted = Hosted(Pages(nav: nav, client: client, store: store))
            await (try XCTUnwrap(ListedChat(client.chats[0])))
                .openWriting(id, in: nav, on: client.chatsHostSecret, store: store, failed: said.binding).value
            XCTAssertNil(said.message)
            try await hosted.eventually("its own chat") { hosted.reads("From Study") }
            XCTAssertEqual(hosted.says("A writing from a module can’t be changed"), !own)
            if own {
                client.setDraft("Why?", for: chatID)
                try await hosted.tap("Send")
                try await hosted.eventually("the question") { study.asked == ["Why?"] }
            }

            await connect(client, to: kitchen)
            try await hosted.eventually("the message") { hosted.says(Self.missing) }
            await nextTurns()
            XCTAssertNil(client.openChatID, "The other Mac's chat opened")
            XCTAssertFalse(hosted.reads("From Kitchen"))
            XCTAssertFalse(hosted.says("Send"), "A message could be sent")
            XCTAssertFalse(hosted.says("Try Again"))

            await connect(client, to: study)
            try await hosted.eventually("its own chat again") { hosted.reads("From Study") }

            await connect(client, to: kitchen)
            try await hosted.eventually("the message") { hosted.says(Self.missing) }
            try await hosted.eventually("Kitchen") {
                hosted.spoken.first { $0.accessibilityLabel?.contains("Kitchen") == true && $0.accessibilityTraits.contains(.button) }?
                    .accessibilityActivate() == true
            }
            try await hosted.eventually("the chat on the Mac chosen") { hosted.reads("From Kitchen") }
            XCTAssertFalse(hosted.says(Self.missing), "The choice doesn't stand")
            XCTAssertEqual(kitchen.asked, [])

            try await hosted.tap("Close")
            try await hosted.eventually("the writing alone") { hosted.window.rootViewController?.presentedViewController == nil }
            nav.stack = []
            // The stack can keep the last page it showed until it goes too.
            hosted.close()
            try await hosted.eventually("the writing let go") { !OpenFiles.writings.contains(id) }
        }
    }

    /// With no Mac named, whichever it is will do.
    @MainActor func testAWritingsOwnAssistantIsOnAnyMac() async throws {
        let kitchen = try await LoopbackMac("Kitchen", chats: [summary(about: "abc", "Held")])
        let client = try client(pairedWith: kitchen)
        await connect(client, to: kitchen)
        let hosted = try assistant(on: nil, client)
        try await hosted.eventually("the chat") { hosted.reads("From Kitchen") }
        hosted.close()
    }

    private static let busy = AgentRemoteFailureText.text(code: LampAgentRemoteFailure.busy, message: nil)

    @MainActor private func ask(_ words: String, in place: String, _ client: AgentRemoteClient, _ store: WritingStore) {
        client.setDraft(words, for: place)
        client.ask(in: place, about: "abc", store: store)
        XCTAssertEqual(client.draft(for: place), "")
        XCTAssertEqual(client.questions.all.last?.words, words)
    }

    /// The copy of a writing held here, as `LoopbackMac.targets` tells it.
    @MainActor private func copy(of id: String, _ store: WritingStore) async throws -> String {
        let read = await AgentRemoteWritingStamp.current(writingID: id, store: store)
        let stamp = try XCTUnwrap(read)
        return "\(stamp.revision.map(String.init) ?? "-") \(stamp.digest)"
    }

    /// Asks one the Mac turns down.
    @MainActor private func refused(
        _ words: String, in place: String, _ client: AgentRemoteClient, _ mac: LoopbackMac, _ store: WritingStore
    ) async throws {
        let asked = mac.asked + [words]
        ask(words, in: place, client, store)
        try await mac.has(asked)
        mac.refuse()
        await wait(for: client) { $0.questions.all.last?.problem == Self.busy }
    }

    /// Asked on Study, other words typed, and Kitchen connected before the
    /// writing was read: it waits for Study, beside them, and goes to neither.
    @MainActor func testAQuestionGoesToTheMacItWasAskedOn() async throws {
        for (id, hasChat) in [("abc", true), ("abc", false), ("gone", true), ("gone", false)] {
            let chats = hasChat ? [summary(about: id, "Held")] : [readerSummary]
            let study = try await LoopbackMac("Study", chats: chats), kitchen = try await LoopbackMac("Kitchen", chats: chats)
            let client = try client(pairedWith: study, kitchen), gate = Gate()
            var store = try await storeWithInstalledWriting()
            store.afterRead = { await gate.pass() }
            let place = hasChat ? "writing:" + id : AgentRemoteClient.newChatKey(writing: id), of = "\(id), \(hasChat)"
            await connect(client, to: study)
            let hosted = try assistant(on: nil, client, store: store, id: id)
            func ready(_ mac: LoopbackMac) async throws {
                try await hosted.eventually("the composer") {
                    hasChat ? hosted.reads("From \(mac.host.name)") : hosted.says("Ask the assistant about")
                }
            }
            try await ready(study)
            client.setDraft("Why?", for: place)
            client.setSelection("In the beginning", for: place)
            try await hosted.tap("Send")
            XCTAssertEqual(client.draft(for: place), "", of)
            client.setDraft("Something else", for: place)
            try await hosted.eventually("the writing") { gate.reached == 1 }
            XCTAssertTrue(hosted.says("Why?"), of)

            await connect(client, to: kitchen)
            try await ready(kitchen)
            XCTAssertFalse(hosted.says("Why?"), of)
            gate.open()
            client.setDraft("How?", for: place)
            try await hosted.tap("Send")
            try await hosted.eventually("the second") {
                id == "gone" ? client.questions.all.last?.problem == AgentRemoteWritingStamp.unreadable : !kitchen.asked.isEmpty
            }
            XCTAssertEqual(kitchen.asked, id == "gone" ? [] : ["How?"], of)

            await connect(client, to: study)
            try await ready(study)
            let question = try XCTUnwrap(client.questions.all.first)
            XCTAssertEqual(question.words, "Why?", of)
            XCTAssertEqual(question.selection, "In the beginning", of)
            XCTAssertEqual(question.problem, AgentRemoteQuestion.unsent, of)
            XCTAssertEqual(client.draft(for: place), "Something else", of)
            XCTAssertEqual(study.asked, [], of)
            try await hosted.tap("Try Again")
            if id == "abc" {
                try await study.has(["Why?"])
                XCTAssertEqual(study.requests, [question.id], of)
                let copy = try await copy(of: id, store)
                XCTAssertEqual(study.targets, ["\(hasChat ? place : id) In the beginning \(copy)"], of)
                XCTAssertEqual(kitchen.targets, ["\(hasChat ? place : id) - \(copy)"], of)
            } else {
                try await hosted.eventually("why not") { client.questions[question.id]?.problem == AgentRemoteWritingStamp.unreadable }
                XCTAssertEqual(study.asked, [], of)
            }
            hosted.close()
        }
    }

    /// The connection ends with a question on its way. The Mac names it on
    /// coming back, and it goes; or it doesn't, and it waits for the person,
    /// who is told it may have arrived.
    @MainActor func testAQuestionCutOffBeforeItsAnswer() async throws {
        for (place, arrived) in [(Self.chatID, true), (Self.chatID, false), (Self.startKey, true), (Self.startKey, false)] {
            let isFirst = place == Self.startKey, of = "\(place), \(arrived)"
            let mac = try await LoopbackMac("Study", chats: isFirst ? [readerSummary] : [summary(about: "abc", "Held")])
            let client = try client(pairedWith: mac), store = try await storeWithInstalledWriting()
            await connect(client, to: mac)
            if !isFirst {
                client.open(place)
                await wait(for: client) { $0.chat?.id == place }
            }
            ask("Why?", in: place, client, store)
            try await mac.has(["Why?"])
            mac.cut()
            await wait(for: client) { $0.questions.all.first?.problem == AgentRemoteQuestion.unanswered }
            XCTAssertFalse(client.isStartingChat, of)
            let id = try XCTUnwrap(client.questions.all.first?.id)
            XCTAssertEqual(mac.requests, [id], of)

            // Its chat is on the Mac now. That is asked before it's tried.
            mac.chats = [summary(about: "abc", "Held")]
            if arrived { mac.named = [id] }
            await connect(client, to: mac)
            if isFirst {
                client.tryAgain(id, store: store)
                XCTAssertEqual(client.openChatID, Self.chatID, of)
            }
            if client.chat == nil { XCTAssertFalse(client.canTryAgain(try XCTUnwrap(client.questions[id])), of) }
            await wait(for: client) { $0.chat?.id == Self.chatID }
            await nextTurns()
            XCTAssertEqual(mac.asked, ["Why?"], of)
            if arrived {
                XCTAssertTrue(client.questions.all.isEmpty, of)
            } else {
                XCTAssertEqual(client.questions[id]?.problem, AgentRemoteQuestion.unanswered, of)
                client.tryAgain(id, store: store)
                try await mac.has(["Why?", "Why?"])
                XCTAssertEqual(mac.requests, [id, id], of)
                mac.begin(in: Self.chatID)
                await wait(for: client) { $0.questions.all.isEmpty }
            }
            client.stop()
        }
    }

    /// A question in a writing's chat waits beside the first asked about it.
    /// Each is tried, turned down and edited by itself.
    @MainActor func testTwoQuestionsWaitEachByItself() async throws {
        for ends in ["refused", "disconnected"] {
            let mac = try await LoopbackMac("Study", chats: [readerSummary])
            let client = try client(pairedWith: mac), store = try await storeWithInstalledWriting()
            await connect(client, to: mac)
            try await refused("First", in: Self.startKey, client, mac, store)
            mac.chats = [summary(about: "abc", "Held")]
            client.refreshChats()
            await wait(for: client) { $0.chats.first?.writingID == "abc" }
            let hosted = try assistant(on: mac, client, store: store)
            try await hosted.eventually("the chat") { hosted.reads("From Study") }
            ask("Second", in: Self.chatID, client, store)
            // One at a time goes, and the other stays as it was.
            let first = client.questions.all[0]
            client.tryAgain(first.id, store: store)
            XCTAssertEqual(client.questions[first.id], first)
            try await mac.has(["First", "Second"])
            if ends == "refused" { mac.refuse() } else { await connect(client, to: mac) }
            await wait(for: client) { $0.questions.all.last?.problem != nil && $0.chat != nil }
            XCTAssertEqual(client.questions.all.map(\.words), ["First", "Second"], ends)
            XCTAssertEqual(client.questions[first.id], first, ends)
            XCTAssertEqual(client.questions.all[1].mayHaveArrived, ends == "disconnected")
            try await hosted.eventually("why") { hosted.says(ends == "disconnected" ? "Not confirmed. Your Mac may" : "Not sent. A reply") }
            XCTAssertFalse(hosted.says("Not sent. Not confirmed"))
            // Each can be reached by more than one way through the screen.
            func buttons(_ title: String) -> [NSObject] {
                var frames: Set<String> = []
                return hosted.spoken.filter { $0.accessibilityLabel == title && frames.insert("\($0.accessibilityFrame)").inserted }
                    .sorted { $0.accessibilityFrame.minY < $1.accessibilityFrame.minY }
            }
            try await hosted.eventually("both") { buttons("Try Again").count == 2 && buttons("Edit").count == 2 }

            client.setDraft("Typed", for: Self.chatID)
            _ = buttons("Edit").first?.accessibilityActivate()
            try await hosted.eventually("the first in the composer") { client.draft(for: Self.chatID) == "Typed\nFirst" }
            XCTAssertEqual(client.questions.all.map(\.words), ["Second"], ends)
            try await hosted.eventually("one") { buttons("Try Again").count == 1 }
            try await hosted.tap("Try Again")
            try await mac.has(["First", "Second", "Second"])
            XCTAssertEqual(mac.requests[1], mac.requests[2], ends)
            mac.begin(in: Self.chatID)
            await wait(for: client) { $0.questions.all.isEmpty }
            await close(hosted, client)
        }
    }

    /// Two windows try the same question, each twice: it goes once, and
    /// turned down, is kept once.
    @MainActor func testAQuestionTriedTwiceAtOnceGoesOnce() async throws {
        for place in [Self.chatID, Self.startKey] {
            let chats = place == Self.chatID ? [summary(about: "abc", "Held")] : [readerSummary]
            let mac = try await LoopbackMac("Study", chats: chats), client = try client(pairedWith: mac), gate = Gate()
            var store = try await storeWithInstalledWriting()
            await connect(client, to: mac)
            if place == Self.chatID {
                client.open(place)
                await wait(for: client) { $0.chat?.id == place }
            }
            try await refused("Why?", in: place, client, mac, store)
            store.afterRead = { await gate.pass() }
            let windows = [try assistant(on: mac, client, store: store), try assistant(on: mac, client, store: store)]
            for window in windows { try await window.eventually("Try Again") { window.says("Try Again") } }
            let buttons = windows.compactMap { window in window.spoken.first { $0.accessibilityLabel == "Try Again" } }
            XCTAssertEqual(buttons.count, 2)
            for button in buttons + buttons { _ = button.accessibilityActivate() }
            let id = try XCTUnwrap(client.questions.all.first?.id)
            XCTAssertNil(client.questions[id]?.problem, "The buttons did nothing")
            client.tryAgain(id, store: store)
            try await windows[0].eventually("the writing") { gate.reached > 0 }
            gate.open()
            try await mac.has(["Why?", "Why?"])
            // The Mac answers in order: with its list, it has had them all.
            client.tryAgain(id, store: store)
            mac.refuse()
            await wait(for: client) { $0.questions[id]?.problem != nil }
            XCTAssertEqual(mac.requests, [id, id])
            XCTAssertEqual(gate.reached, 1)
            XCTAssertEqual(client.questions.all.map(\.id), [id])
            windows.forEach { $0.close() }
        }
    }

    /// Its connection ended and came back as its writing was read, and it was
    /// tried again: the first try's reading, ending first or last, is nothing
    /// to the second.
    @MainActor func testATryEndsWithItsConnection() async throws {
        for endsLast in [false, true] {
            let mac = try await LoopbackMac("Study", chats: [readerSummary]), client = try client(pairedWith: mac)
            let first = Gate(), second = Gate()
            var early = try await storeWithInstalledWriting(), late = early
            early.afterRead = { await first.pass() }
            late.afterRead = { await second.pass() }
            await connect(client, to: mac)
            ask("Why?", in: Self.startKey, client, early)
            while first.reached == 0 { await nextTurns() }
            await connect(client, to: mac)
            let id = try XCTUnwrap(client.questions.all.first?.id)
            client.tryAgain(id, store: late)
            while second.reached == 0 { await nextTurns() }
            if !endsLast {
                let trying = client.questions[id]
                first.open()
                for _ in 0..<20 { await nextTurns() }
                XCTAssertEqual(client.questions[id], trying)
                XCTAssertEqual(mac.asked, [])
            }
            second.open()
            try await mac.has(["Why?"])
            mac.refuse()
            await wait(for: client) { $0.questions[id]?.problem == Self.busy }
            first.open()
            for _ in 0..<20 { await nextTurns() }
            XCTAssertEqual(client.questions[id]?.problem, Self.busy)
            XCTAssertEqual(mac.asked, ["Why?"])
            client.stop()
        }
    }

    /// Kept for a chat, a question and a draft stay with it whatever a list
    /// leaves out. Told by the Mac that the open chat has gone, they go where
    /// another of its kind begins.
    @MainActor func testWhatWasKeptMovesOnTheMacsWordAlone() async throws {
        for (place, begins) in [(Self.chatID, Self.startKey), ("reader", AgentRemoteClient.newChatKey)] {
            let mac = try await LoopbackMac("Study", chats: [summary(about: "abc", "Held"), readerSummary])
            let client = try client(pairedWith: mac), store = try await storeWithInstalledWriting()
            let writingID = place == "reader" ? nil : "abc", listed = mac.chats
            await connect(client, to: mac)
            client.open(place)
            await wait(for: client) { $0.chat?.id == place }
            client.setDraft("Why?", for: place)
            client.ask(in: place, about: writingID, reading: writingID == nil ? .init() : nil, store: store)
            try await mac.has(["Why?"])
            mac.refuse()
            await wait(for: client) { $0.questions.all.first?.problem == Self.busy }
            let id = try XCTUnwrap(client.questions.all.first?.id)
            client.setDraft("Later", for: place)
            client.setDraft("Sooner", for: begins)
            client.closeChat()
            mac.chats = []
            client.refreshChats()
            await wait(for: client) { $0.chats.isEmpty }
            XCTAssertEqual(client.questions[id]?.place, place)
            XCTAssertEqual(client.draft(for: place), "Later")

            mac.chats = listed
            client.refreshChats()
            await wait(for: client) { !$0.chats.isEmpty }
            client.open(place)
            await wait(for: client) { $0.chat?.id == place }
            mac.lose(place)
            await wait(for: client) { $0.openChatID == nil }
            XCTAssertEqual(client.questions[id]?.place, begins)
            XCTAssertEqual(client.questions[id]?.problem, Self.busy)
            XCTAssertEqual(client.draft(for: place), "")
            XCTAssertEqual(client.draft(for: begins), "Sooner\n\nLater")
            client.stop()
        }
    }

    private enum Leaving: CaseIterable {
        case closedThenRefused, closedThenGone, refusedThenClosed, triedAgain, edited, anotherOpened, anotherMac
    }

    /// The Mac opens a new chat and then refuses its first question: the chat
    /// never began. Once it's left, the question and any draft are a new
    /// chat's again.
    @MainActor func testAFirstQuestionRefusedInItsChatIsANewChatsAgain() async throws {
        for writingID in [nil, "abc"] as [String?] {
            for leaving in Leaving.allCases {
                let of = "\(writingID ?? "reader"), \(leaving)"
                let mac = try await LoopbackMac("Study", chats: [readerSummary]), kitchen = try await LoopbackMac("Kitchen", chats: [])
                let client = try client(pairedWith: mac, kitchen), store = try await storeWithInstalledWriting()
                let begins = writingID.map(AgentRemoteClient.newChatKey(writing:)) ?? AgentRemoteClient.newChatKey
                await connect(client, to: mac)
                let (id, place) = try await begun(about: writingID, client, mac, store)
                func refused(_ code: String = LampAgentRemoteFailure.needsSetup) async {
                    mac.refuse(code)
                    await wait(for: client) { $0.questions[id]?.problem != nil }
                }
                switch leaving {
                case .closedThenRefused, .closedThenGone:
                    client.closeChat()
                    XCTAssertEqual(client.questions[id]?.place, place, of)
                    await refused(leaving == .closedThenGone ? LampAgentRemoteFailure.notFound : LampAgentRemoteFailure.needsSetup)
                case .triedAgain:
                    await refused()
                    client.tryAgain(id, store: store)
                    try await mac.has(["Why?", "Why?"])
                    client.closeChat()
                    XCTAssertEqual(client.questions[id]?.place, place, of)
                    await refused()
                case .edited:
                    await refused()
                    client.setDraft(try XCTUnwrap(client.takeBack(id)).words, for: place)
                    client.closeChat()
                case .refusedThenClosed, .anotherOpened, .anotherMac:
                    await refused()
                    XCTAssertEqual(client.questions[id]?.place, place, of)
                    if leaving == .refusedThenClosed { client.closeChat() }
                    if leaving == .anotherOpened { client.open("reader") }
                    if leaving == .anotherMac {
                        await connect(client, to: kitchen)
                        await connect(client, to: mac)
                    }
                }
                XCTAssertEqual(client.draft(for: place), "", of)
                XCTAssertEqual(client.draft(for: begins), leaving == .edited ? "Why?" : "Later", of)
                if leaving != .edited {
                    XCTAssertEqual(client.questions[id]?.place, begins, of)
                    XCTAssertEqual(client.questions[id]?.startsChat, true, of)
                }
                client.stop()
            }
        }
    }

    /// Asks a new chat's first question, whose chat the Mac opens with
    /// nothing said in it, and writes more there.
    @MainActor private func begun(
        about writingID: String?, _ client: AgentRemoteClient, _ mac: LoopbackMac, _ store: WritingStore
    ) async throws -> (question: UUID, chat: String) {
        let key = writingID.map(AgentRemoteClient.newChatKey(writing:)) ?? AgentRemoteClient.newChatKey
        client.setDraft("Why?", for: key)
        client.ask(in: key, about: writingID, reading: writingID == nil ? .init() : nil, store: store)
        try await mac.has(["Why?"])
        var new = writingID.map { summary(about: $0, "Held") } ?? readerSummary
        if writingID == nil { new.id = "begun" }
        mac.start(new)
        await wait(for: client) { $0.chat?.id == new.id }
        client.setDraft("Later", for: new.id)
        return (try XCTUnwrap(client.questions.all.first?.id), new.id)
    }

    /// With anything else said in the chat, or the question not refused but
    /// unanswered, what's kept for it stays.
    @MainActor func testAChatThatMayHaveBegunKeepsItsQuestion() async throws {
        for what in ["a snapshot", "another provider's", "an event", "no answer"] {
            let mac = try await LoopbackMac("Study", chats: []), client = try client(pairedWith: mac)
            await connect(client, to: mac)
            let (id, place) = try await begun(about: nil, client, mac, try await storeWithInstalledWriting())
            switch what {
            case "a snapshot":
                var new = readerSummary
                new.id = place
                mac.chats = [new]
                mac.show(place)
            case "another provider's":
                // Nothing said with the provider it is with now.
                var new = readerSummary
                (new.id, new.updatedAt) = (place, Date(timeIntervalSince1970: 1))
                mac.start(new)
            case "an event": mac.hear(in: place)
            default: mac.cut()
            }
            if what == "no answer" {
                await wait(for: client) { $0.questions[id]?.mayHaveArrived == true }
            } else {
                await wait(for: client) { $0.chat?.messages.isEmpty == false || $0.chat?.summary.updatedAt != nil }
                mac.refuse()
                await wait(for: client) { $0.questions[id]?.problem == Self.busy }
            }
            client.closeChat()
            XCTAssertEqual(client.questions[id]?.place, place, what)
            XCTAssertEqual(client.draft(for: place), "Later", what)
            client.stop()
        }
    }

    /// A chat refused while another is being started keeps its words, which
    /// that one would take, until the start is over in any way.
    @MainActor func testARefusedChatsWordsAreNotTakenByAnotherStart() async throws {
        for ends in ["opened", "refused", "disconnected"] {
            let mac = try await LoopbackMac("Study", chats: []), client = try client(pairedWith: mac)
            let new = AgentRemoteClient.newChatKey
            await connect(client, to: mac)
            let (id, place) = try await begun(about: nil, client, mac, try await storeWithInstalledWriting())
            client.closeChat()
            client.setDraft("Second", for: new)
            client.ask(in: new, reading: .init())
            try await mac.has(["Why?", "Second"])
            let second = try XCTUnwrap(client.questions.all.last?.id)
            mac.refuse(only: id)
            await wait(for: client) { $0.questions[id]?.problem != nil }
            XCTAssertEqual(client.questions[id]?.place, place, ends)
            XCTAssertEqual(client.draft(for: place), "Later", ends)
            switch ends {
            case "opened":
                mac.start(readerSummary)
                await wait(for: client) { $0.chat?.id == "reader" }
                XCTAssertEqual(client.draft(for: "reader"), "", "Another chat's words")
            case "refused":
                mac.refuse()
                await wait(for: client) { $0.questions[second]?.problem != nil }
            default:
                mac.cut()
                await wait(for: client) { $0.questions[second]?.mayHaveArrived == true }
            }
            XCTAssertEqual(client.questions[id]?.place, new, ends)
            XCTAssertEqual(client.draft(for: new), "Later", ends)
            client.stop()
        }
    }

    /// Tried again, and its chat left as its writing was read: it isn't sent
    /// as another chat's first, but kept, where a new chat begins.
    @MainActor func testAQuestionTriedAgainInAChatThatNeverBeganIsNotSentElsewhere() async throws {
        let mac = try await LoopbackMac("Study", chats: [readerSummary]), client = try client(pairedWith: mac), gate = Gate()
        var store = try await storeWithInstalledWriting()
        await connect(client, to: mac)
        let (id, place) = try await begun(about: "abc", client, mac, store)
        mac.refuse()
        await wait(for: client) { $0.questions[id]?.problem != nil }
        store.afterRead = { await gate.pass() }
        client.tryAgain(id, store: store)
        client.open("reader")
        XCTAssertEqual(client.questions[id]?.place, place)
        gate.open()
        await wait(for: client) { $0.questions[id]?.problem != nil || mac.asked.count > 1 }
        XCTAssertEqual(client.questions[id]?.problem, AgentRemoteClient.chatClosed)
        XCTAssertEqual(client.questions[id]?.place, Self.startKey)
        XCTAssertEqual(client.draft(for: Self.startKey), "Later")
        XCTAssertEqual(mac.asked, ["Why?"])
        client.stop()
    }

    /// A new chat left and asked for again before its first turn began, when
    /// the Mac has nothing to show of it: its question may yet be answered.
    @MainActor func testAQuestionIsNotFailedByItsChatBeingRefused() async throws {
        let mac = try await LoopbackMac("Study", chats: []), client = try client(pairedWith: mac)
        await connect(client, to: mac)
        client.setDraft("Why?", for: AgentRemoteClient.newChatKey)
        client.ask(in: AgentRemoteClient.newChatKey, reading: .init())
        try await mac.has(["Why?"])
        var begun = readerSummary
        begun.id = "begun"
        mac.start(begun)
        await wait(for: client) { $0.chat?.id == "begun" }
        client.closeChat()
        client.open("begun")
        await wait(for: client) { $0.openChatID == nil }
        let question = try XCTUnwrap(client.questions.all.first)
        XCTAssertEqual(question.problem, AgentRemoteQuestion.unanswered)
        XCTAssertTrue(question.mayHaveArrived)
        XCTAssertEqual(question.place, AgentRemoteClient.newChatKey)
        mac.begin(in: "begun")
        await wait(for: client) { $0.questions.all.isEmpty }
        XCTAssertEqual(mac.asked, ["Why?"])
    }

    /// Codex is chosen for a writing's first question, and the writing has a
    /// chat with Claude, known before Send or found as the writing is read:
    /// the person is told, and the question goes there if they try again.
    @MainActor func testAFirstQuestionIsNotGivenToAnotherProvider() async throws {
        for (isKnown, opens, chosen) in [(true, false, "codex"), (false, false, "codex"), (false, true, "codex"), (false, true, "claude")] {
            let held = summary(about: "abc", "Held"), of = "\(isKnown), \(opens), \(chosen)"
            let mac = try await LoopbackMac("Study", chats: isKnown ? [held] : [readerSummary])
            let client = try client(pairedWith: mac), gate = Gate()
            var store = try await storeWithInstalledWriting()
            store.afterRead = { await gate.pass() }
            mac.setup = setup
            await connect(client, to: mac)
            await wait(for: client) { $0.setup != nil }
            client.chooseForNewChat(.init(provider: chosen), kind: LampAgentRemoteChatSummary.writing, at: Self.startKey)
            ask("Why?", in: Self.startKey, client, store)
            while gate.reached == 0 { await nextTurns() }
            mac.chats = [held]
            client.refreshChats()
            await wait(for: client) { $0.chats.first?.writingID == "abc" }
            if opens {
                client.open(Self.chatID, carryingDraftFrom: Self.startKey)
                await wait(for: client) { $0.chat != nil }
            }
            gate.open()
            if chosen == "claude" {
                try await mac.has(["Why?"])
                client.stop()
                continue
            }
            await wait(for: client) { $0.questions.all.first?.problem != nil }
            let question = try XCTUnwrap(client.questions.all.first)
            XCTAssertEqual(question.problem, "This writing already has a chat with Claude.", of)
            XCTAssertEqual(client.newChatChosen(kind: LampAgentRemoteChatSummary.writing, at: Self.startKey).provider, "claude", of)
            XCTAssertEqual(mac.asked, [], of)
            // In the chat, its provider can be changed first.
            if opens {
                client.setChoices(.init(provider: "codex"))
                await wait(for: client) { !$0.isChangingChoices }
            }
            client.tryAgain(question.id, store: store)
            try await mac.has(["Why?"])
            XCTAssertEqual(mac.answering, [opens ? "codex" : "claude"], of)
            client.stop()
        }
    }

    /// Longer than the panel, a question's end is in view as it's sent, and
    /// what went wrong with it once it's refused.
    @MainActor func testARefusedQuestionIsScrolledTo() async throws {
        let mac = try await LoopbackMac("Study", chats: [summary(about: "abc", "Held")]), client = try client(pairedWith: mac)
        let store = try await storeWithInstalledWriting(), words = Array(repeating: "Why?", count: 80).joined(separator: "\n")
        await connect(client, to: mac)
        let hosted = try assistant(on: mac, client, store: store)
        try await hosted.eventually("the chat") { hosted.reads("From Study") }
        ask(words, in: Self.chatID, client, store)
        try await mac.has([words])
        try await hosted.eventually("the question") { hosted.says("Why?") }
        await nextTurns()
        mac.refuse()
        await wait(for: client) { $0.questions.all.first?.problem != nil }
        try await hosted.eventually("Try Again in view") {
            guard let button = hosted.spoken.first(where: { $0.accessibilityLabel == "Try Again" }),
                  let send = hosted.spoken.first(where: { $0.accessibilityLabel == "Send" }) else { return false }
            return button.accessibilityFrame.maxY <= send.accessibilityFrame.minY
        }
        hosted.close()
    }

    /// A first question, sent as the writing's chat was being opened, and
    /// that chat closed: it's still followed, so its turn beginning is heard.
    @MainActor func testClosingAChatAFirstQuestionWentToEndsTheStart() async throws {
        let mac = try await LoopbackMac("Study", chats: [readerSummary]), client = try client(pairedWith: mac), gate = Gate()
        var store = try await storeWithInstalledWriting()
        store.afterRead = { await gate.pass() }
        await connect(client, to: mac)
        ask("Why?", in: Self.startKey, client, store)
        while gate.reached == 0 { await nextTurns() }
        mac.chats = [summary(about: "abc", "Held"), readerSummary]
        client.refreshChats()
        await wait(for: client) { $0.chats.count == 2 }
        mac.holdsOpening = true
        client.open(Self.chatID)
        gate.open()
        try await mac.has(["Why?"])
        XCTAssertTrue(client.isStartingChat)
        mac.show(Self.chatID)
        await wait(for: client) { $0.chat != nil }
        client.closeChat()
        mac.chats.removeLast()
        // The Mac answers in order: with its list, it has had the closing.
        client.refreshChats()
        await wait(for: client) { $0.chats.count == 1 }
        XCTAssertEqual(mac.followed, Self.chatID)
        mac.begin(in: Self.chatID)
        await wait(for: client) { $0.questions.all.isEmpty }
        XCTAssertFalse(client.isStartingChat)
    }

    private var setup: LampAgentRemoteSetup {
        .init(providers: ["claude", "codex"].map { .init(id: $0, name: $0, shortName: $0, systemImage: "terminal",
                                                         connection: .init(state: LampAgentRemoteSetup.Connection.connected),
                                                         modelHint: "", effortHint: "") },
              readerProvider: "claude", writingProvider: "claude",
              access: .init(modulesEnabled: true, allModules: false, personalStudy: true))
    }

    /// Another window chooses for its own new chat as this one's writing is
    /// read. Refused, the question can be given to another provider.
    @MainActor func testAQuestionGoesToWhoWasChosenForIt() async throws {
        let mac = try await LoopbackMac("Study", chats: [readerSummary]), client = try client(pairedWith: mac), gate = Gate()
        let kind = LampAgentRemoteChatSummary.writing, elsewhere = AgentRemoteClient.newChatKey(writing: "other")
        var store = try await storeWithInstalledWriting()
        store.afterRead = { await gate.pass() }
        mac.setup = setup
        await connect(client, to: mac)
        await wait(for: client) { $0.setup != nil }
        client.chooseForNewChat(.init(provider: "codex"), kind: kind, at: Self.startKey)
        client.chooseForNewChat(.init(model: "large"), kind: kind, at: Self.startKey)
        client.chooseForNewChat(.init(effort: "high"), kind: kind, at: Self.startKey)
        ask("Why?", in: Self.startKey, client, store)
        while gate.reached == 0 { await nextTurns() }
        XCTAssertFalse(client.canChoose(in: Self.startKey))
        client.chooseForNewChat(.init(provider: "claude"), kind: kind, at: Self.startKey)
        client.chooseForNewChat(.init(provider: "claude"), kind: kind, at: elsewhere)
        XCTAssertEqual(client.newChatChosen(kind: kind, at: Self.startKey).provider, "codex")
        XCTAssertEqual(client.newChatChosen(kind: kind, at: elsewhere).provider, "claude")
        gate.open()
        try await mac.has(["Why?"])
        mac.refuse(LampAgentRemoteFailure.needsSetup)
        await wait(for: client) { $0.questions.all.first?.problem != nil }
        let id = try XCTUnwrap(client.questions.all.first?.id)
        client.tryAgain(id, store: store)
        try await mac.has(["Why?", "Why?"])
        mac.refuse(LampAgentRemoteFailure.needsSetup)
        await wait(for: client) { $0.questions.all.first?.problem != nil }
        XCTAssertTrue(client.canChoose(in: Self.startKey))
        client.chooseForNewChat(.init(provider: "claude"), kind: kind, at: Self.startKey)
        XCTAssertEqual(client.newChatChosen(kind: kind, at: Self.startKey).provider, "claude")
        client.tryAgain(id, store: store)
        try await mac.has(["Why?", "Why?", "Why?"])
        XCTAssertEqual(mac.choices, ["codex large high", "codex large high", "claude  "])
    }

    /// In a chat, who answers is the chat's: it can be changed with a refused
    /// question waiting, of which none goes until the Mac has changed it, and
    /// then to its new provider.
    @MainActor func testWhoAnswersCanBeChangedOnceAQuestionIsRefused() async throws {
        let mac = try await LoopbackMac("Study", chats: [readerSummary]), client = try client(pairedWith: mac)
        let store = try await storeWithInstalledWriting()
        await connect(client, to: mac)
        try await refused("First", in: Self.startKey, client, mac, store)
        mac.chats = [summary(about: "abc", "Held")]
        client.refreshChats()
        await wait(for: client) { $0.chats.first?.writingID == "abc" }
        client.open(Self.chatID)
        await wait(for: client) { $0.chat?.id == Self.chatID }
        ask("Second", in: Self.chatID, client, store)
        XCTAssertFalse(client.canChoose(in: Self.chatID))
        client.setChoices(.init(provider: "codex"))
        XCTAssertFalse(client.isChangingChoices)
        try await mac.has(["First", "Second"])
        mac.refuse(LampAgentRemoteFailure.needsSetup)
        await wait(for: client) { $0.questions.all.last?.problem != nil }
        XCTAssertTrue(client.canChoose(in: Self.chatID))
        client.setChoices(.init(provider: "codex"))
        XCTAssertTrue(client.isChangingChoices)
        XCTAssertFalse(client.questions.all.contains(where: client.canTryAgain))
        await wait(for: client) { !$0.isChangingChoices }
        XCTAssertEqual(client.chat?.summary.provider, "codex")
        client.tryAgain(try XCTUnwrap(client.questions.all.last?.id), store: store)
        try await mac.has(["First", "Second", "Second"])
        XCTAssertEqual(mac.answering.last, "codex")
    }

    /// A button for a question asked on Study, pressed with Kitchen connected.
    @MainActor func testAQuestionIsOnlyActedOnWithItsMac() async throws {
        let study = try await LoopbackMac("Study", chats: [readerSummary]), kitchen = try await LoopbackMac("Kitchen", chats: [readerSummary])
        let client = try client(pairedWith: study, kitchen), store = try await storeWithInstalledWriting()
        await connect(client, to: study)
        try await refused("Why?", in: Self.startKey, client, study, store)
        let question = try XCTUnwrap(client.questions.all.first)
        await connect(client, to: kitchen)
        client.tryAgain(question.id, store: store)
        XCTAssertNil(client.takeBack(question.id))
        XCTAssertEqual(client.questions.all, [question])
        await connect(client, to: study)
        XCTAssertEqual(client.takeBack(question.id), question)
        XCTAssertEqual(kitchen.asked, [])
    }

    /// The Mac names a question in its chat's snapshot, come once another
    /// chat was opened.
    @MainActor func testAQuestionNamedInAChatNotShowingHasArrived() async throws {
        let mac = try await LoopbackMac("Study", chats: [summary(about: "abc", "Held"), readerSummary]), client = try client(pairedWith: mac)
        let store = try await storeWithInstalledWriting()
        await connect(client, to: mac)
        client.open(Self.chatID)
        await wait(for: client) { $0.chat?.id == Self.chatID }
        ask("Why?", in: Self.chatID, client, store)
        try await mac.has(["Why?"])
        mac.cut()
        await wait(for: client) { $0.questions.all.first?.problem == AgentRemoteQuestion.unanswered }
        mac.holdsOpening = true
        await connect(client, to: mac)
        client.open("reader")
        mac.show("reader")
        await wait(for: client) { $0.chat?.id == "reader" }
        XCTAssertEqual(client.questions.all.count, 1)
        mac.named = Set(mac.requests)
        mac.show(Self.chatID)
        await wait(for: client) { $0.questions.all.isEmpty }
        XCTAssertEqual(client.chat?.id, "reader")
    }

    /// Asked as a first question, and the writing's chat found and opened as
    /// its writing was read: the Mac goes on in that chat, whichever way it
    /// was asked, and nothing is being started any more.
    @MainActor func testAFirstQuestionInAChatAlreadyOpenIsOver() async throws {
        for isShown in [true, false] {
            let mac = try await LoopbackMac("Study", chats: [readerSummary]), client = try client(pairedWith: mac), gate = Gate()
            var store = try await storeWithInstalledWriting()
            store.afterRead = { await gate.pass() }
            await connect(client, to: mac)
            ask("Why?", in: Self.startKey, client, store)
            while gate.reached == 0 { await nextTurns() }
            if isShown {
                mac.chats = [summary(about: "abc", "Held")]
                client.refreshChats()
                await wait(for: client) { $0.chats.first?.writingID == "abc" }
                client.open(Self.chatID, carryingDraftFrom: Self.startKey)
                await wait(for: client) { $0.chat?.id == Self.chatID }
            }
            gate.open()
            try await mac.has(["Why?"])
            XCTAssertEqual(client.isStartingChat, !isShown)
            mac.begin(in: Self.chatID)
            await wait(for: client) { $0.questions.all.isEmpty }
            XCTAssertFalse(client.isStartingChat)
            client.stop()
        }
    }

    /// Its chat has gone from the Mac: the question can begin another, about
    /// the same writing as it's held here.
    @MainActor func testAQuestionWhoseChatHasGoneBeginsAnother() async throws {
        let mac = try await LoopbackMac("Study", chats: [summary(about: "abc", "Held")])
        let client = try client(pairedWith: mac), store = try await storeWithInstalledWriting()
        let copy = try await copy(of: "abc", store)
        await connect(client, to: mac)
        client.open(Self.chatID)
        await wait(for: client) { $0.chat?.id == Self.chatID }
        ask("Why?", in: Self.chatID, client, store)
        try await mac.has(["Why?"])
        let id = try XCTUnwrap(client.questions.all.first?.id)
        mac.chats = [readerSummary]
        mac.refuse(LampAgentRemoteFailure.notFound)
        await wait(for: client) { $0.questions[id]?.problem != nil && !$0.chats.contains { $0.id == Self.chatID } }
        XCTAssertNil(client.openChatID)
        XCTAssertEqual(client.questions[id]?.place, Self.startKey)
        client.tryAgain(id, store: store)
        try await mac.has(["Why?", "Why?"])
        XCTAssertTrue(client.isStartingChat)
        XCTAssertEqual(mac.requests, [id, id])
        XCTAssertEqual(mac.targets, ["\(Self.chatID) - \(copy)", "abc - \(copy)"])
        client.stop()
    }

    /// Another window opens another chat over an installed writing's. Neither
    /// takes it back by itself; asked to, this one does.
    @MainActor func testAnInstalledWritingsChatIsOpenedAgainWhenAsked() async throws {
        let mac = try await LoopbackMac("Study", chats: [summary(about: "abc", "Held", own: false), readerSummary])
        let client = try client(pairedWith: mac)
        await connect(client, to: mac)
        let hosted = try assistant(on: mac, client, isInstalled: true)
        try await hosted.eventually("its chat") { hosted.reads("From Study") }
        client.open("reader")
        try await hosted.eventually("what happened") { hosted.says("Another chat was opened in place of this one.") }
        await wait(for: client) { $0.chat?.id == "reader" }
        mac.chats[0].title = "Renamed"
        client.refreshChats()
        await wait(for: client) { $0.chats.first?.title == "Renamed" }
        for _ in 0..<20 { await nextTurns() }
        XCTAssertEqual(client.openChatID, "reader", "It was taken from the other window")
        XCTAssertFalse(hosted.says("Try Again"))
        try await hosted.tap("Open This Chat")
        try await hosted.eventually("its chat") { hosted.reads("From Study") }
        XCTAssertEqual(client.openChatID, Self.chatID)
        hosted.close()
    }

    /// The same ID is a writing in a module on one Mac, and the person's own
    /// on the other. Neither's chat is the other's, nor once it has changed.
    @MainActor func testAnInstalledWritingsChatIsNotOneOfTheirOwn() async throws {
        for isInstalled in [true, false] {
            let study = try await LoopbackMac("Study", chats: [summary(about: "abc", "Held", own: !isInstalled)])
            let kitchen = try await LoopbackMac("Kitchen", chats: [summary(about: "abc", "Held", own: isInstalled)])
            let client = try client(pairedWith: study, kitchen)
            func isKeptOut(_ hosted: Hosted, of mac: String, saying why: String? = nil) async throws {
                try await hosted.eventually("what is said for it on \(mac)") {
                    hosted.says(isInstalled ? why ?? "This chat isn’t on \(mac)." : "Ask the assistant about")
                }
                await nextTurns()
                XCTAssertFalse(hosted.reads("From"), "The other's chat is shown")
                XCTAssertEqual(hosted.says("Send"), !isInstalled)
            }
            await connect(client, to: kitchen)
            client.setDraft("Mine", for: Self.startKey)
            client.setSelection("Chosen", for: Self.startKey)
            var hosted = try assistant(on: nil, client, isInstalled: isInstalled, selection: isInstalled ? nil : "Chosen")
            try await isKeptOut(hosted, of: "Kitchen")
            XCTAssertNil(client.openChatID)
            XCTAssertEqual(client.draft(for: Self.startKey), "Mine")
            XCTAssertEqual(client.selection(for: Self.startKey), "Chosen")
            await close(hosted, client)

            await connect(client, to: study)
            let store = try await storeWithInstalledWriting()
            if isInstalled {
                // The person's own: asked in its chat before that Mac had the
                // other, and as a first question.
                study.chats = [summary(about: "abc", "Held")]
                client.refreshChats()
                client.open(Self.chatID)
                await wait(for: client) { $0.chat?.summary.acceptsMessages == true }
                try await refused("Earlier", in: Self.chatID, client, study, store)
                client.closeChat()
                try await refused("Own question", in: Self.startKey, client, study, store)
                client.setDraft("Mine", for: Self.chatID)
                study.chats = [summary(about: "abc", "Held", own: false)]
                client.refreshChats()
                await wait(for: client) { $0.chats.first?.acceptsMessages == false }
            }
            hosted = try assistant(on: study, client, isInstalled: isInstalled)
            try await hosted.eventually("its own chat") { hosted.reads("From Study") }
            if isInstalled {
                XCTAssertTrue(hosted.says("A writing from a module can’t be changed"))
                for own in ["Earlier", "Own question", "Mine", "Try Again", "Edit", "Send"] {
                    XCTAssertFalse(hosted.says(own), "\(own) is shown")
                }
                XCTAssertNil(hosted.find(UITextField.self))
                client.ask(in: Self.chatID, about: "abc", store: store)
                client.questions.all.forEach { client.tryAgain($0.id, store: store) }
                await nextTurns()
                XCTAssertEqual(client.questions.all.map(\.problem), [Self.busy, Self.busy], "It takes no messages")
                XCTAssertEqual(client.draft(for: Self.chatID), "Mine")
                XCTAssertEqual(study.asked, ["Earlier", "Own question"])
            }
            // Listed twice, as a Mac with both does, and opened as the other.
            study.chats = [isInstalled, !isInstalled].map { summary(about: "abc", "Held", own: $0) }
            client.refreshChats()
            await wait(for: client) { $0.chats.count == 2 }
            study.show(Self.chatID)
            try await isKeptOut(hosted, of: "Study", saying: "Another chat was opened in place of this one.")
            await close(hosted, client)
        }
    }

    /// Chosen in Study's list, and Kitchen connected by the time its panel is
    /// up: what is open and written there stays, and Study's waits for Study.
    @MainActor func testAChatOfAnotherMacChangesNothingOnThisOne() async throws {
        let study = try await LoopbackMac("Study", chats: [summary(about: "abc", "Held")])
        let kitchen = try await LoopbackMac("Kitchen", chats: [readerSummary])
        let client = try client(pairedWith: study, kitchen)
        for isConnected in [true, false] {
            await connect(client, to: kitchen)
            client.open("reader")
            await wait(for: client) { $0.chat?.id == "reader" }
            client.setSelection("Kitchen's", for: Self.startKey)
            if !isConnected { client.stop() }
            let hosted = try assistant(on: study, client, selection: "Study's")
            try await hosted.eventually("the panel") { hosted.says(isConnected ? Self.missing : "Choose a Mac") }
            await nextTurns()
            XCTAssertEqual(client.openChatID, "reader")
            XCTAssertEqual(client.selection(for: Self.startKey), "Kitchen's")
            await connect(client, to: study)
            try await hosted.eventually("its chat") { hosted.reads("From Study") }
            XCTAssertEqual(client.selection(for: Self.chatID), "Study's")
            await close(hosted, client)
        }
    }

    /// Refused while another chat is being started, a writing's chat opens
    /// once that comes to nothing, which changes nothing else it watches.
    @MainActor func testAWritingsChatOpensOnceAnotherStartIsOver() async throws {
        let study = try await LoopbackMac("Study", chats: [summary(about: "abc", "Held")])
        let client = try client(pairedWith: study)
        await connect(client, to: study)
        client.setDraft("Other", for: AgentRemoteClient.newChatKey)
        client.ask(in: AgentRemoteClient.newChatKey, reading: .init())
        let hosted = try assistant(on: study, client)
        try await hosted.eventually("the panel") { hosted.says("Ask the assistant about") }
        try await hosted.eventually("the other question") { study.asked == ["Other"] }
        await nextTurns()
        XCTAssertNil(client.openChatID)
        study.refuse()
        try await hosted.eventually("its chat") { hosted.reads("From Study") }
        hosted.close()
    }

    func testHeldDeckTitlesKeepBothUnicodeSpellings() async throws {
        let store = try await claimedStore()
        let library = store.database.phone.library
        for (id, title) in [("Café", "First"), ("Cafe\u{301}", "Second")] {
            try await library.savePersonalDevotional(
                WritingStore.libraryWriting(draft(title, id: id), moduleId: "journal", moduleName: "Journal")
            )
        }
        let titles = try await store.titles()
        XCTAssertEqual(titles["Café"], "First")
        XCTAssertEqual(titles["Cafe\u{301}"], "Second")
    }

    func testHeldDeckTitlesKeepFirstDuplicate() {
        let titles = WritingStore.Titles(heldRows: [("abc", "First"), ("abc", "Second")])
        XCTAssertEqual(titles["abc"], "First")
    }

    func testTitlesAndDecksWhenTitlesFail() async throws {
        let store = try await moved(row("abc"))
        let titles = try await store.titles()
        XCTAssertEqual(titles, .init(held: [LampExactID("abc"): "Morning"]))
        let decks = PresentationDeckStorage(documentsURL: store.database.documentsURL)
        for id in ["abc", "gone"] {
            var deck = LampPresentationDeck.starter(title: id, source: .init(kind: .devotional, id: id))
            deck.id = id
            try decks.syncedStore.save(deck)
        }
        let listed = await DeckLibraryView.listing(decks, store: store)
        XCTAssertEqual(listed.entries.map(\.id), ["abc"])
        try spoil(store)
        let fallback = await DeckLibraryView.listing(decks, store: store)
        XCTAssertEqual(Set(fallback.entries.map(\.id)), ["abc", "gone"])
        XCTAssertNil(fallback.titles)
    }

    func testListMatchesStorageForEverySort() async throws {
        var middle = row("c", title: "Middle", second: 43)
        (middle.subtitle, middle.author, middle.seriesName, middle.tags) = ("Second", "Ann", "Psalms", "noon")
        middle.footnotesJson = StoredJSON.string("[^1]: Never listed.")
        let store = try await moved(
            row("a", title: "Zulu", date: "2025-01-01"), row("b", title: "Alpha", date: "2025-01-01", second: 44), middle
        )
        let orders: [DevotionalSortOption: [String]] = [
            .titleAZ: ["b", "c", "a"], .titleZA: ["a", "c", "b"], .lastModified: ["b", "c", "a"],
            .dateNewest: ["b", "a", "c"], .dateOldest: ["c", "b", "a"],
        ]
        for sort in DevotionalSortOption.allCases {
            let list = try await store.list(moduleId: "journal", sort: sort)
            XCTAssertEqual(list.writings.map(\.meta.id), orders[sort], sort.rawValue)
            XCTAssertEqual(list.tags, ["day", "noon", "quiet"])
            XCTAssertEqual(list.categories, ["study"])
            let listed = try XCTUnwrap(list.writings.first { $0.meta.id == "c" })
            XCTAssertEqual(
                [listed.meta.title, listed.meta.subtitle, listed.meta.author, listed.meta.series?.name, listed.markdownContent],
                ["Middle", "Second", "Ann", "Psalms", "One alpha beta gamma three."]
            )
            XCTAssertEqual(listed.meta.tags, ["noon"])
            XCTAssertEqual(listed.meta.lastModified, 43)
            XCTAssertNil(listed.footnotes)
        }
        let rows = try await store.all(moduleId: "journal")
        XCTAssertEqual(rows.map(\.id), ["c", "b", "a"])
        let categories = try await store.usedCategories()
        XCTAssertEqual(categories, ["study"])
    }

    @MainActor func testAgentStampAndUnreadableSend() async throws {
        let store = try await moved(row("abc"))
        let held = try await held("abc", in: store)
        let stamp = await AgentRemoteWritingStamp.current(writingID: "abc", store: store)
        XCTAssertEqual(stamp?.revision, 42)
        XCTAssertEqual(stamp?.digest, try LampAgentRemoteWritingRevision.digest(of: held))
        let missing = await AgentRemoteWritingStamp.current(writingID: "gone", store: store)
        XCTAssertNil(missing)
    }

    @MainActor func testCarryRejectsAMovedSecond() async throws {
        let id = UUID().uuidString
        let store = try await moved(row(id))
        let marks = LampWritingReviewStore(rootURL: store.database.documentsURL)
        let previous = "One alpha beta gamma three."
        try marks.save(LampWritingReview(writingID: id).markingAssistantChange(from: "One two three.", to: previous))
        let before = try marks.review(writingID: id)
        try await arrive(previous, 43, id: id, in: store)
        let carry = WritingReviewMarks.saves.reserveCarry(for: id)
        WritingReviewMarks.carry(
            carry, for: id, from: previous, to: "One alpha mine beta gamma three.", savedAs: 42, in: marks,
            storedRevision: WritingReviewMarks.revisionReader(store),
            onWrite: { XCTFail("Carried over a newer version") }
        )
        await WritingReviewMarks.work.drained()
        XCTAssertEqual(try marks.review(writingID: id), before)
    }

    private func draft(_ title: String = "Edited", id: String = "abc") -> Devotional {
        Devotional(meta: DevotionalMeta(id: id, title: title, created: 1, lastModified: 42),
                   markdownContent: "Text of \(title)")
    }

    @MainActor func testClaimedDocumentShowsExistingAndNewMarksWhenOpenedToRead() async throws {
        let store = try await claimedStore()
        let root = store.database.documentsURL
        let reviews = LampWritingReviewStore(rootURL: root)
        let documents = LibrarySyncPass.documentStore(in: root)
        let id = "abc", name = "outline.md"
        let text = "One bright day."
        let body = LampWritingReview(writingID: id).markingAssistantChange(from: "Before", to: "Held")
        try reviews.save(body)
        XCTAssertTrue(try documents.write(Data(text.utf8), writingID: id, name: name, replacing: nil))
        try reviews.save(LampWritingReview(writingID: id, document: name)
            .markingAssistantChange(from: "One day.", to: text))

        let canEdit = try await store.canEdit(moduleId: "journal")
        let file = try XCTUnwrap(documents.documents(writingID: id).first.map { WritingFile($0) })
        let page = WritingDocumentPage(writingID: id, name: name, file: file,
                                       canEdit: canEdit, showsMarks: true, fontSize: 18, store: store, line: nil, since: 0)
        XCTAssertTrue(page.marksShown)
        let read = try XCTUnwrap(file.contents.decoded?.text)
        func count(_ text: String) -> Int? {
            WritingDocumentMarks.load(writingID: id, document: name, text: text, known: [],
                                      reviews: LampWritingReviewStore(rootURL: root))?.count
        }
        XCTAssertEqual(count(read), 1)
        let changed = read + "\n\nTomorrow."
        XCTAssertTrue(try documents.write(Data(changed.utf8), writingID: id, name: name, replacing: file.contents.bytes))
        _ = try reviews.update(writingID: id, document: name) {
            $0.markingAssistantChange(from: read, to: changed)
        }
        let reopened = try XCTUnwrap(documents.documents(writingID: id).first?.text)
        XCTAssertEqual(count(reopened), 2)
        XCTAssertEqual(try reviews.review(writingID: id), body)
    }

    @MainActor private func editor() async throws -> (WKWebView, TipTapEditorCoordinator) {
        let container = TipTapWebViewContainer()
        let web = container.webView
        let bridge = TipTapEditorCoordinator()
        bridge.webView = web
        let ready = expectation(description: "editor ready")
        bridge.onReady = { ready.fulfill() }
        web.configuration.userContentController.add(bridge, name: "tiptapBridge")
        let page = try XCTUnwrap(Bundle.main.url(forResource: "index", withExtension: "html", subdirectory: "TipTapEditor"))
        web.loadFileURL(page, allowingReadAccessTo: page.deletingLastPathComponent())
        await fulfillment(of: [ready], timeout: 20)
        return (web, bridge)
    }

    @MainActor func testPageStartsBelowTheHostsBarAndScrollsUnderIt() async throws {
        let container = TipTapWebViewContainer(frame: CGRect(x: 0, y: 0, width: 402, height: 874))
        var paddings: [CGFloat] = [], tops: [CGFloat] = []
        container.onHeaderHeightChange = { paddings.append($0) }
        container.onTopInsetChange = { tops.append($0) }
        container.setHeader(Text("In the garden").font(.largeTitle), for: .read, shows: true)
        container.topInset = 116
        container.layoutIfNeeded()
        let heading = try XCTUnwrap(container.subviews.last)
        XCTAssertEqual(heading.frame.minY, 116, accuracy: 0.01)
        let scroll = container.webView.scrollView
        // The bar's height is left once: by the web view, or else by the page.
        XCTAssertEqual(try XCTUnwrap(tops.last) + scroll.contentInset.top, 116)
        XCTAssertEqual(
            try XCTUnwrap(paddings.last) + scroll.contentInset.top, heading.frame.maxY,
            accuracy: 0.01, "The text begins where the heading ends"
        )
        XCTAssertEqual(scroll.contentOffset.y, -scroll.contentInset.top, "It opens at its start")
        if #available(iOS 26.0, *) {
            XCTAssertEqual(scroll.contentInset.top, 116)
            XCTAssertEqual(container.webView.obscuredContentInsets.top, 116, "The caret is brought clear of the bar")
        }

        scroll.contentOffset.y += 50
        XCTAssertEqual(heading.frame.minY, 66, accuracy: 0.01)
        container.topInset = 0 // An access notice stands between the bar and the page.
        container.layoutIfNeeded()
        XCTAssertEqual(heading.frame.minY, -50, accuracy: 0.01, "It stays where it was scrolled to")
        scroll.contentOffset.y -= 50
        XCTAssertEqual(heading.frame.minY, 0, accuracy: 0.01)
        XCTAssertEqual(scroll.contentOffset.y, 0)
        if #available(iOS 26.0, *) { XCTAssertEqual(container.webView.obscuredContentInsets.top, 0) }
        XCTAssertEqual(try XCTUnwrap(paddings.last), heading.frame.maxY, accuracy: 0.01)

        // Read again from elsewhere in the page, it's at its start.
        container.topInset = 116
        container.setHeader(Text("In the garden"), for: .edit, shows: true)
        scroll.contentOffset.y = 300
        container.setHeader(Text("In the garden"), for: .read, shows: true)
        XCTAssertEqual(scroll.contentOffset.y, -scroll.contentInset.top)
    }

    @MainActor func testMarkdownAndPresentingStartBelowTheHostsBar() async throws {
        let (web, bridge) = try await editor()
        defer { web.configuration.userContentController.removeScriptMessageHandler(forName: "tiptapBridge") }
        func top(_ element: String) async throws -> Double? {
            try await web.evaluateJavaScript(
                "parseFloat(getComputedStyle(document.querySelector('\(element)')).paddingTop)"
            ) as? Double
        }
        bridge.setMode(DevotionalViewMode.present.rawValue)
        let presenting = try await top("#tiptap-editor"), markdown = try await top("#markdown-editor")
        bridge.setPageTop(116)
        let lowered = try await top("#tiptap-editor"), loweredMarkdown = try await top("#markdown-editor")
        XCTAssertEqual(try XCTUnwrap(lowered), try XCTUnwrap(presenting) + 116)
        XCTAssertEqual(try XCTUnwrap(loweredMarkdown), try XCTUnwrap(markdown) + 116)
    }

    @MainActor func testThePageEndsClearOfTheBarInEveryMode() async throws {
        let (web, bridge) = try await editor()
        defer { web.configuration.userContentController.removeScriptMessageHandler(forName: "tiptapBridge") }
        func bottom(_ mode: DevotionalViewMode, _ element: String) async throws -> Double? {
            bridge.setMode(mode.rawValue)
            return try await web.evaluateJavaScript(
                "parseFloat(getComputedStyle(document.querySelector('\(element)')).paddingBottom)"
            ) as? Double
        }
        var page = DevotionalView.PageHeight()
        page.safeBottom = 34
        for (controls, reading, writing) in [(48.0, 92.0, 120.0), (110, 154, 154)] {
            page.controls = controls
            bridge.setPageBottom(page.pageBottom)
            let read = try await bottom(.read, "#tiptap-editor")
            let edit = try await bottom(.edit, "#tiptap-editor")
            let markdown = try await bottom(.edit, "#markdown-editor")
            XCTAssertEqual(read, reading)
            XCTAssertEqual(edit, writing)
            XCTAssertEqual(markdown, writing)
        }
    }

    @MainActor func testFormattingToolsStandOnTheBarAsTallAsItIs() {
        var page = DevotionalView.PageHeight()
        page.whole = 800
        page.aboveKeyboard = 800
        page.safeBottom = 34
        page.controls = 110
        XCTAssertEqual(page.toolsLift, 114, "The bar's own height, less its dip, and a gap")
        page.aboveKeyboard = 460
        XCTAssertEqual(page.toolsLift, 0, "The keyboard is taller")
    }

    /// The short bar shown with a hardware keyboard takes the touches beside
    /// it too, so nothing of Lamp's may be level with it.
    @MainActor func testTheBarStandsOnTheShortKeyboardBar() {
        var page = DevotionalView.PageHeight()
        let screen = CGRect(x: 0, y: 0, width: 820, height: 1180)
        page.whole = 1160
        page.safeBottom = 20
        page.controls = 48
        page.aboveKeyboard = 1160
        XCTAssertEqual(page.lift, -6, "With no keyboard it dips into the margin")
        // An iPad's own reports: the bar, then the bar again further up.
        for frame in [CGRect(x: 0, y: 1111.5, width: 820, height: 68.5), CGRect(x: 0, y: 1040.5, width: 820, height: 66)] {
            page.aboveKeyboard = 1111.5
            page.keyboardIsShort = DevotionalView.PageHeight.isShort(frame, on: screen)
            XCTAssertEqual(page.lift, 56.5)
            XCTAssertEqual(page.toolsLift, 66, "The tools stand on the controls")
            XCTAssertEqual(page.pageBottom, 140.5, "The text ends clear of both")
        }
        page.keyboardIsShort = DevotionalView.PageHeight.isShort(CGRect(x: 0, y: 1180, width: 820, height: 0), on: screen)
        XCTAssertEqual(page.lift, -6, "Down again as it goes, whatever room the page has yet")
        page.keyboardIsShort = DevotionalView.PageHeight.isShort(CGRect(x: 0, y: 1180, width: 820, height: 68.5), on: screen)
        XCTAssertEqual(page.lift, -6, "It can keep its height as it goes")
        page.keyboardIsShort = DevotionalView.PageHeight.isShort(CGRect(x: 0, y: 843, width: 820, height: 337), on: screen)
        page.aboveKeyboard = 843
        XCTAssertEqual(page.lift, -6, "A whole keyboard covers it")
        page.aboveKeyboard = 1100
        XCTAssertEqual(page.lift, -6, "And covers it where it takes little of a sheet")
    }

    /// Short of room, two figures to review are said without the mark.
    @MainActor func testReviewCountGivesWayToTheBar() {
        func width(_ type: DynamicTypeSize, offered: CGFloat) -> CGFloat {
            UIHostingController(rootView: DevotionalView.ReviewCount(count: 24, someUnshown: false).dynamicTypeSize(type))
                .sizeThatFits(in: CGSize(width: offered, height: 200)).width
        }
        let whole = width(.accessibility2, offered: 1000)
        XCTAssertLessThan(width(.accessibility2, offered: whole - 1), whole - 30)
        XCTAssertEqual(width(.large, offered: 120), width(.large, offered: 1000), "Ordinary text shows both")
    }

    @MainActor func testReadingShowsWritingMarksWithoutAllowingReviewActions() async throws {
        let (web, bridge) = try await editor()
        defer { web.configuration.userContentController.removeScriptMessageHandler(forName: "tiptapBridge") }
        let text = "One bright day."
        let review = LampWritingReview(writingID: "w").markingAssistantChange(from: "One dark day.", to: text)
        let mode = DevotionalViewMode.read
        bridge.setMode(mode.rawValue)
        bridge.load(text)
        if DevotionalView.showsReviewMarks(mode: mode, marksReviewable: true) {
            bridge.setReviewMarks(review.markedMarkdown(in: text),
                                  changes: review.changes(in: text, ranges: review.highlightedRanges(in: text)))
        }
        let visible = try await web.evaluateJavaScript("""
            Array.from(document.querySelectorAll('.review-mark')).some(mark =>
                mark.getClientRects().length && mark.textContent.includes('bright'))
            """)
        XCTAssertEqual(visible as? Bool, true)
        XCTAssertFalse(DevotionalView.showsReviewMarks(mode: .read, marksReviewable: false))
        XCTAssertFalse(DevotionalView.showsReviewMarks(mode: .present, marksReviewable: true))
        XCTAssertTrue(DevotionalView.showsReviewMarks(mode: .edit, marksReviewable: true))
    }

    @MainActor func testReadOnlyPageRejectsEvenSyntheticReviewPresses() async throws {
        let (web, bridge) = try await editor()
        defer { web.configuration.userContentController.removeScriptMessageHandler(forName: "tiptapBridge") }
        bridge.onReviewClear = { _, _ in XCTFail("Read mode sent a clear") }
        bridge.onReviewRestore = { _, _ in XCTFail("Read mode sent a restore") }
        let result = try await web.callAsyncJavaScript("""
            const page = window.editorAPI
            page.setMode('read')
            page.load('One bright day.')
            page.setReviewMarks('One \(LampWritingReview.markStart)bright\(LampWritingReview.markEnd) day.', [{id:'1', now:'bright', before:'dark'}])
            const press = selector => {
                const button = document.querySelector(selector)
                const hidden = getComputedStyle(button).display === 'none'
                button.dispatchEvent(new PointerEvent('pointerdown', {bubbles:true, cancelable:true}))
                return hidden
            }
            const hiddenRestore = press('.review-restore')
            const preview = !!document.querySelector('.review-popover')
            const hiddenClear = press('.review-clear')
            return {
                hiddenRestore, hiddenClear, previewClosed: !preview,
                markRemains: !!document.querySelector('.review-mark'),
                readOnly: !document.querySelector('.ProseMirror').isContentEditable,
                refusedRestore: page.restoreWording('One dark day.', 'One bright day.') === null,
                unchanged: page.getContent() === 'One bright day.'
            }
            """, arguments: [:], in: nil, contentWorld: .page)
        let checks = try XCTUnwrap(result as? [String: Bool])
        for (name, passed) in checks { XCTAssertTrue(passed, name) }
    }

    @MainActor func testReviewBridgeChecksEditingWhenEachMessageArrives() {
        let bridge = TipTapEditorCoordinator()
        var mode = DevotionalViewMode.edit
        var actions: [String] = []
        bridge.connectReviewActions(editing: { mode == .edit }, clear: { _, _ in actions.append("clear") },
                                    restore: { _, _ in actions.append("restore") })
        mode = .read
        bridge.onReviewClear?("marked", nil)
        bridge.onReviewRestore?("id", nil)
        XCTAssertTrue(actions.isEmpty)
        mode = .edit
        bridge.onReviewClear?("marked", nil)
        bridge.onReviewRestore?("id", nil)
        XCTAssertEqual(actions, ["clear", "restore"])
    }

    @MainActor func testBundleCSPBlocksDataImages() async throws {
        let (web, _) = try await editor()
        defer { web.configuration.userContentController.removeScriptMessageHandler(forName: "tiptapBridge") }
        let loaded = try await web.callAsyncJavaScript("""
            const img = new Image()
            img.src = document.createElement('canvas').toDataURL()
            try { await img.decode(); return true } catch { return false }
            """, arguments: [:], in: nil, contentWorld: .page)
        XCTAssertEqual(loaded as? Bool, false)
    }

    @MainActor func testSamePathReplacementChangesBothPictureKeys() async throws {
        let store = try await moved()
        let ref = DevotionalMediaReference(id: "pic", type: .image, filename: "map.png", mimeType: "image/png")
        try store.ensureMediaFolder(writingId: "abc", moduleId: "journal")
        let file = try store.mediaFolder(writingId: "abc", moduleId: "journal").appendingPathComponent(ref.filename)
        let view = TipTapEditorView(markdownContent: .constant(""), fontSize: 16, editMode: .visual,
                                    viewMode: .read, mediaRefs: [ref], devotionalId: "abc", moduleId: "journal")
        var previous: (NotePictureMap, [String: EditorPicture])?
        for (size, time) in [(1, 10), (1, 20), (2, 20)] {
            try Data(repeating: 1, count: size).write(to: file, options: .atomic)
            try FileManager.default.setAttributes([.modificationDate: Date(timeIntervalSince1970: Double(time))],
                                                  ofItemAtPath: file.path)
            let note: NotePictureMap = ["pic": file]
            let writing = view.mediaMapKey(store: store)
            if let previous {
                XCTAssertNotEqual(note.cacheKey, previous.0.cacheKey)
                XCTAssertNotEqual(writing, previous.1)
            }
            previous = (note, writing)
        }
    }

    @MainActor func testAnEditorWithNoPicturesAsksForNoStore() async throws {
        let store = try await moved()
        var asked = 0
        func ask() -> WritingStore { asked += 1; return store }
        for refs in [nil, []] as [[DevotionalMediaReference]?] {
            let view = TipTapEditorView(markdownContent: .constant(""), fontSize: 16, editMode: .visual,
                                        viewMode: .read, mediaRefs: refs, devotionalId: "abc", moduleId: "journal")
            XCTAssertTrue(view.mediaMapKey(store: ask()).isEmpty)
        }
        XCTAssertEqual(asked, 0)
    }

    @MainActor func testUnregisteredPictureRequestFails() throws {
        final class Request: NSObject, WKURLSchemeTask {
            let request = URLRequest(url: URL(string: "lamp-picture://image/\(UUID().uuidString)")!)
            var error: URLError?
            func didReceive(_ response: URLResponse) { XCTFail("Unexpected response") }
            func didReceive(_ data: Data) { XCTFail("Unexpected data") }
            func didFinish() { XCTFail("Unexpected success") }
            func didFailWithError(_ error: Error) { self.error = error as? URLError }
        }
        let web = TipTapWebViewContainer().webView
        let handler = try XCTUnwrap(web.configuration.urlSchemeHandler(forURLScheme: WritingPictures.scheme))
        let task = Request()
        handler.webView(web, start: task)
        XCTAssertEqual(task.error?.code, .fileDoesNotExist)
    }

    @MainActor func testEditorServesOnlyRegisteredPictures() async throws {
        let store = try await moved(row("abc"))
        let image = UIGraphicsImageRenderer(size: CGSize(width: 9, height: 6)).image { _ in }
        let ref = try store.saveImage(image, id: "photo", writingId: "abc", moduleId: "journal")
        let file = try XCTUnwrap(store.mediaURL(for: ref, writingId: "abc", moduleId: "journal"))
        XCTAssertEqual(file.deletingLastPathComponent().standardizedFileURL.path,
                       store.database.phone.library.rootURL.appendingPathComponent("Media/Devotionals/abc").standardizedFileURL.path)
        let (web, bridge) = try await editor()
        defer { web.configuration.userContentController.removeScriptMessageHandler(forName: "tiptapBridge") }
        let picture = EditorPicture(file, mimeType: ref.mimeType)
        bridge.setMediaMap([ref.id: picture])
        let titled = #"![Photo](media/photo "A map (north)")"#
        bridge.load(titled)
        let saved = try await web.evaluateJavaScript("window.editorAPI.getContent()")
        XCTAssertEqual(saved as? String, titled)
        func width(src: String? = nil) async throws -> Int? {
            try await web.callAsyncJavaScript("""
                const img = document.querySelector('figure.image-block img')
                if (src) img.src = src
                try { await img.decode(); return img.naturalWidth } catch { return 0 }
                """, arguments: ["src": src ?? ""], in: nil, contentWorld: .page) as? Int
        }
        let original = try await width()
        XCTAssertGreaterThan(original ?? 0, 0)
        let unknown = "lamp-picture://image/\(UUID().uuidString)"
        for src in [file.path, file.absoluteString, unknown] {
            let forged = try await width(src: src)
            XCTAssertEqual(forged, 0, src)
        }
        // Reload the same file name after a sync replacement.
        bridge.setMediaMap([ref.id: picture])
        let before = try await web.evaluateJavaScript("document.querySelector('figure img').src") as? String
        XCTAssertTrue(before?.hasPrefix("lamp-picture://") == true)
        let replacement = UIGraphicsImageRenderer(size: CGSize(width: 29, height: 6)).image { _ in }
        try XCTUnwrap(replacement.jpegData(compressionQuality: 1)).write(to: file, options: .atomic)
        bridge.setMediaMap([ref.id: EditorPicture(file, mimeType: ref.mimeType)])
        let after = try await web.evaluateJavaScript("document.querySelector('figure img').src") as? String
        XCTAssertNotEqual(before, after)
        let replaced = try await width()
        XCTAssertGreaterThan(replaced ?? 0, original ?? 0)
    }

    func testPictureTypeUsesImageExtensionThenMetadataThenFileSignature() throws {
        let jpg = URL(fileURLWithPath: "/tmp/photo.jpg")
        let file = jpg.deletingPathExtension()
        let png = try XCTUnwrap(UIGraphicsImageRenderer(size: CGSize(width: 2, height: 2)).image { _ in }.pngData())
        XCTAssertEqual(WritingPictures.imageType(for: EditorPicture(jpg, mimeType: "image/gif"), prefix: png), "image/jpeg")
        XCTAssertEqual(WritingPictures.imageType(for: EditorPicture(file, mimeType: "image/gif"), prefix: png), "image/gif")
        XCTAssertEqual(WritingPictures.imageType(for: EditorPicture(file, mimeType: "text/html"), prefix: png), "image/png")
        XCTAssertNil(WritingPictures.imageType(for: EditorPicture(file), prefix: Data("unknown".utf8)))
    }

    @MainActor func testClaimedPicturesLoadInTheEditorOnInsertAndAfterSync() async throws {
        let store = try await claimedStore()
        let image = UIGraphicsImageRenderer(size: CGSize(width: 9, height: 6)).image { _ in }
        let ref = try store.saveImage(image, id: "photo", writingId: "abc", moduleId: "journal")
        let url = try XCTUnwrap(store.mediaURL(for: ref, writingId: "abc", moduleId: "journal"))
        let (web, bridge) = try await editor()
        defer { web.configuration.userContentController.removeScriptMessageHandler(forName: "tiptapBridge") }
        func decoded() async throws -> Bool {
            try await web.callAsyncJavaScript("""
                const img = document.querySelector('figure.image-block img')
                if (!img) return false
                try { await img.decode(); return img.naturalWidth > 0 && img.src.startsWith("lamp-picture:") } catch { return false }
                """, arguments: [:], in: nil, contentWorld: .page) as? Bool == true
        }
        bridge.insertImage(mediaId: ref.id, caption: "", picture: EditorPicture(url, mimeType: ref.mimeType))
        let inserted = try await decoded()
        XCTAssertTrue(inserted)
        func hasSource() async throws -> Bool? {
            try await web.evaluateJavaScript(
                "document.querySelector('figure.image-block img')?.hasAttribute('src')"
            ) as? Bool
        }
        bridge.setMediaMap([:])
        bridge.load("![Photo](media/photo)")
        let waiting = try await hasSource()
        XCTAssertEqual(waiting, false)
        bridge.setMediaMap([ref.id: EditorPicture(url, mimeType: ref.mimeType)])
        let arrived = try await decoded()
        XCTAssertTrue(arrived)
        // Undo reconstructs the node from the document loaded before sync.
        let undid = try await web.evaluateJavaScript("""
            (() => {
              const editor = document.querySelector('.ProseMirror').editor
              editor.commands.clearContent()
              return editor.commands.undo()
            })()
            """)
        XCTAssertEqual(undid as? Bool, true)
        let restored = try await decoded()
        XCTAssertTrue(restored)
        bridge.setMediaMap([:])
        let stillShown = try await hasSource()
        XCTAssertEqual(stillShown, false)
    }

    func testMediaUsesOnlyTheFixturesLibrary() async throws {
        let id = "media-" + UUID().uuidString
        let store = try await moved(row(id))
        let folder = store.database.phone.library.rootURL.appendingPathComponent("Media/Devotionals/\(id)")
        let documents = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
        let others = [
            store.database.documentsURL.appendingPathComponent("WritingMedia/journal/\(id)"),
            documents.appendingPathComponent("WritingMedia/journal/\(id)"),
            ModuleDatabase.shared.phone.library.rootURL.appendingPathComponent("Media/Devotionals/\(id)"),
        ]
        defer { for other in others { XCTAssertFalse(FileManager.default.fileExists(atPath: other.path), other.path) } }
        guard try store.mediaFolder(writingId: id, moduleId: "journal").standardizedFileURL.path
                == folder.standardizedFileURL.path else { return XCTFail("Wrong fixture media root") }
        try store.ensureMediaFolder(writingId: id, moduleId: "journal")
        XCTAssertTrue(FileManager.default.fileExists(atPath: folder.path))
        let image = UIGraphicsImageRenderer(size: CGSize(width: 2, height: 2)).image { _ in }
        let picture = try store.saveImage(image, id: "pic", writingId: id, moduleId: "journal")
        let file = folder.appendingPathComponent(picture.filename)
        XCTAssertNotNil(UIImage(contentsOfFile: file.path))
        XCTAssertEqual(try store.mediaURL(for: picture, writingId: id, moduleId: "journal"), file)

        let importer = try await store.importStore(newWritingsInto: "journal")
        let name = try await importer.storeImportedMedia(from: file, writingID: id)
        let imported = folder.appendingPathComponent(name)
        XCTAssertEqual(try Data(contentsOf: imported), try Data(contentsOf: file))
        try await importer.removeImportedMedia(writingID: id, filename: name)
        XCTAssertFalse(FileManager.default.fileExists(atPath: imported.path))

        let source = store.database.documentsURL.appendingPathComponent("source.wav")
        do {
            let format = try XCTUnwrap(AVAudioFormat(standardFormatWithSampleRate: 8000, channels: 1))
            let buffer = try XCTUnwrap(AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 800))
            buffer.frameLength = 800
            buffer.floatChannelData?[0].update(repeating: 0, count: 800)
            try AVAudioFile(forWriting: source, settings: format.settings).write(from: buffer)
        }
        let audio = try store.saveAudio(from: source, id: "clip", writingId: id, moduleId: "journal")
        let ref = try await audio.withMetadata()
        XCTAssertEqual(ref.waveform?.count, 100)
        XCTAssertGreaterThan(try XCTUnwrap(ref.duration), 0)
        let clip = folder.appendingPathComponent("clip.wav")
        XCTAssertEqual(try store.mediaURL(for: ref, writingId: id, moduleId: "journal"), clip)
        XCTAssertEqual(try Data(contentsOf: clip), try Data(contentsOf: source))
        try FileManager.default.removeItem(at: clip)
        XCTAssertNil(try store.mediaURL(for: ref, writingId: id, moduleId: "journal"))
    }

    func testKeptCopyTakesBackOnlyAddedMediaWhenSaveRefused() async throws {
        var store = try await moved()
        let edits = draft(id: UUID().uuidString)
        let module = "journal"
        let source = try store.mediaFolder(writingId: edits.meta.id, moduleId: module)
        let expected = store.database.phone.library.rootURL.appendingPathComponent("Media/Devotionals/\(edits.meta.id)")
        guard source.standardizedFileURL.path == expected.standardizedFileURL.path else {
            return XCTFail("Wrong kept-copy media root")
        }
        try store.ensureMediaFolder(writingId: edits.meta.id, moduleId: module)
        try Data([1]).write(to: source.appendingPathComponent("one.jpg"))
        let kept = await DevotionalView.keepAsCopy(edits, moduleId: module, publishing: false, store: store)
        let first = try XCTUnwrap(kept)
        let folder = try store.mediaFolder(writingId: first.id, moduleId: module)
        let original = folder.appendingPathComponent("one.jpg")
        XCTAssertEqual(try Data(contentsOf: original), Data([1]))
        try Data([2]).write(to: source.appendingPathComponent("two.jpg"))
        let added = folder.appendingPathComponent("two.jpg")
        // Move the revision after the early check, while the new picture is in place.
        let writes = OSAllocatedUnfairLock(initialState: 0), file = try file(of: store)
        store.beforeWrite = {
            guard writes.withLock({ $0 += 1; return $0 }) == 1 else { return }
            XCTAssertEqual(try Data(contentsOf: added), Data([2]))
            try await file.write {
                try $0.execute(sql: "UPDATE personal_devotionals SET last_modified = ? WHERE id = ?",
                               arguments: [first.second + 1, first.id])
            }
        }
        let retry = await DevotionalView.keepAsCopy(edits, moduleId: module, over: first, publishing: false, store: store)
        let next = try XCTUnwrap(retry)
        XCTAssertEqual(writes.withLock { $0 }, 2)
        XCTAssertNotEqual(next.id, first.id)
        XCTAssertFalse(FileManager.default.fileExists(atPath: added.path))
        XCTAssertEqual(try Data(contentsOf: original), Data([1]))
        let fresh = try store.mediaFolder(writingId: next.id, moduleId: module)
        XCTAssertEqual(try Data(contentsOf: fresh.appendingPathComponent("two.jpg")), Data([2]))
    }

    @MainActor
    func testEditorSaveRefreshesOnlyTheMatchingWritingPin() async throws {
        let id = UUID().uuidString
        let store = try await moved(row(id))
        let writing = draft(id: id)
        let item = writing.writingPin(moduleID: "journal")
        let line = WritingSaveLine(moduleId: "journal", store: store)
        let changes = OSAllocatedUnfairLock(initialState: [LampPinnedItem.ID]())
        let observer = NotificationCenter.default.addObserver(forName: .writingPageSaved, object: nil, queue: nil) { note in
            guard let saved = note.object as? LampPinnedItem.ID, saved.key == item.id.key else { return }
            changes.withLock { $0.append(saved) }
        }
        defer { NotificationCenter.default.removeObserver(observer) }
        let edit = WritingSaveLine.Edit(writing: writing, markdown: "Text of Edited")
        _ = try await line.saveHeld(edit, moduleId: "journal", over: 42, snapshot: line.takeSnapshot(), store: store)
        XCTAssertEqual(changes.withLock { $0 }, [item.id])
        let saved = await item.loadWriting(store: store)
        XCTAssertEqual(saved?.devotional.meta.title, "Edited")
    }

    /// A copy kept as a writing is left can finish after the list is back.
    @MainActor
    func testAKeptCopyRefreshesWhatListsWritingsUnderItsOwnID() async throws {
        let store = try await moved()
        let edits = draft(id: UUID().uuidString)
        let changes = OSAllocatedUnfairLock(initialState: [LampPinnedItem.ID]())
        let observer = NotificationCenter.default.addObserver(forName: .writingPageSaved, object: nil, queue: nil) { note in
            XCTAssertTrue(Thread.isMainThread)
            guard let saved = note.object as? LampPinnedItem.ID, saved.moduleID == LampExactID("journal") else { return }
            changes.withLock { $0.append(saved) }
        }
        defer { NotificationCenter.default.removeObserver(observer) }
        let kept = await DevotionalView.keepAsCopy(edits, moduleId: "journal", publishing: false, store: store)
        let first = try XCTUnwrap(kept)
        XCTAssertNotEqual(first.id, edits.meta.id)
        let own = draft(id: first.id).writingPin(moduleID: "journal").id
        XCTAssertEqual(changes.withLock { $0 }, [own])
        let again = await DevotionalView.keepAsCopy(edits, moduleId: "journal", over: first, publishing: false, store: store)
        XCTAssertEqual(again?.id, first.id)
        XCTAssertEqual(changes.withLock { $0 }, [own, own])
    }

    func testHeldSaveOverItsBaseANewerCopyAndBothKindsOfDeletion() async throws {
        let store = try await moved(row("abc")), core = store.database.phone.library
        let saved = try await store.saveHeld(draft(), moduleId: "journal", over: 42)
        guard case .saved(let second) = saved else { return XCTFail("Expected a save, got \(saved)") }
        XCTAssertGreaterThan(second, 42)
        var rows = try await library(store)
        XCTAssertEqual(rows.map(\.lastModified), [Date(timeIntervalSince1970: TimeInterval(second))])
        let stale = try await store.saveHeld(draft("Stale"), moduleId: "journal", over: 42)
        XCTAssertEqual(stale, .newer)
        rows = try await library(store)
        XCTAssertEqual(rows.map(\.title), ["Edited"])
        XCTAssertEqual(rows.map(\.content), ["Text of Edited"])

        // Another device's, by a clock ahead of this one.
        var ledger = LampPersonalDeletionLedger()
        ledger.recordDeletion(.devotional, "abc", at: Int64(second + 10) * 1_000)
        try await core.mergePersonalDeletionLedger(ledger)
        try await core.applyPersonalDeletionLedger()
        rows = try await library(store)
        XCTAssertEqual(rows, [])
        let restored = try await store.saveHeld(draft("Back"), moduleId: "journal", over: second)
        guard case .putBack(let back) = restored else { return XCTFail("Expected put back, got \(restored)") }
        XCTAssertGreaterThan(back, second + 10)
        rows = try await library(store)
        XCTAssertEqual(rows.map(\.title), ["Back"])

        try await store.delete(id: "abc", moduleId: "journal")
        let deletion = try await core.writingDeletion(id: "abc")
        XCTAssertNotNil(deletion)
        let refused = try await store.saveHeld(draft(), moduleId: "journal", over: back)
        XCTAssertEqual(refused, .notStored)
        rows = try await library(store)
        XCTAssertEqual(rows, [])
        let after = try await core.writingDeletion(id: "abc")
        XCTAssertEqual(after, deletion)
    }

    func testChangedKeptCopyIsLeftAloneAndNewSaveFollowsDeletion() async throws {
        let ahead = 4_000_000_000
        let store = try await moved(row("abc", second: ahead))
        let refused = try await store.saveKeptCopy(draft(), moduleId: "journal", over: 42)
        XCTAssertNil(refused)
        var rows = try await library(store)
        XCTAssertEqual(rows.map(\.title), ["Morning"])
        try await store.delete(id: "abc", moduleId: "journal")
        let deletion = try await store.database.phone.library.writingDeletion(id: "abc")
        let deleted = try XCTUnwrap(deletion?.deletedAt)
        XCTAssertGreaterThanOrEqual(deleted, Int64(ahead) * 1_000)
        let second = try await store.saveNew(draft(), moduleId: "journal", publishing: false)
        XCTAssertGreaterThan(Int64(second) * 1_000, deleted)
        rows = try await library(store)
        XCTAssertEqual(rows.map(\.lastModified), [Date(timeIntervalSince1970: TimeInterval(second))])
    }

    func testDeleteAfterSyncRemovedTheRowIsStillThisDevices() async throws {
        let store = try await moved(row("abc"))
        try await loseWritingElsewhere(store)
        // Core says there's none to delete, and notes the person's last word.
        do {
            try await store.delete(id: "abc", moduleId: "journal")
            XCTFail("Deleted one that isn't there")
        } catch LampLibraryError.invalidPersonalContent("This writing is not in that module.") {}
        let refused = try await store.saveHeld(draft(), moduleId: "journal", over: 42)
        XCTAssertEqual(refused, .notStored)
        let rows = try await library(store)
        XCTAssertEqual(rows, [])
        let later = try await store.saveHeld(
            draft(), moduleId: "journal", over: 42, openedAfter: store.database.personalWrites.deletions
        )
        guard case .putBack = later else { return XCTFail("Deletion also blocked a later copy") }
    }

    @MainActor private func writes(_ store: WritingStore, copySecond: Int = 42) -> [(String, @MainActor () async throws -> Void)] {
        let edit = draft()
        let copy = draft(id: "copy")
        let new = draft(id: "new")
        return [
            ("saveHeld", { _ = try await store.saveHeld(edit, moduleId: "journal", over: 42) }),
            ("saveKeptCopy", { _ = try await store.saveKeptCopy(copy, moduleId: "journal", over: copySecond) }),
            ("saveNew", { _ = try await store.saveNew(new, moduleId: "journal") }),
            ("delete", { try await store.delete(id: "abc", moduleId: "journal") }),
            ("publish", { try await store.publish(moduleId: "journal") }),
        ]
    }

    @MainActor func testEveryWriteRunsOffMain() async throws {
        var store = try await moved(row("abc"), row("copy"))
        let old = OSAllocatedUnfairLock(initialState: [String]())
        let probes = OSAllocatedUnfairLock(initialState: [Bool]())
        store.beforeWrite = { probes.withLock { $0.append(Thread.isMainThread) } }
        try store.database.write { db in
            db.trace { event in
                let said = "\(event)"
                old.withLock { $0.append(said) }
            }
        }
        defer { try? store.database.write { $0.trace() } }
        for (name, write) in writes(store) {
            old.withLock { $0.removeAll() }
            probes.withLock { $0.removeAll() }
            try await write()
            XCTAssertEqual(old.withLock { $0 }, [], name)
            XCTAssertEqual(probes.withLock { $0 }, [false], name)
        }
    }

    @MainActor func testLibraryWritesLeaveMainAndScheduleOnce() async throws {
        var store = try await claimedStore()
        let manager = try XCTUnwrap(store.manager as? FixtureManager)
        let probes = OSAllocatedUnfairLock(initialState: [Bool]())
        store.beforeWrite = { probes.withLock { $0.append(Thread.isMainThread) } }
        let second = try await store.saveNew(draft(id: "copy"), moduleId: "journal", publishing: false)
        let kept = try await store.saveKeptCopy(draft(id: "copy"), moduleId: "journal", over: second, publishing: false)
        XCTAssertNotNil(kept)
        let stale = try await store.saveKeptCopy(draft(id: "copy"), moduleId: "journal", over: second)
        XCTAssertNil(stale)
        let absent = try await store.saveKeptCopy(draft(id: "gone"), moduleId: "journal", over: second)
        XCTAssertNil(absent)
        let refused = try await store.saveHeld(draft(), moduleId: "journal", over: 1)
        XCTAssertEqual(refused, .newer)
        XCTAssertEqual(manager.passes.withLock { $0 }, 0)
        for (name, write) in writes(store, copySecond: try XCTUnwrap(kept)) {
            probes.withLock { $0.removeAll() }
            try await write()
            XCTAssertEqual(probes.withLock { $0 }, [false], name)
            XCTAssertEqual(manager.passes.withLock { n in defer { n = 0 }; return n }, 1, name)
        }
        let old = try await Task.detached { [store] in try store.database.getDevotionalEntry(id: "abc") }.value
        XCTAssertEqual(old?.title, "Old")
        probes.withLock { $0.removeAll() }
        try await store.reset(moduleId: "journal")
        XCTAssertEqual(probes.withLock { $0 }, [false])
        XCTAssertEqual(manager.passes.withLock { $0 }, 2)
        let rows = try await store.all(moduleId: "journal")
        XCTAssertTrue(rows.isEmpty)
        let blocked = try await store.saveHeld(draft(id: "new"), moduleId: "journal", over: 42)
        XCTAssertEqual(blocked, .notStored)
    }

    func testLibraryHeldSaveAndBothDeletions() async throws {
        let store = try await claimedStore()
        let library = store.database.phone.library
        let result = try await store.saveHeld(draft(), moduleId: "journal", over: 42)
        guard case .saved(let second) = result else { return XCTFail("\(result)") }
        let stale = try await store.saveHeld(draft("Stale"), moduleId: "journal", over: 42)
        XCTAssertEqual(stale, .newer)
        let saved = try await library.heldWriting(id: "abc")
        XCTAssertEqual(saved?.title, "Edited")
        XCTAssertEqual(saved?.lastModified, Date(timeIntervalSince1970: Double(second)))
        try await library.deleteEditableModuleWriting(moduleID: "journal", id: "abc")
        let restored = try await store.saveHeld(draft("Restored"), moduleId: "journal", over: second)
        guard case .putBack(let back) = restored else { return XCTFail("\(restored)") }
        XCTAssertGreaterThan(back, second)
        try await store.delete(id: "abc", moduleId: "journal")
        func bytes() throws -> [Data] {
            try ["UserData.sqlite", "UserData.sqlite-wal"].compactMap {
                let url = library.rootURL.appendingPathComponent($0)
                return FileManager.default.fileExists(atPath: url.path) ? try Data(contentsOf: url) : nil
            }
        }
        let before = try bytes()
        XCTAssertFalse(before.isEmpty)
        let local = try await store.saveHeld(draft(), moduleId: "journal", over: back)
        XCTAssertEqual(local, .notStored)
        XCTAssertEqual(try bytes(), before)
    }

    func testLibraryNilBaseDoesNotOverwriteStoredCopy() async throws {
        let store = try await claimedStore()
        let result = try await store.saveHeld(draft(), moduleId: "journal", over: nil)
        XCTAssertEqual(result, .newer)
    }

    func testLibraryDeleteWaitsForPutBackAcrossStores() async throws {
        var saving = try await claimedStore()
        let deleting = WritingStore(database: saving.database, manager: saving.manager)
        let entered = AsyncStream<Void>.makeStream()
        let resume = AsyncStream<Void>.makeStream()
        saving.beforePutBack = {
            entered.continuation.finish()
            for await _ in resume.stream {}
        }
        let store = saving
        let task = Task {
            defer { entered.continuation.finish() }
            return try await store.saveHeld(draft(id: "gone"), moduleId: WritingCollection.id, over: 42)
        }
        for await _ in entered.stream {}
        var other = deleting
        other.waitingToDelete = { resume.continuation.finish() }
        do {
            // With the line broken, the delete finishes instead of waiting.
            defer { resume.continuation.finish() }
            try await other.delete(id: "gone", moduleId: WritingCollection.id)
        }
        guard case .putBack = try await task.value else { return XCTFail("Expected put-back before delete") }
        let final = try await store.storedSecond(id: "gone")
        XCTAssertNil(final)
    }

    func testLibraryRefusedDeleteTakesBackItsNote() async throws {
        let store = try await claimedStore()
        do {
            try await store.delete(id: "abc", moduleId: WritingCollection.id)
            XCTFail("My Writing cannot delete Journal's row")
        } catch LampLibraryError.invalidPersonalContent {}
        try await store.database.phone.library.deleteEditableModuleWriting(moduleID: "journal", id: "abc")
        let result = try await store.saveHeld(draft(), moduleId: "journal", over: 42)
        guard case .putBack = result else { return XCTFail("\(result)") }
    }

    func testLibraryAbsentDeleteNotesDisplayedSecondWithoutLedger() async throws {
        let store = try await claimedStore()
        let module = WritingCollection.id
        try await store.delete(id: "gone", moduleId: module)
        let entry = try await store.database.phone.library.writingDeletion(id: "gone")
        XCTAssertNil(entry)
        let refused = try await store.saveHeld(draft(id: "gone"), moduleId: module, over: 42)
        XCTAssertEqual(refused, .notStored)
        // A copy opened since is another one.
        let later = try await store.saveHeld(
            draft(id: "gone"), moduleId: module, over: 42, openedAfter: store.database.personalWrites.deletions
        )
        guard case .putBack = later else { return XCTFail("\(later)") }
    }

    /// Its module has its ID again by then, and core has it as deleted
    /// elsewhere. Core hears of the deletion here only from what the phone noted.
    @MainActor func testADocumentSavedAfterADeletionOnlyThePhoneKnowsOfKeepsNoFiles() async throws {
        let store = try await claimedStore()
        let database = store.database, library = database.phone.library
        let line = WritingSaveLine(moduleId: "journal", writingID: "abc", store: store, since: database.personalWrites.count)
        var asked = 0
        line.putBack = { [weak line] _, _ in
            asked += 1
            _ = try? await line?.saveHeld(
                .init(writing: self.draft(), markdown: "Edited"), moduleId: "journal", over: 42,
                snapshot: 1, puttingBack: true, store: store
            )
            return .ended
        }
        try await deleteHere(.writing, in: store)
        _ = try await library.createEditableModule(kind: .devotional, name: "Journal", id: "journal")
        try await forgetWhoDeleted(store)

        for text in ["One", "Two"] {
            do {
                _ = try await WritingDocuments.save(
                    text, writingID: "abc", name: "outline.md", opened: text == "One" ? nil : .init(Data("One".utf8)),
                    store: store, beside: line, since: line.since
                )
                XCTFail("Not said")
            } catch { XCTAssertEqual(error.localizedDescription, line.access.stopped) }
            XCTAssertEqual(try database.readRoots.documentStore.documents(writingID: "abc").map(\.text), [text])
            let second = try await store.storedSecond(id: "abc")
            XCTAssertNil(second)
            let url = library.rootURL.appendingPathComponent("UserData.sqlite")
            let kept = try await DatabaseQueue(path: url.path).read {
                try Bool.fetchAll($0, sql: "SELECT saved_at IS NOT NULL OR NOT deleted_here FROM absent_writings")
            }
            XCTAssertEqual(kept, [false])
        }
        XCTAssertEqual(asked, 2)
        XCTAssertEqual(line.access.stopped?.hasPrefix("This writing was deleted"), true, line.access.stopped ?? "")
    }

    /// Every way of deleting it here, and its module made again after each.
    @MainActor func testAStaleEditorPutsNothingIntoAModuleMadeAgain() async throws {
        enum Way: CaseIterable { case module, writing, reset, undoneImport, moduleGoneElsewhere, writingGoneElsewhere }
        for way in Way.allCases {
            for puttingBack in [false, true] {
                let store = try await claimedStore(), name = "\(way), \(puttingBack)"
                let library = store.database.phone.library
                func open() -> WritingSaveLine { WritingSaveLine(moduleId: "journal", writingID: "abc", store: store) }
                let stale = open()
                switch way {
                case .module:
                    try await ModuleDeletion(type: .devotional, moduleID: "journal", name: "Journal")
                        .perform(in: store.database, removed: { _ in })
                case .writing: try await store.delete(id: "abc", moduleId: "journal")
                case .reset: try await store.reset(moduleId: "journal")
                case .undoneImport:
                    let adapter = try await store.importStore(newWritingsInto: "journal")
                    let held = try await library.heldWriting(id: "abc")
                    let gone = try await adapter.deleteImportedWriting(id: "abc", expecting: XCTUnwrap(held))
                    XCTAssertTrue(gone, name)
                case .moduleGoneElsewhere: try await deleteHere(.module, in: store)
                case .writingGoneElsewhere: try await deleteHere(.writing, in: store)
                }
                if try await library.editableModule(id: "journal") != nil {
                    try await library.deleteEditableModule(id: "journal", recordingRemoval: false)
                }
                _ = try await library.createEditableModule(kind: .devotional, name: "Journal", id: "journal")
                // Core's own answer is out of the way: these ask the phone's.
                try await forgetWhoDeleted(store)
                func save(_ line: WritingSaveLine) async throws -> ModuleDatabase.HeldWritingSave {
                    try await line.saveHeld(.init(writing: draft(), markdown: "Text of Edited"), moduleId: "journal", over: 42,
                                            snapshot: line.takeSnapshot(), puttingBack: puttingBack, store: store)
                }
                let result = try? await save(stale)
                XCTAssertTrue(result == nil || result == .notStored, "\(name): \(String(describing: result))")
                XCTAssertTrue(stale.access.isStopped, name)
                XCTAssertTrue(stale.access.message?.contains("Copy your text") == true, name)
                let second = try await store.storedSecond(id: "abc")
                XCTAssertNil(second, name)

                try await forgetWhoDeleted(store)
                guard case .putBack = try await save(open()) else { XCTFail("Opened since, \(name)"); continue }
            }
        }
    }

    /// As where another device deleted what has gone.
    private func forgetWhoDeleted(_ store: WritingStore) async throws {
        let path = store.database.phone.library.rootURL.appendingPathComponent("UserData.sqlite").path
        try await DatabaseQueue(path: path).write { try $0.execute(sql: "UPDATE absent_writings SET deleted_here = 0") }
    }

    /// Another device deletes the writing.
    private func loseWritingElsewhere(_ store: WritingStore) async throws {
        try await store.database.phone.library.deleteEditableModuleWriting(moduleID: "journal", id: "abc")
        try await forgetWhoDeleted(store)
    }

    /// Deleted once its row was read and before its view was there, it's the
    /// deleted copy the view has.
    @MainActor func testAWritingDeletedAsItOpensIsDeletedForItsEditor() async throws {
        let ways: [(String, @MainActor (WritingStore) async -> LinkedWriting?)] = [
            ("link", { await LinkedWriting.load(id: "abc", store: $0) }),
            ("pin", { await self.draft().writingPin(moduleID: "journal").loadWriting(store: $0) }),
            ("list", { store in
                var shown: LinkedWriting?
                await DevotionalPickerView.open(self.draft(), in: "journal", store: store, missing: {}, failed: { _ in }) { shown = $0 }
                return shown
            }),
        ]
        for (name, open) in ways {
            var store = try await claimedStore()
            let door = store.database.personalWrites
            store.afterRead = { door.deleted(writing: "abc") }
            let linked = await open(store)
            XCTAssertTrue(door.wasDeleted(writing: "abc", after: try XCTUnwrap(linked, name).openedAfter), name)
        }
    }

    /// Everything else deleted here leaves the writing as it was, to save
    /// and to put back.
    @MainActor func testOtherDeletionsHereRefuseNothing() async throws {
        let store = try await claimedStore(), door = store.database.personalWrites
        _ = try await store.saveNew(draft(id: "other"), moduleId: "journal")
        _ = try await store.database.phone.library.createEditableModule(kind: .devotional, name: "Second", id: "second")
        let line = WritingSaveLine(moduleId: "journal", writingID: "abc", store: store), since = door.count
        func save(over base: Int?) async throws -> ModuleDatabase.HeldWritingSave {
            try await line.saveHeld(.init(writing: draft(), markdown: "Text of Edited"), moduleId: "journal", over: base,
                                    snapshot: line.takeSnapshot(), store: store)
        }
        try await loseWritingElsewhere(store)
        try await store.delete(id: "other", moduleId: "journal")
        try await ModuleDeletion(type: .devotional, moduleID: "second", name: "Second").perform(in: store.database, removed: { _ in })
        guard case .putBack(let back) = try await save(over: 42) else { return XCTFail("Refused") }
        guard case .saved = try await save(over: back) else { return XCTFail("Refused") }
        XCTAssertEqual(door.deletions, 2)
        // What a wipe ends is told by this one.
        XCTAssertEqual(door.count, since)
    }

    /// Deleted here, then back from another device, it's that copy the editor
    /// has saved over. Deleted elsewhere after that, a save brings it back.
    @MainActor func testAWritingBackSinceItsDeletionHereCanBePutBack() async throws {
        let store = try await claimedStore(), library = store.database.phone.library
        let line = WritingSaveLine(moduleId: "journal", writingID: "abc", store: store)
        func save(over base: Int?) async throws -> ModuleDatabase.HeldWritingSave {
            try await line.saveHeld(.init(writing: draft(), markdown: "Text of Edited"), moduleId: "journal", over: base,
                                    snapshot: line.takeSnapshot(), store: store)
        }
        try await store.delete(id: "abc", moduleId: "journal")
        try await library.savePersonalDevotional(
            WritingStore.libraryWriting(draft("Held"), moduleId: "journal", moduleName: "Journal"), preserveLastModified: true)
        guard case .saved(let second) = try await save(over: 42) else { return XCTFail("Refused") }
        try await loseWritingElsewhere(store)
        guard case .putBack(let back) = try await save(over: second) else { return XCTFail("Refused") }
        // Deleted here once more, it stays deleted.
        try await store.delete(id: "abc", moduleId: "journal")
        let last = try await save(over: back)
        XCTAssertEqual(last, .notStored)
        XCTAssertTrue(line.access.isStopped)
    }

    /// The same for a view that only took the copy in.
    @MainActor func testACopyTakenInSinceADeletionHereCanBePutBack() async throws {
        let store = try await claimedStore(), library = store.database.phone.library
        let (hosted, line) = try await openHeld(store)
        defer { hosted.close() }
        try await store.delete(id: "abc", moduleId: "journal")
        var theirs = draft("Theirs")
        theirs.meta.lastModified = 100
        try await library.savePersonalDevotional(
            WritingStore.libraryWriting(theirs, moduleId: "journal", moduleName: "Journal"), preserveLastModified: true)
        NotificationCenter.default.post(name: .writingsDidChange, object: nil)
        try await hosted.eventually("their copy") { await hosted.pageText() == "Text of Theirs" }
        try await loseWritingElsewhere(store)
        try await startEditing(hosted, "Visual Edit")
        try await type(" Mine.", in: hosted, markdown: false)
        try await hosted.eventually("a save") { line.storedRevision != nil || line.access.isStopped }
        XCTAssertFalse(line.access.isStopped, line.access.message ?? "")
        let words = try await text(store)
        XCTAssertEqual(words, "Text of Theirs Mine.")
    }

    /// The page stays, for an edit to put back, but nothing goes back by
    /// itself: not as the notice comes, nor as the view closes.
    @MainActor func testAWritingDeletedElsewhereStaysGoneUntilItIsEdited() async throws {
        for mode in ["Read", "Visual Edit"] {
            var store = try await claimedStore()
            let missed = OSAllocatedUnfairLock(initialState: 0)
            store.afterRefreshRead = { read in if read == nil { missed.withLock { $0 += 1 } } }
            let (hosted, line) = try await openHeld(store)
            defer { hosted.close() }
            if mode != "Read" { try await startEditing(hosted, mode) }
            try await loseWritingElsewhere(store)
            NotificationCenter.default.post(name: .libraryModulesDidChange, object: nil,
                                            userInfo: [LibraryModulesChange.typesKey: Set([ModuleType.devotional])])
            try await hosted.eventually("the view to look, \(mode)") { missed.withLock { $0 } > 0 }
            // Another read, so the view has had its turn with that one.
            _ = await line.load(id: "abc", moduleId: "journal", store: store)
            let page = await hosted.pageText()
            XCTAssertEqual(page, "Text of Held", mode)
            XCTAssertFalse(line.access.isStopped, mode)
            hosted.close()
            try await hosted.eventually("the view to go, \(mode)") { line.putBack == nil }
            // Held until the page's last read, and any save it led to, is over.
            try await hosted.eventually("the last read, \(mode)") { !OpenFiles.writings.contains("abc") }
            await line.drained()
            let words = try await text(store)
            XCTAssertNil(words, mode)
        }
    }

    /// A save asks whether its writing was deleted, then stores it. A module
    /// deleted in between would leave the answer wrong.
    @MainActor func testAModulesDeletionWaitsForASaveUnderWay() async throws {
        var store = try await claimedStore()
        try await loseWritingElsewhere(store)
        let entered = AsyncStream<Void>.makeStream(), resume = AsyncStream<Void>.makeStream()
        store.beforePutBack = {
            entered.continuation.finish()
            for await _ in resume.stream {}
        }
        let events = OSAllocatedUnfairLock(initialState: [String]())
        let saving = Task { [store] in
            let result = try await store.saveHeld(draft(), moduleId: "journal", over: 42)
            events.withLock { $0.append("saved") }
            return result
        }
        for await _ in entered.stream {}
        let database = store.database
        let deleting = Task {
            try await ModuleDeletion.$afterFindingModule.withValue({ events.withLock { $0.append("deleting") } }) {
                try await ModuleDeletion(type: .devotional, moduleID: "journal", name: "Journal")
                    .perform(in: database, removed: { _ in })
            }
        }
        // Long enough to get there if nothing held it back.
        for _ in 0..<50 where events.withLock({ $0.isEmpty }) { try await Task.sleep(for: .milliseconds(20)) }
        resume.continuation.finish()
        guard case .putBack = try await saving.value else { return XCTFail("Not put back") }
        try await deleting.value
        XCTAssertEqual(events.withLock { $0 }, ["saved", "deleting"])
        let left = try await store.storedSecond(id: "abc")
        XCTAssertNil(left)
    }

    /// Telling core of a deletion must not make one.
    func testARefusedPutBackLeavesAWritingThatIsThere() async throws {
        let store = try await claimedStore()
        store.database.personalWrites.deleted(writing: "abc")
        let asked = try await store.putBack(
            draft("Held"), moduleId: "journal", over: 42, openedAfter: 0, since: store.database.personalWrites.count
        )
        XCTAssertEqual(asked, .notStored)
        let second = try await store.storedSecond(id: "abc")
        XCTAssertEqual(second, 42)
    }

    /// The library knows which module it was in, and takes the deletion only
    /// as one from there.
    func testCoreIsToldOfADeletionFromTheWritingsOwnModule() async throws {
        let store = try await claimedStore()
        let library = store.database.phone.library
        var ledger = LampPersonalDeletionLedger()
        ledger.recordDeletion(.devotional, "abc", at: 1_000_000)
        try await library.mergePersonalDeletionLedger(ledger)
        try await library.applyPersonalDeletionLedger()
        func absent() async throws -> [String] {
            try await DatabaseQueue(path: library.rootURL.appendingPathComponent("UserData.sqlite").path).read {
                try String.fetchAll($0, sql: "SELECT module_id || ' ' || deleted_here FROM absent_writings")
            }
        }
        let before = try await absent()
        XCTAssertEqual(before, ["journal 0"])
        store.database.personalWrites.deleted(writing: "abc")
        let asked = try await store.putBack(
            draft("Held"), moduleId: "journal", over: 42, openedAfter: 0, since: store.database.personalWrites.count
        )
        XCTAssertEqual(asked, .notStored)
        let after = try await absent()
        XCTAssertEqual(after, ["journal 1"])
    }

    // MARK: The writing's own view, on a store of its own

    @MainActor private func openHeld(
        _ store: WritingStore, unstored: WritingSaveLine.Unstored? = nil, in shown: HeldHost.Shown? = nil,
        with navigator: AppNavigator? = nil
    ) async throws -> (Hosted, WritingSaveLine) {
        let entry = try await store.writing(id: "abc", in: "journal")
        let held = try XCTUnwrap(entry?.toDevotional())
        let line = WritingSaveLine(moduleId: "journal", writingID: "abc", store: store, since: store.database.personalWrites.count)
        let view = HeldHost(shown: shown ?? .init(), held: held, store: store, line: line).environment(unstored ?? .init())
        let hosted = navigator.map { Hosted(view.navigates(with: $0)) } ?? Hosted(view)
        try await hosted.eventually("the page") { await hosted.pageText() == "Text of Held" }
        return (hosted, line)
    }

    /// The view, in whatever phase the test says the app is, and taken away
    /// at once, with no transition, as `isOpen` goes false.
    private struct HeldHost: View {
        @MainActor final class Shown: ObservableObject {
            @Published var isOpen = true
            @Published var phase = ScenePhase.active
        }
        @ObservedObject var shown: Shown
        let held: Devotional, store: WritingStore, line: WritingSaveLine
        var body: some View {
            NavigationStack {
                if shown.isOpen {
                    DevotionalView(devotional: held, moduleId: "journal", store: store, line: line, since: line.since)
                        .environment(\.scenePhase, shown.phase)
                }
            }
        }
    }

    private func text(_ store: WritingStore, _ id: String = "abc") async throws -> String? {
        try await store.database.phone.library.heldWriting(id: id)?.content
    }

    /// The writing `openHeld` opens, in the library or the tables before it,
    /// with a `comment` its page can't show.
    @concurrent private func heldStore(comment: String = "") async throws -> WritingStore {
        let text = "Text of Held\(comment)"
        let store = try await claimedStore()
        var writing = draft("Held")
        writing.markdownContent = text
        _ = try await store.database.phone.library.savePersonalDevotional(
            WritingStore.libraryWriting(writing, moduleId: "journal", moduleName: "Journal"), preserveLastModified: true)
        return store
    }

    /// Every writing stored, as its text: a copy kept beside one is another.
    private func texts(_ store: WritingStore) async throws -> [String] {
        try await store.all(moduleId: "journal").map(\.contentJson)
    }

    /// Stops the page's timers, so that it reports nothing by itself,
    /// however long the test takes.
    @MainActor private func stopReports(_ hosted: Hosted) async throws {
        _ = try await XCTUnwrap(hosted.find(WKWebView.self)).evaluateJavaScript("window.setTimeout = () => 1; true")
    }

    /// Returns once the view has heard of `phase`, and had the answer to
    /// what it asked the page then.
    @MainActor private func enter(_ phase: ScenePhase, _ shown: HeldHost.Shown, _ hosted: Hosted, _ line: WritingSaveLine) async {
        shown.phase = phase
        for _ in 0..<3 { _ = await hosted.pageText() }
        await line.drained()
    }

    @MainActor private func nextSave() -> XCTestExpectation {
        let saved = expectation(forNotification: .writingPageSaved, object: nil) { ($0.object as? LampPinnedItem.ID)?.key == LampExactID("abc") }
        saved.assertForOverFulfill = false
        return saved
    }

    /// The view is taken away while the page holds words it hasn't reported,
    /// words it has that aren't saved, or both. All of them are stored, and
    /// nothing read from the page as it goes is stored over them.
    @MainActor func testAWritingTakenAwayKeepsEveryWord() async throws {
        DevotionalView.autosaveIsHeld = true
        defer { DevotionalView.autosaveIsHeld = false }
        for mode in ["Visual Edit", "Markdown Edit"] {
            for (reported, unreported) in [(" Typed.", ""), ("", " Last."), (" Typed.", " Last.")] {
                let name = "\(mode),\(reported),\(unreported)", markdown = mode == "Markdown Edit"
                let store = try await heldStore(), shown = HeldHost.Shown()
                let (hosted, line) = try await openHeld(store, in: shown)
                defer { hosted.close() }
                try await startEditing(hosted, mode)
                try await stopReports(hosted)
                if !reported.isEmpty {
                    try await type(reported, in: hosted, markdown: markdown)
                    let bridge = try XCTUnwrap(hosted.find(WKWebView.self)?.navigationDelegate as? TipTapEditorCoordinator)
                    let page = await hosted.pageText()
                    bridge.onContentChanged?(try XCTUnwrap(page))
                }
                if !unreported.isEmpty { try await type(unreported, in: hosted, markdown: markdown) }
                let before = try await texts(store)
                XCTAssertEqual(before, ["Text of Held"], name)
                shown.isOpen = false
                try await hosted.eventually("the last read, \(name)") { !OpenFiles.writings.contains("abc") }
                await line.drained()
                let after = try await texts(store)
                XCTAssertEqual(after, ["Text of Held\(reported)\(unreported)"], name)
            }
        }
    }

    /// Words the page hasn't reported as the app reaches the background are
    /// saved then, before it can be suspended.
    @MainActor func testTheBackgroundSavesWhatThePageStillHeld() async throws {
        // Seconds later an autosave would save them too, which a suspended
        // app never reaches.
        DevotionalView.autosaveIsHeld = true
        defer { DevotionalView.autosaveIsHeld = false }
        for (mode, phases) in [("Visual Edit", [ScenePhase.background]), ("Markdown Edit", [.background]),
                               ("Visual Edit", [.inactive, .background])] {
            let name = "\(mode), \(phases)"
            let store = try await heldStore(), shown = HeldHost.Shown()
            let (hosted, line) = try await openHeld(store, in: shown)
            defer { hosted.close() }
            try await startEditing(hosted, mode)
            try await stopReports(hosted)
            try await type(" Last.", in: hosted, markdown: mode == "Markdown Edit")
            let before = try await texts(store)
            XCTAssertEqual(before, ["Text of Held"], name)
            let saved = nextSave()
            for phase in phases { await enter(phase, shown, hosted, line) }
            await fulfillment(of: [saved], timeout: 20)
            let after = try await texts(store)
            XCTAssertEqual(after, ["Text of Held Last."], name)
        }
    }

    /// The page writes a writing its own way, without its comment. The app's
    /// going to the background doesn't save that where nothing was typed, or
    /// where what was typed was taken back.
    @MainActor func testTheBackgroundSavesNothingWhereNothingWasTyped() async throws {
        let comment = "\n\n<!-- keep this source -->"
        for mode in ["Visual Edit", "Markdown Edit"] {
            let name = "\(mode)", markdown = mode == "Markdown Edit"
            let store = try await heldStore(comment: comment), shown = HeldHost.Shown()
            let (hosted, line) = try await openHeld(store, in: shown)
            defer { hosted.close() }
            var saves = 0
            let observer = NotificationCenter.default.addObserver(forName: .writingPageSaved, object: nil, queue: nil) { _ in
                MainActor.assumeIsolated { saves += 1 }
            }
            defer { NotificationCenter.default.removeObserver(observer) }
            try await startEditing(hosted, mode)
            try await stopReports(hosted)
            for takenBack in [false, true] {
                if takenBack {
                    try await type("q", in: hosted, markdown: markdown)
                    try await type("q", insert: false, in: hosted, markdown: markdown)
                }
                for phase in [ScenePhase.background, .active] { await enter(phase, shown, hosted, line) }
                let stored = try await texts(store)
                XCTAssertEqual(stored, ["Text of Held\(comment)"], name)
            }
            // Saves take turns, so one made for either comes before this one.
            let saved = nextSave()
            try await type(" Typed.", in: hosted, markdown: markdown)
            shown.phase = .background
            await fulfillment(of: [saved], timeout: 20)
            XCTAssertEqual(saves, 1, name)
        }
    }

    /// Words that can't be saved, their writing deleted here, are left on
    /// screen as the app goes to the background and returns. Nothing tries to
    /// write them or says anything, and they're still kept as the view closes.
    @MainActor func testTheBackgroundLeavesWordsThatCannotBeSaved() async throws {
        for mode in ["Visual Edit", "Markdown Edit"] {
            var store = try await claimedStore()
            let writes = OSAllocatedUnfairLock(initialState: 0), unstored = WritingSaveLine.Unstored(), shown = HeldHost.Shown()
            store.beforeWrite = { writes.withLock { $0 += 1 } }
            let (hosted, line) = try await openHeld(store, unstored: unstored, in: shown)
            defer { hosted.close() }
            try await startEditing(hosted, mode)
            try await deleteHere(.writing, in: store)
            try await type(" Later.", in: hosted, markdown: mode == "Markdown Edit")
            try await hosted.eventually("the editor to stop, \(mode)") { line.access.isStopped }
            try await hosted.eventually("reading, \(mode)") { await hosted.pageTakesTyping() == false }
            await line.drained()
            let tried = writes.withLock { $0 }
            for phase in [ScenePhase.inactive, .background, .inactive, .active] {
                await enter(phase, shown, hosted, line)
                let page = await hosted.pageText()
                XCTAssertEqual(page, "Text of Held Later.", "\(mode), \(phase)")
                XCTAssertNil(hosted.alert, "\(mode), \(phase)")
                XCTAssertEqual(unstored.edits, [], "\(mode), \(phase)")
                XCTAssertEqual(writes.withLock { $0 }, tried, "\(mode), \(phase)")
            }
            XCTAssertTrue(line.access.isStopped, mode)
            let stored = try await store.database.phone.library.personalDevotionals()
            XCTAssertTrue(stored.isEmpty, mode)
            shown.isOpen = false
            try await hosted.eventually("the words kept, \(mode)") { unstored.edits.map(\.markdown) == ["Text of Held Later."] }
        }
    }

    /// Reading is chosen and the view closed while the page is too busy to
    /// report what was typed. Where it can't be stored, it's kept to be copied.
    @MainActor func testLeavingEditingAndClosingAtOnceLosesNothing() async throws {
        for mode in ["Markdown Edit", "Visual Edit"] {
            for deleted in [false, true] {
                let name = "\(mode), \(deleted)", store = try await claimedStore()
                let unstored = WritingSaveLine.Unstored()
                let (hosted, line) = try await openHeld(store, unstored: unstored)
                defer { hosted.close() }
                try await startEditing(hosted, mode)
                let read = try await hosted.modeChoice("Read")
                if deleted { try await store.database.phone.library.deleteEditableModule(id: "journal", recordingRemoval: false) }
                try await type(" Later.", in: hosted, markdown: mode == "Markdown Edit")
                hosted.find(WKWebView.self)?.evaluateJavaScript(
                    "(() => { const end = Date.now() + 1500; while (Date.now() < end) {} })()", completionHandler: nil)
                read.performWithSender(nil, target: nil)
                try await Task.sleep(for: .milliseconds(150))
                hosted.close()
                if deleted {
                    try await hosted.eventually("the words kept, \(name)") {
                        unstored.edits.map(\.markdown) == ["Text of Held Later."]
                    }
                } else {
                    try await hosted.eventually("the save, \(name)") { try await self.text(store) == "Text of Held Later." }
                }
                await line.drained()
            }
        }
    }

    /// The page reports by itself while the last read waits for a save
    /// ahead of it, and then has nothing new to say.
    @MainActor func testAReportThatComesAsTheViewHasClosedIsSaved() async throws {
        let store = try await claimedStore()
        let (hosted, line) = try await openHeld(store)
        defer { hosted.close() }
        try await startEditing(hosted, "Visual Edit")
        let bridge = try XCTUnwrap(hosted.find(WKWebView.self)?.navigationDelegate as? TipTapEditorCoordinator)
        try await hosted.typeOnPage(9, reported: false)
        let typed = await hosted.pageText()
        let (gate, open) = AsyncStream<Void>.makeStream()
        line.enqueue {
            for await _ in gate {}
            return .ended
        }
        hosted.close()
        try await hosted.eventually("the view to go") { line.putBack == nil }
        bridge.onContentChanged?(try XCTUnwrap(typed))
        open.finish()
        try await hosted.eventually("the save") { try await self.text(store) == typed }
        await line.drained()
    }

    /// Nothing is said of one that only waits its turn.
    @MainActor func testASaveThatFailedIsSaidUntilOneWorks() async throws {
        let store = try await claimedStore()
        let notSaved = "Your last changes aren’t saved yet."
        let queue = try DatabaseQueue(path: store.database.phone.library.rootURL.appendingPathComponent("UserData.sqlite").path)
        func refuse(_ refused: Bool) async throws {
            try await queue.write { db in
                for change in ["INSERT", "UPDATE"] {
                    try db.execute(sql: refused
                        ? "CREATE TRIGGER refuse_\(change) BEFORE \(change) ON personal_devotionals BEGIN SELECT RAISE(ABORT, 'full'); END"
                        : "DROP TRIGGER refuse_\(change)")
                }
            }
        }
        let (hosted, line) = try await openHeld(store)
        defer { hosted.close() }
        try await startEditing(hosted, "Visual Edit")
        let (gate, open) = AsyncStream<Void>.makeStream()
        line.enqueue {
            for await _ in gate {}
            return .ended
        }
        try await type(" Later.", in: hosted, markdown: false)
        // SwiftUI says nothing until it's first read.
        _ = hosted.spoken
        // Longer than the pause before a save, which then waits in line.
        try await Task.sleep(for: .seconds(5))
        XCTAssertTrue(line.isBusy)
        XCTAssertFalse(hosted.says(notSaved), "Only waiting")
        try await refuse(true)
        open.finish()
        try await hosted.eventually("the failure") { hosted.says(notSaved) }
        let typing = await hosted.pageTakesTyping()
        XCTAssertEqual(typing, true)
        try await Task.sleep(for: .milliseconds(500))
        keepShot("writing-not-saved", of: hosted)
        // Failing again, it's still said.
        try await hosted.tap("Try Again")
        await line.drained()
        try await Task.sleep(for: .milliseconds(200))
        XCTAssertTrue(hosted.says(notSaved))
        let before = try await text(store)
        XCTAssertEqual(before, "Text of Held")
        try await refuse(false)
        try await hosted.tap("Try Again")
        try await hosted.eventually("the save") { try await self.text(store) == "Text of Held Later." }
        try await hosted.eventually("nothing said") { !hosted.says(notSaved) }
        // The next edit waits its turn again.
        try await type(" More.", in: hosted, markdown: false)
        try await Task.sleep(for: .seconds(1))
        XCTAssertFalse(hosted.says(notSaved))
    }

    /// However it was deleted here, words typed since stay on screen.
    @MainActor func testWordsWhoseWritingWasDeletedHereStayOnScreen() async throws {
        for way in DeletedHere.allCases {
            var store = try await claimedStore()
            let library = store.database.phone.library
            if way == .duringRecovery {
                store.beforePutBack = { _ = try? await library.deleteEditableModuleWriting(moduleID: "journal", id: "abc") }
            }
            let shown = HeldHost.Shown()
            let (hosted, line) = try await openHeld(store, in: shown)
            defer { hosted.close() }
            var notices: [String] = []
            let heard = NotificationCenter.default.addObserver(forName: .writingPutBack, object: nil, queue: nil) { note in
                MainActor.assumeIsolated { notices.append((note.userInfo?["notice"] as? LampToast)?.message ?? "") }
            }
            defer { NotificationCenter.default.removeObserver(heard) }
            try await startEditing(hosted, "Visual Edit")
            try await deleteHere(way, in: store)
            try await type(" Later.", in: hosted, markdown: false)
            // Saves at once. The first waits for the autosave.
            if way != .module { shown.phase = .background }
            try await hosted.eventually("the editor to stop, \(way)") { line.access.isStopped }
            XCTAssertTrue(line.access.message?.hasPrefix(way.said) == true, "\(way)")
            try await hosted.eventually("reading, \(way)") { await hosted.pageTakesTyping() == false }
            let page = await hosted.pageText()
            XCTAssertEqual(page, "Text of Held Later.", "\(way)")
            XCTAssertEqual(notices, [], "\(way)")
            let mine = try await library.personalDevotionals()
            XCTAssertTrue(mine.isEmpty, "\(way)")
        }
    }

    /// The edits met a newer version and were kept beside it. The read of
    /// that version ends after a still newer one is shown.
    @MainActor func testARefreshThatEndsLateLeavesANewerVersionShown() async throws {
        var store = try await claimedStore()
        let url = store.database.phone.library.rootURL.appendingPathComponent("UserData.sqlite")
        func arrive(_ text: String, _ second: Int) async throws {
            try await DatabaseQueue(path: url.path).write {
                try $0.execute(sql: "UPDATE personal_devotionals SET content = ?, content_json = NULL, last_modified = ? WHERE id = 'abc'",
                               arguments: [text, second])
            }
        }
        let holding = OSAllocatedUnfairLock(initialState: true), held = OSAllocatedUnfairLock(initialState: 0)
        store.afterRefreshRead = { read in
            guard read?.markdownContent == "Second." else { return }
            held.withLock { $0 += 1 }
            while holding.withLock({ $0 }) { try? await Task.sleep(for: .milliseconds(20)) }
        }
        let (hosted, line) = try await openHeld(store)
        defer { hosted.close() }
        try await startEditing(hosted, "Visual Edit")
        try await type(" Later.", in: hosted, markdown: false)
        try await arrive("Second.", 100)
        try await hosted.eventually("the edits kept") { line.keptCopy != nil && held.withLock { $0 } > 0 && !line.isBusy }
        try await Task.sleep(for: .milliseconds(500))
        try await arrive("Third.", 200)
        NotificationCenter.default.post(name: .writingsDidChange, object: nil)
        try await hosted.eventually("the newest") { await hosted.pageText() == "Third." }
        holding.withLock { $0 = false }
        try await Task.sleep(for: .seconds(1))
        let page = await hosted.pageText()
        XCTAssertEqual(page, "Third.")
    }

    func testOnlyTheDetailsChangedInTheirSheetAreWritten() throws {
        var before = DevotionalMeta(id: "abc", title: "Old", date: "2026-01-02", tags: ["a"], category: "Study")
        let shown = WritingDetails(before)
        before.lastModified = 42
        // Another device's, taken in under the sheet.
        var newer = DevotionalMeta(id: "abc", title: "Newer", subtitle: "Theirs", author: "Them", date: "2026-03-04",
                                   tags: ["b", "c"], category: "Prayer", lastModified: 100)
        newer.series = .init(id: nil, name: "Psalms", order: 2)
        func written(_ change: (inout WritingDetails) -> Void) -> DevotionalMeta {
            var details = shown, meta = newer
            change(&details)
            details.write(to: &meta, over: shown)
            return meta
        }
        func expected(_ change: (inout DevotionalMeta) -> Void) -> DevotionalMeta {
            var meta = newer
            change(&meta)
            return meta
        }
        XCTAssertEqual(written { _ in }, newer)
        XCTAssertEqual(written { $0.title = "Mine" }, expected { $0.title = "Mine" })
        XCTAssertEqual(written { $0.subtitle = "Mine" }, expected { $0.subtitle = "Mine" })
        XCTAssertEqual(written { $0.author = "Me" }, expected { $0.author = "Me" })
        XCTAssertEqual(written { $0.date = $0.date?.addingTimeInterval(86_400) }, expected { $0.date = "2026-01-03" })
        XCTAssertEqual(written { $0.category = "Sermon notes" }.categoryName, "Sermon notes")
        XCTAssertEqual(written { $0.tags = "d, e" }, expected { $0.tags = ["d", "e"] })
        XCTAssertEqual(written { $0.tags = "" }, expected { $0.tags = nil })
    }

    @MainActor private final class Detailed: ObservableObject {
        @Published var writing: Devotional
        var saves = 0
        init(_ writing: Devotional) { self.writing = writing }
    }
    private struct DetailsHost: View {
        @ObservedObject var held: Detailed
        var body: some View { MetadataEditorSheet(devotional: $held.writing) { held.saves += 1 } }
    }

    @MainActor func testTheDetailsSheetKeepsWhatCameInUnderIt() async throws {
        for typed in [false, true] {
            let held = Detailed(draft("Old")), hosted = Hosted(DetailsHost(held: held))
            defer { hosted.close() }
            try await hosted.eventually("the title") { hosted.find(UITextField.self)?.text == "Old" }
            if typed {
                let field = try XCTUnwrap(hosted.find(UITextField.self))
                field.text = "Mine"
                field.sendActions(for: .editingChanged)
            }
            held.writing.meta.subtitle = "Theirs"
            held.writing.meta.lastModified = 100
            try await Task.sleep(for: .milliseconds(200))
            try await hosted.press("Save")
            XCTAssertEqual(held.writing.meta.title, typed ? "Mine" : "Old")
            XCTAssertEqual(held.writing.meta.subtitle, "Theirs")
            XCTAssertEqual(held.saves, typed ? 1 : 0)
        }
    }

    /// The date shown is the date saved, today's too.
    @MainActor func testAnUndatedWritingShowsNoDateUntilOneIsAdded() async throws {
        for adding in [false, true] {
            let held = Detailed(draft("Old")), hosted = Hosted(DetailsHost(held: held))
            defer { hosted.close() }
            held.writing.meta.date = nil
            try await hosted.eventually("the title") { hosted.find(UITextField.self)?.text == "Old" }
            XCTAssertNil(hosted.find(UIDatePicker.self))
            if adding {
                try await hosted.eventually("Add Date") {
                    hosted.spoken.first { $0.accessibilityLabel == "Add Date" && !($0 is UIView) }?.accessibilityActivate() == true
                }
                try await hosted.eventually("the date") { hosted.find(UIDatePicker.self) != nil }
            }
            try await hosted.press("Save")
            let today = ISO8601DateFormatter()
            today.formatOptions = [.withFullDate]
            today.timeZone = .current
            XCTAssertEqual(held.writing.meta.date, adding ? today.string(from: Date()) : nil)
            XCTAssertEqual(held.saves, adding ? 1 : 0)
        }
    }

    /// The page is loading again as Add is pressed.
    @MainActor func testAFootnoteThePageCannotTakeStaysInItsSheet() async throws {
        let store = try await claimedStore()
        let (hosted, line) = try await openHeld(store)
        defer { hosted.close() }
        try await startEditing(hosted, "Visual Edit")
        let web = try XCTUnwrap(hosted.find(WKWebView.self))
        let bridge = try XCTUnwrap(web.navigationDelegate as? TipTapEditorCoordinator)
        _ = try await web.evaluateJavaScript(
            "window.webkit.messageHandlers.tiptapBridge.postMessage({ type: 'focusChanged', focused: true }); true")
        try await hosted.modeChoice("Footnote…").performWithSender(nil, target: nil)
        func sheet() -> UIView? { hosted.window.rootViewController?.presentedViewController?.view }
        try await hosted.eventually("the sheet") { sheet().flatMap { hosted.find(UITextView.self, in: $0) } != nil }
        let field = try XCTUnwrap(sheet().flatMap { hosted.find(UITextView.self, in: $0) })
        field.insertText("Kept words.")
        bridge.webView(web, didStartProvisionalNavigation: nil)
        try await hosted.press("Add", in: sheet())
        try await hosted.eventually("what happened") { hosted.alert?.title == "Not Added" }
        try await hosted.choose("OK")
        XCTAssertEqual(field.text, "Kept words.")
        web.reload()
        try await hosted.eventually("the page again") { await bridge.answers() }
        try await hosted.press("Add", in: sheet())
        try await hosted.eventually("the sheet to close") { sheet() == nil }
        try await hosted.eventually("the save") { try await self.text(store)?.contains("Kept words.") == true }
        let page = await hosted.pageText() ?? ""
        XCTAssertEqual(page.components(separatedBy: "Kept words.").count, 2, page)
        await line.drained()
    }

    @MainActor func testThePageSaysWhetherItTookWhatWasInserted() async throws {
        let (web, bridge) = try await editor()
        defer { web.configuration.userContentController.removeScriptMessageHandler(forName: "tiptapBridge") }
        bridge.setMode("edit")
        bridge.load("Mercy came.")
        func placed() async -> [Bool] {
            func one(_ insert: (@escaping (Bool) -> Void) -> Void) async -> Bool {
                await withCheckedContinuation { continuation in insert { continuation.resume(returning: $0) } }
            }
            return [
                await one { bridge.insertFootnote("Note.", avoiding: [], placed: $0) },
                await one { bridge.insertScriptureQuote(citation: "John 1:1", quotation: "In the beginning", placed: $0) },
                await one { bridge.insertImage(mediaId: "pic", caption: "", picture: nil, placed: $0) },
                await one { bridge.insertAudioBlock(mediaId: "rec", caption: "Audio", placed: $0) },
            ]
        }
        let taken = await placed()
        XCTAssertEqual(taken, [true, true, true, true])
        let text = try await web.evaluateJavaScript("window.editorAPI.getContent()") as? String ?? ""
        for words in ["Note.", "In the beginning", "pic", "rec"] { XCTAssertTrue(text.contains(words), text) }
        _ = try await web.evaluateJavaScript("window.kept = window.editorAPI; window.editorAPI = undefined; true")
        let failed = await placed()
        XCTAssertEqual(failed, [false, false, false, false])
        _ = try await web.evaluateJavaScript("window.editorAPI = window.kept; true")
        bridge.webView(web, didStartProvisionalNavigation: nil)
        let loading = await placed()
        XCTAssertEqual(loading, [false, false, false, false])
    }

    @MainActor func testAPictureThePageDidNotTakeIsNotListed() async throws {
        enum Case: CaseIterable { case taken, loading, lost, unsaved, wiped }
        for step in Case.allCases {
            let store = try await claimedStore()
            let (web, bridge) = try await editor()
            defer { web.configuration.userContentController.removeScriptMessageHandler(forName: "tiptapBridge") }
            bridge.setMode("edit")
            bridge.load("Mercy came.")
            let line = WritingSaveLine(moduleId: "journal", writingID: "abc", store: store)
            var media: [DevotionalMediaReference]?, saves = 0, finished: [WritingSaveLine.Inserted] = []
            func startLoading() { bridge.webView(web, didStartProvisionalNavigation: nil) }
            if step == .loading { startLoading() }
            if step == .wiped {
                try await store.database.personalWrites.close()
                store.database.personalWrites.commit()
            }
            line.insertMedia(
                store: store, page: { bridge }, listed: Binding(get: { media }, set: { media = $0 }),
                save: { id, _ in
                    saves += 1
                    if step == .lost { startLoading() }
                    if step == .unsaved { throw CocoaError(.fileWriteOutOfSpace) }
                    return DevotionalMediaReference(id: id, type: .image, filename: "\(id).jpg", mimeType: "image/jpeg")
                },
                place: { page, ref, placed in page.insertImage(mediaId: ref.id, caption: "", picture: nil, placed: placed) },
                finished: { finished.append($0) }
            )
            let deadline = Date().addingTimeInterval(20)
            while finished.isEmpty, Date() < deadline { try await Task.sleep(for: .milliseconds(20)) }
            await line.drained()
            XCTAssertEqual(finished, [step == .taken || step == .wiped ? .placed : .refused], "\(step)")
            XCTAssertEqual(media?.count ?? 0, step == .taken ? 1 : 0, "\(step)")
            XCTAssertEqual(saves, step == .loading || step == .wiped ? 0 : 1, "\(step)")
        }
    }

    /// A page too busy to answer, before the picture is sent to it and
    /// after. What waits behind doesn't wait for the page.
    @MainActor func testAStuckPageHoldsUpNeitherASaveNorAWipe() async throws {
        let (web, bridge) = try await editor()
        defer { web.configuration.userContentController.removeScriptMessageHandler(forName: "tiptapBridge") }
        bridge.setMode("edit")
        for sent in [false, true] {
            for wiping in [false, true] {
                let name = "sent \(sent), wiping \(wiping)", store = try await claimedStore()
                bridge.load("Mercy came.")
                let there = await bridge.answers(within: 10)
                XCTAssertTrue(there)
                let line = WritingSaveLine(moduleId: "journal", writingID: "abc", store: store)
                let door = store.database.personalWrites
                var stuck: StuckPage?
                defer { stuck?.letGo() }
                func stick() { stuck = StuckPage(web, upTo: .seconds(10)) }
                var media: [DevotionalMediaReference]?, saves = 0, finished: [WritingSaveLine.Inserted] = [], through = false
                if !sent { stick() }
                line.insertMedia(
                    store: store, within: 0.5, page: { bridge }, listed: Binding(get: { media }, set: { media = $0 }),
                    save: { id, _ in
                        saves += 1
                        stick()
                        return DevotionalMediaReference(id: id, type: .image, filename: "\(id).jpg", mimeType: "image/jpeg")
                    },
                    place: { page, ref, placed in page.insertImage(mediaId: ref.id, caption: "", picture: nil, placed: placed) },
                    finished: { finished.append($0) }
                )
                if wiping { try await door.close() } else { await line.run { through = true; return .ended } }
                let free = await bridge.answers(within: 0.2)
                XCTAssertFalse(free, "The page was free by then, \(name)")
                XCTAssertEqual(through, !wiping, name)
                XCTAssertEqual(finished, [sent ? .unknown : .refused], name)
                XCTAssertEqual(saves, sent ? 1 : 0, name)
                XCTAssertEqual(media?.count ?? 0, sent ? 1 : 0, name)
                if wiping { door.reopen() }
                XCTAssertEqual(stuck?.isHeld, true, name)
                stuck?.letGo()
                // Placed after all, which nobody hears of a second time.
                let deadline = Date().addingTimeInterval(20)
                while await !bridge.answers(within: 1), Date() < deadline {}
                let text = try await web.evaluateJavaScript("window.editorAPI.getContent()") as? String
                XCTAssertEqual(text?.contains("jpg") == true || text?.contains("![") == true, sent, text ?? "")
                XCTAssertEqual(finished.count, 1, name)
            }
        }
    }

    func testWhatIsSaidOfAnInsertDependsOnWhatIsKnown() {
        typealias Inserted = WritingSaveLine.Inserted
        XCTAssertNil(Inserted.placed.notice())
        XCTAssertNil(Inserted.refused.notice(sheetIsUp: true), "Its sheet says so")
        XCTAssertEqual(Inserted.refused.notice()?.title, "Not Added")
        for up in [false, true] {
            let notice = Inserted.unknown.notice(sheetIsUp: up)
            XCTAssertEqual(notice?.title, "Check Your Writing")
            XCTAssertEqual(notice?.message?.contains("may still appear"), true)
        }
    }

    /// Its sheet swiped away before the page answers.
    @MainActor func testAFootnoteRefusedOnceItsSheetHasGoneIsSaid() async throws {
        let store = try await claimedStore()
        let (hosted, _) = try await openHeld(store)
        defer { hosted.close() }
        // Nothing is said on screen until it has been read once.
        _ = hosted.spoken
        try await startEditing(hosted, "Visual Edit")
        let web = try XCTUnwrap(hosted.find(WKWebView.self))
        let bridge = try XCTUnwrap(web.navigationDelegate as? TipTapEditorCoordinator)
        _ = try await web.evaluateJavaScript(
            "window.webkit.messageHandlers.tiptapBridge.postMessage({ type: 'focusChanged', focused: true }); true")
        try await hosted.modeChoice("Footnote…").performWithSender(nil, target: nil)
        func sheet() -> UIViewController? { hosted.window.rootViewController?.presentedViewController }
        try await hosted.eventually("the sheet") { sheet().flatMap { hosted.find(UITextView.self, in: $0.view) } != nil }
        try XCTUnwrap(sheet().flatMap { hosted.find(UITextView.self, in: $0.view) }).insertText("Lost words.")
        let stuck = StuckPage(web, upTo: .seconds(20))
        defer { stuck.letGo() }
        try await hosted.eventually("the page stuck") { stuck.isHeld }
        try await hosted.press("Add", in: sheet()?.view)
        try await hosted.press("Cancel", in: sheet()?.view)
        try await hosted.eventually("the sheet gone") { sheet() == nil }
        XCTAssertFalse(hosted.says("Not Added"))
        XCTAssertTrue(stuck.isHeld)
        bridge.webView(web, didStartProvisionalNavigation: nil)
        stuck.letGo()
        try await hosted.eventually("what happened") { hosted.says("Not Added") }
    }

    /// The writing with its page loading, which takes nothing, and `choice`
    /// chosen from what can be added.
    @MainActor private func adding(
        _ choice: String, to store: WritingStore, in navigator: AppNavigator? = nil, shown: HeldHost.Shown? = nil
    ) async throws -> (Hosted, WritingSaveLine, WKWebView) {
        let (hosted, line) = try await openHeld(store, in: shown, with: navigator)
        try await startEditing(hosted, "Visual Edit")
        let web = try XCTUnwrap(hosted.find(WKWebView.self))
        _ = try await web.evaluateJavaScript(
            "window.webkit.messageHandlers.tiptapBridge.postMessage({ type: 'focusChanged', focused: true }); true")
        try await hosted.modeChoice(choice).performWithSender(nil, target: nil)
        try await hosted.eventually("the sheet") { hosted.window.rootViewController?.presentedViewController != nil }
        try XCTUnwrap(web.navigationDelegate as? TipTapEditorCoordinator).webView(web, didStartProvisionalNavigation: nil)
        return (hosted, line, web)
    }

    @MainActor private func loadAgain(_ web: WKWebView, _ hosted: Hosted) async throws {
        web.reload()
        let bridge = try XCTUnwrap(web.navigationDelegate as? TipTapEditorCoordinator)
        try await hosted.eventually("the page again") { await bridge.answers() }
    }

    @MainActor func testAPictureRefusedInItsSheetCanBeAddedAgain() async throws {
        let store = try await claimedStore()
        let (hosted, line, web) = try await adding("Add Image", to: store)
        defer { hosted.close() }
        func sheet() -> UIViewController? { hosted.window.rootViewController?.presentedViewController }
        try await hosted.eventually("the choices") { hosted.says("Import from Files") }
        try XCTUnwrap(hosted.shown(ImagePickerSheet.self, in: sheet()))
            .onImageSelected(UIGraphicsImageRenderer(size: .init(width: 2, height: 2)).image { _ in })
        try await hosted.eventually("what happened") { hosted.says("The writing couldn’t take the picture") }
        try await loadAgain(web, hosted)
        try await hosted.tap("Add the Chosen Picture")
        try await hosted.eventually("the sheet to close") { sheet() == nil }
        try await hosted.eventually("the save") { try await self.text(store)?.contains("](media/") == true }
        await line.drained()
    }

    private func recording() throws -> URL {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: folder) }
        let source = folder.appendingPathComponent("source.wav")
        let format = try XCTUnwrap(AVAudioFormat(standardFormatWithSampleRate: 8000, channels: 1))
        let buffer = try XCTUnwrap(AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 800))
        buffer.frameLength = 800
        buffer.floatChannelData?[0].update(repeating: 0, count: 800)
        try AVAudioFile(forWriting: source, settings: format.settings).write(from: buffer)
        return source
    }

    /// Recorded in its sheet, which stays up, and chosen from Files, whose
    /// picker has gone.
    @MainActor func testARecordingRefusedCanBeAddedAgain() async throws {
        let source = try recording()
        for choice in ["Record Audio", "Import Audio"] {
            let store = try await claimedStore(), shown = HeldHost.Shown()
            let (hosted, line, web) = try await adding(choice, to: store, shown: shown)
            defer { hosted.close() }
            func sheet() -> UIViewController? { hosted.window.rootViewController?.presentedViewController }
            if choice == "Record Audio" {
                let recorder = try XCTUnwrap(hosted.shown(AudioRecorderSheet.self, in: sheet()))
                recorder.onRecordingComplete(source)
                try await hosted.eventually("what happened") { hosted.alert?.title == "Not Added" }
                try await hosted.choose("OK")
                try await loadAgain(web, hosted)
                recorder.onRecordingComplete(source)
            } else {
                try pick(source, in: sheet())
                try await hosted.eventually("what happened, \(choice)") { hosted.alert?.title == "Recording Not Added" }
                try await loadAgain(web, hosted)
                try await hosted.choose("Try Again")
            }
            try await hosted.eventually("the recording, \(choice)") { await hosted.pageText()?.contains("](media/") == true }
            try await hosted.eventually("the sheet gone, \(choice)") { sheet() == nil }
            // Saves at once. The other waits for the autosave.
            if choice == "Import Audio" { shown.phase = .background }
            try await hosted.eventually("the save, \(choice)") { try await self.text(store)?.contains("](media/") == true }
            await line.drained()
        }
    }

    @MainActor private func pick(_ file: URL, in sheet: UIViewController?) throws {
        let picker = try XCTUnwrap(sheet as? UIDocumentPickerViewController)
        // Only a file from outside the app has access to ask for.
        let asked = try XCTUnwrap(class_getInstanceMethod(
            NSURL.self, #selector(NSURL.startAccessingSecurityScopedResource)))
        let given: @convention(block) (NSURL) -> Bool = { _ in true }
        let before = method_setImplementation(asked, imp_implementationWithBlock(given))
        defer { method_setImplementation(asked, before) }
        picker.delegate?.documentPicker?(picker, didPickDocumentsAt: [file])
        picker.dismiss(animated: true)
    }

    /// Chosen from Files, its picker gone, and nowhere but here until the page
    /// has it.
    @MainActor func testARecordingBeingAddedHoldsAPageAndNotALinkToItsWriting() async throws {
        let store = try await claimedStore(), navigator = AppNavigator.untelling()
        var asks = false
        navigator.seen = { marks in
            .init(levels: [marks.filter { $0 is AppNavigator.Form || ($0 as? AppNavigator.CoverHost)?.position.navigator != nil }], isAsking: asks)
        }
        var told = 0
        navigator.tell = { answered in told += 1; answered(true) }
        let (hosted, line, web) = try await adding("Import Audio", to: store, in: navigator)
        defer { hosted.close() }
        // Only now: choosing from the menus presses Back too.
        let writing = LinkedWriting(devotional: draft(id: "abc"), moduleId: "journal")
        navigator.open(.writing(.init(linked: writing)))
        let page = navigator.path
        /// Whether a page asked for now waits, with nothing told.
        func holds() -> Bool {
            navigator.open(.search)
            navigator.settle()
            return navigator.path == page
        }
        try pick(recording(), in: hosted.window.rootViewController?.presentedViewController)
        try await hosted.eventually("the recording to count") {
            navigator.look()?.levels.joined().contains { $0 is AppNavigator.Form } == true
        }
        XCTAssertNil(hosted.alert, "It counts only once it is refused")
        XCTAssertTrue(holds(), "The recording went with its writing")
        let last = navigator.returned
        await navigator.openWriting { writing }.value
        XCTAssertNotEqual(navigator.returned, last, "The link to its writing did nothing")

        try await hosted.eventually("what happened") { hosted.alert?.title == "Recording Not Added" }
        asks = true
        XCTAssertTrue(holds(), "The recording went with its alert")
        XCTAssertEqual(told, 0, "The alert asks already")
        // As when SwiftUI drops it.
        asks = false
        XCTAssertTrue(holds())
        XCTAssertEqual(told, 1, "It waits, and nothing says so")
        try await loadAgain(web, hosted)
        try await hosted.choose("Try Again")
        try await hosted.eventually("the save") { try await self.text(store)?.contains("](media/") == true }
        try await hosted.eventually("the page asked for") { navigator.settle(); return navigator.path.last == .search }
        XCTAssertEqual(told, 1)
        await line.drained()
    }

    @MainActor func testTheRecordersButtonsAreOffWhileARecordingIsAdded() async throws {
        for adding in [false, true] {
            let hosted = Hosted(AudioRecorderSheet(isPresented: .constant(true), isAdding: adding) { _ in })
            defer { hosted.close() }
            try await hosted.eventually("the sheet") { hosted.says("Tap to start") }
            // The round one, which has no words.
            let button = hosted.spoken.first {
                $0.accessibilityTraits.contains(.button) && ($0.accessibilityLabel ?? "").isEmpty && !($0 is UIView)
            }
            XCTAssertEqual(try XCTUnwrap(button).accessibilityTraits.contains(.notEnabled), adding)
        }
    }

    func testLibraryEditorClearsMediaAndMarkdownKeepsIt() async throws {
        let store = try await claimedStore()
        var edit = draft()
        edit.media = [.init(id: "pic", type: .image, filename: "pic.jpg", mimeType: "image/jpeg")]
        let second = try await store.saveNew(edit, moduleId: "journal")
        // The same save the Markdown importer makes, with no media field.
        let imported = try await store.saveNew(draft("Import"), moduleId: "journal", publishing: false)
        XCTAssertGreaterThan(imported, second)
        let held = try await store.database.phone.library.heldWriting(id: "abc")
        XCTAssertEqual(try LampPortableDevotionalMedia.filenames(in: held?.mediaJSON), ["pic.jpg"])
        let result = try await store.saveHeld(draft(), moduleId: "journal", over: imported)
        guard case .saved = result else { return XCTFail("\(result)") }
        let cleared = try await store.database.phone.library.heldWriting(id: "abc")
        XCTAssertEqual(cleared?.mediaJSON, "[]")
    }

    /// A picture of "abc", in My Writing, where one was kept before the
    /// library held writing.
    private func leftInDocuments(_ store: WritingStore) throws -> (DevotionalMediaReference, URL) {
        let folder = store.database.documentsURL.appendingPathComponent("WritingMedia/\(WritingCollection.id)/abc")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let file = folder.appendingPathComponent("pic.jpg")
        try Data([1, 2, 3]).write(to: file)
        return (.init(id: "pic", type: .image, filename: "pic.jpg", mimeType: "image/jpeg"), file)
    }

    func testLibraryFirstSaveCopiesEarlierPicture() async throws {
        let store = try await moved(), module = WritingCollection.id
        var edit = draft()
        let (picture, old) = try leftInDocuments(store)
        edit.media = [picture]
        let result = try await store.saveHeld(edit, moduleId: module, over: 42)
        guard case .putBack = result else { return XCTFail("\(result)") }
        let target = store.database.phone.library.rootURL.appendingPathComponent("Media/Devotionals/abc/\(picture.filename)")
        XCTAssertEqual(try Data(contentsOf: target), try Data(contentsOf: old))
    }

    func testKeptCopyTakesAnEarlierPicture() async throws {
        let store = try await moved(), module = WritingCollection.id
        var edit = draft()
        let (picture, old) = try leftInDocuments(store)
        edit.media = [picture]
        let result = await DevotionalView.keepAsCopy(edit, moduleId: module, store: store)
        let copy = try XCTUnwrap(result)
        let url = try XCTUnwrap(store.mediaURL(for: picture, writingId: copy.id, moduleId: module))
        XCTAssertEqual(try Data(contentsOf: url), try Data(contentsOf: old))
    }

    /// Holds a save at its last step until it's let go.
    private final class PausedManager: ModuleSyncManager {
        @MainActor var paused = false
        @MainActor var reached = false
        override func scheduleLibraryPass() async { await wait() }
        @MainActor private func wait() async {
            reached = true
            while paused { await Task.yield() }
        }
    }

    @MainActor private func paused(_ store: WritingStore) async -> (WritingStore, PausedManager) {
        let manager = PausedManager(database: store.database)
        await manager.initialConflictLoad?.value
        manager.paused = true
        return (WritingStore(database: store.database, manager: manager), manager)
    }

    @MainActor func testANewFileCantBeTypedInWhileItSaves() async throws {
        let (store, manager) = await paused(try await claimedStore())
        defer { manager.paused = false }
        let shown = Hosted(WritingDocumentEditor(
            editing: try XCTUnwrap(WritingDocumentEditing(writingID: "kept", file: nil, since: 0)), current: nil, store: store, line: nil
        ) {})
        defer { shown.close() }
        try await shown.eventually("the editor") { shown.find(UITextView.self) != nil && shown.find(UITextField.self) != nil }
        let name = try XCTUnwrap(shown.find(UITextField.self)), text = try XCTUnwrap(shown.find(UITextView.self))
        XCTAssertTrue(shown.takesTyping(name) && shown.takesTyping(text))
        name.becomeFirstResponder()
        name.insertText("outline.md")
        text.becomeFirstResponder()
        text.insertText("Words")
        try await shown.press("Save")
        try await shown.eventually("the save") { manager.reached }
        XCTAssertFalse(shown.takesTyping(name))
        XCTAssertFalse(shown.takesTyping(text))
    }

    /// Markdown that couldn't be saved is asked about, not dropped.
    @MainActor func testMarkdownThatCouldNotBeSavedIsAskedAboutBeforeItCloses() async throws {
        struct Host: View {
            let editing: WritingDocumentEditing
            let store: WritingStore
            @State private var isUp = true
            var body: some View {
                Text("Under").sheet(isPresented: $isUp) {
                    WritingDocumentEditor(editing: editing, current: editing.file, store: store, line: nil) {}
                }
            }
        }
        for way in ["Copy Text", "Discard"] {
            let store = try await claimedStore(), documents = store.database.roots.documentStore
            XCTAssertTrue(try documents.write(Data("First".utf8), writingID: "kept", name: "outline.md", replacing: nil))
            let file = WritingFile(try XCTUnwrap(documents.documents(writingID: "kept").first))
            let folder = documents.folderURL(writingID: "kept").path
            try FileManager.default.setAttributes([.posixPermissions: 0o555], ofItemAtPath: folder)
            defer { try? FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: folder) }
            let editing = try XCTUnwrap(WritingDocumentEditing(writingID: "kept", file: file, since: 0))
            let shown = Hosted(Host(editing: editing, store: store))
            defer { shown.close() }
            var sheet: UIView? { shown.window.rootViewController?.presentedViewController?.view }
            func field() -> UITextView? { sheet.flatMap { shown.find(UITextView.self, in: $0) } }
            try await shown.eventually("the editor") { field()?.text == "First" }
            field()?.becomeFirstResponder()
            field()?.insertText(" Mine")
            try await shown.press("Save", in: sheet)
            try await shown.eventually("the save to fail, \(way)") { field().map(shown.takesTyping) == true }
            try await Task.sleep(for: .milliseconds(300))
            try await shown.tap("Cancel")
            try await shown.eventually("the question, \(way)") { shown.alert?.title == "File Couldn’t Be Saved" }
            try await shown.choose("Cancel")
            try await shown.eventually("the words still there") { field()?.text.contains("Mine") == true && shown.alert == nil }
            // Asked again before SwiftUI sees the last one go, it wouldn't be.
            try await Task.sleep(for: .milliseconds(300))
            UIPasteboard.general.string = ""
            try await shown.tap("Cancel")
            try await shown.choose(way)
            try await shown.eventually("it to close") { shown.window.rootViewController?.presentedViewController == nil }
            XCTAssertEqual(UIPasteboard.general.string?.contains("Mine") == true, way == "Copy Text", way)
        }
    }

    /// The Markdown of a file, and a new writing's details.
    @MainActor func testCancelAsksBeforeWhatWasTypedIsDiscarded() async throws {
        struct Host<Form: View>: View {
            let form: () -> Form
            @State private var isUp = true
            var body: some View { Text("Under").sheet(isPresented: $isUp) { form() } }
        }
        let store = try await claimedStore(), documents = store.database.roots.documentStore
        XCTAssertTrue(try documents.write(Data("First".utf8), writingID: "kept", name: "outline.md", replacing: nil))
        let file = WritingFile(try XCTUnwrap(documents.documents(writingID: "kept").first))
        let editing = try XCTUnwrap(WritingDocumentEditing(writingID: "kept", file: file, since: 0))
        func check<Form: View>(
            _ name: String, _ form: @escaping () -> Form, enter: (Hosted, UIView) -> Bool, reads: (Hosted, UIView) -> String?
        ) async throws {
            for typed in [false, true] {
                let shown = Hosted(Host(form: form))
                defer { shown.close() }
                var sheet: UIView? { shown.window.rootViewController?.presentedViewController?.view }
                try await shown.eventually("the form, \(name)") { sheet.flatMap { reads(shown, $0) } != nil }
                if typed {
                    XCTAssertTrue(enter(shown, try XCTUnwrap(sheet)), name)
                    try await Task.sleep(for: .milliseconds(100))
                    try await shown.press("Cancel", in: sheet)
                    try await shown.eventually("the question, \(name)") { shown.alert?.title == "Discard your changes?" }
                    XCTAssertEqual(shown.alert?.actions.count, 2)
                    XCTAssertEqual(shown.alert?.actions.first { $0.title == "Discard Changes" }?.style, .destructive)
                    XCTAssertEqual(shown.alert?.actions.first { $0.title == "Keep Editing" }?.style, .cancel)
                    try await Task.sleep(for: .milliseconds(500))
                    keepShot("discard-\(name)", of: shown)
                    try await shown.choose("Keep Editing")
                    try await shown.eventually("the question to go") { shown.alert == nil }
                    XCTAssertTrue(sheet.flatMap { reads(shown, $0) }?.contains("Mine") == true, name)
                    XCTAssertTrue(shown.window.rootViewController?.presentedViewController?.isModalInPresentation == true, name)
                    // Asked again before SwiftUI sees the last one go, it wouldn't be.
                    try await Task.sleep(for: .milliseconds(300))
                    try await shown.press("Cancel", in: sheet)
                    try await shown.choose("Discard Changes")
                } else {
                    try await shown.press("Cancel", in: sheet)
                    try await Task.sleep(for: .milliseconds(100))
                    XCTAssertNil(shown.alert, name)
                }
                try await shown.eventually("it to close, \(name)") { shown.window.rootViewController?.presentedViewController == nil }
            }
        }
        try await check("source", {
            WritingDocumentEditor(editing: editing, current: file, store: store, line: nil) { XCTFail("Changed") }
        }, enter: { shown, sheet in
            let field = shown.find(UITextView.self, in: sheet)
            field?.becomeFirstResponder()
            field?.insertText(" Mine")
            return field != nil
        }, reads: { shown, sheet in shown.find(UITextView.self, in: sheet)?.text })
        try await check("new-writing", {
            DevotionalEditorSheet(moduleId: "journal", moduleName: "Journal", store: store) { _ in XCTFail("Saved") }
        }, enter: { shown, sheet in
            let field = shown.find(UITextField.self, in: sheet)
            field?.text = "Mine"
            field?.sendActions(for: .editingChanged)
            return field != nil
        }, reads: { shown, sheet in shown.find(UITextField.self, in: sheet)?.text })
        XCTAssertEqual(try documents.documents(writingID: "kept").map(\.data), [Data("First".utf8)])
    }

    /// What fills the screen over a form hides it, and it appears again.
    @MainActor func testAFormShownAgainKeepsWhatWasTyped() async throws {
        let store = try await claimedStore()
        XCTAssertTrue(try store.database.roots.documentStore.write(
            Data("First".utf8), writingID: "kept", name: "outline.md", replacing: nil))
        let file = WritingFile(try XCTUnwrap(store.database.roots.documentStore.documents(writingID: "kept").first))
        struct Counted<Form: View>: View {
            let form: Form
            let appeared: () -> Void
            var body: some View { form.onAppear(perform: appeared) }
        }
        func check<Field: UIView & UITextInput>(
            _ name: String, _ form: some View, _ field: Field.Type, holding value: String, text: (Field) -> String?
        ) async throws {
            var appearances = 0
            let shown = Hosted(Counted(form: form) { appearances += 1 })
            defer { shown.close() }
            try await shown.eventually(name) { shown.find(field).flatMap(text) == value }
            shown.find(field)?.becomeFirstResponder()
            shown.find(field)?.insertText(" Mine")
            let typed = try XCTUnwrap(shown.find(field).flatMap(text))
            XCTAssertNotEqual(typed, value, name)
            let over = UIViewController(), first = appearances
            over.modalPresentationStyle = .fullScreen
            shown.window.rootViewController?.present(over, animated: false)
            try await shown.eventually("\(name) to be hidden") { shown.find(field)?.window == nil }
            over.dismiss(animated: false)
            try await shown.eventually("\(name) again") { appearances > first && shown.find(field)?.window != nil }
            // What appearing changed is drawn by the next turn of the run loop.
            await withCheckedContinuation { done in DispatchQueue.main.async { done.resume() } }
            shown.window.layoutIfNeeded()
            XCTAssertEqual(shown.find(field).flatMap(text), typed, name)
        }
        for (name, opened, value) in [("a new file", nil, ""), ("a file", file, "First")] {
            let editing = try XCTUnwrap(WritingDocumentEditing(writingID: "kept", file: opened, since: 0))
            try await check(name, WritingDocumentEditor(editing: editing, current: opened, store: store, line: nil) {},
                            UITextView.self, holding: value) { $0.text }
        }
        try await check("the details", MetadataEditorSheet(devotional: .constant(draft(id: "kept"))) {},
                        UITextField.self, holding: draft(id: "kept").meta.title) { $0.text }
    }

    @MainActor func testAnEditedFileCantBeTypedInWhileACopyOfItIsKept() async throws {
        let (store, manager) = await paused(try await claimedStore())
        defer { manager.paused = false }
        let documents = store.database.roots.documentStore
        XCTAssertTrue(try documents.write(Data("First".utf8), writingID: "kept", name: "outline.md", replacing: nil))
        let file = WritingFile(try XCTUnwrap(documents.documents(writingID: "kept").first))
        XCTAssertTrue(try documents.write(Data("Second".utf8), writingID: "kept", name: "outline.md", replacing: file.document.data))
        let shown = Hosted(WritingDocumentEditor(
            editing: try XCTUnwrap(WritingDocumentEditing(writingID: "kept", file: file, since: 0)), current: file, store: store, line: nil
        ) {})
        defer { shown.close() }
        try await shown.eventually("the editor") { shown.find(UITextView.self)?.text == "First" }
        let text = try XCTUnwrap(shown.find(UITextView.self))
        text.becomeFirstResponder()
        text.insertText("Mine ")
        XCTAssertTrue(shown.takesTyping(text))
        try await shown.press("Save")
        try await shown.choose("Keep Mine as a Copy")
        try await shown.eventually("the copy") { manager.reached }
        XCTAssertFalse(shown.takesTyping(text))
        XCTAssertEqual(try documents.documents(writingID: "kept").count, 2)
    }

    /// Typed just before, the last edit is one the page has yet to report.
    @MainActor func testKeepingAPagesTextAsACopyStopsTheTypingAndTakesAllOfIt() async throws {
        let (store, manager) = await paused(try await claimedStore())
        defer { manager.paused = false }
        let documents = store.database.roots.documentStore
        XCTAssertTrue(try documents.write(Data("First".utf8), writingID: "kept", name: "outline.md", replacing: nil))
        let file = WritingFile(try XCTUnwrap(documents.documents(writingID: "kept").first))
        XCTAssertTrue(try documents.write(Data("Second".utf8), writingID: "kept", name: "outline.md", replacing: file.document.data))
        let shown = Hosted(NavigationStack {
            WritingDocumentPage(writingID: "kept", name: "outline.md", file: file, canEdit: true, showsMarks: false,
                                fontSize: 16, store: store, line: nil, since: 0)
        })
        defer { shown.close() }
        try await shown.eventually("the page") {
            try await shown.find(WKWebView.self)?.evaluateJavaScript("window.editorAPI?.getContent()") as? String == "First"
        }
        try await shown.press("Edit")
        try await shown.eventually("editing") { await shown.pageTakesTyping() == true }
        try await shown.typeOnPage(1)
        // Its save finds the other copy.
        try await shown.choose("Keep Mine as a Copy") { try await shown.typeOnPage(2, reported: false) }
        try await shown.eventually("the copy") { manager.reached }
        let still = await shown.pageTakesTyping()
        XCTAssertEqual(still, false)
        let kept = try XCTUnwrap(documents.documents(writingID: "kept").first { $0.name != "outline.md" }?.text)
        XCTAssertTrue(kept.contains("[^1]") && kept.contains("[^2]"), kept)
    }

    /// Typed and not yet saved when its page is loaded again, a file's text
    /// is still an edit.
    @MainActor func testAFilesPageLoadedAgainKeepsWhatWasTyped() async throws {
        let store = try await claimedStore()
        let documents = store.database.roots.documentStore
        XCTAssertTrue(try documents.write(Data("First".utf8), writingID: "again", name: "outline.md", replacing: nil))
        let file = WritingFile(try XCTUnwrap(documents.documents(writingID: "again").first))
        let shown = Hosted(NavigationStack {
            WritingDocumentPage(writingID: "again", name: "outline.md", file: file, canEdit: true, showsMarks: false,
                                fontSize: 16, store: store, line: nil, since: 0)
        })
        defer { shown.close() }
        try await shown.eventually("the page") { await shown.pageText() == "First" }
        try await shown.press("Edit")
        try await shown.eventually("editing") { await shown.pageTakesTyping() == true }
        try await shown.typeOnPage(1)
        // Reported, and its save still to come.
        try await Task.sleep(for: .milliseconds(450))
        try await reload(shown)
        let page = await shown.pageText()
        XCTAssertEqual(page?.contains("[^1]"), true, page ?? "")
        try await shown.eventually("the save") {
            try documents.documents(writingID: "again").first?.text?.contains("[^1]") == true
        }
    }

    /// The Files sheet over a view that holds its writing's files as the
    /// writing's view does. The sheet and what it shows hold none themselves.
    private struct FilesOverWriting: View {
        @ObservedObject var shown: ShownWriting
        @ObservedObject var sheet: Presented
        let line: WritingSaveLine
        let store: WritingStore
        var body: some View {
            Text("Words")
                .holdsOpenFiles { [line] in line.openFiles }
                .lampSheet(isPresented: $sheet.isUp) { FilesHost(shown: shown, store: store, line: line) }
        }
    }
    @MainActor private final class Presented: ObservableObject { @Published var isUp = true }

    @MainActor func testTheWritingsViewHoldsItsFilesWhileTheSheetIsUpAndAfterItCloses() async throws {
        let store = try await claimedStore()
        XCTAssertTrue(try store.database.roots.documentStore.write(
            Data("First".utf8), writingID: "over", name: "outline.md", replacing: nil))
        let sheet = Presented()
        let shown = Hosted(FilesOverWriting(
            shown: ShownWriting("over"), sheet: sheet,
            line: WritingSaveLine(moduleId: "journal", writingID: "over", store: store), store: store
        ))
        defer { shown.close() }
        var missed = 0
        func up() -> Bool { shown.window.rootViewController?.presentedViewController != nil }
        func watch() { if !OpenFiles.writings.contains("over") { missed += 1 } }
        try await shown.openFile(0, of: 1)
        try await shown.eventually("the page") { watch(); return await shown.pageText() == "First" }
        XCTAssertTrue(up())
        sheet.isUp = false
        try await shown.eventually("the sheet to close") { watch(); return !up() }
        watch()
        XCTAssertEqual(missed, 0)
        shown.close()
        try await shown.eventually("the hold to end") { !OpenFiles.writings.contains("over") }
    }

    /// Files over a writing on `navigator`'s path, as a link to it finds them.
    @MainActor func testALinkBackLeavesAFileBeingAddedOrEditedInFront() async throws {
        let store = try await claimedStore()
        XCTAssertTrue(try store.database.roots.documentStore.write(
            Data("First".utf8), writingID: "over", name: "outline.md", replacing: nil))
        let navigator = AppNavigator(), over = ShownWriting("over")
        var told = 0
        var hosted: Hosted?
        navigator.tell = { answered in told += 1; answered(true) }
        // Files is over the page, and each sheet is up as soon as asked for.
        navigator.seen = { [weak navigator] marks in
            guard let navigator else { return nil }
            // An editor closing over Files is a level of its own.
            let files = marks.filter { mark in
                !sequence(first: mark.view as UIResponder?, next: { $0?.next }).contains { ($0 as? UIViewController)?.isBeingDismissed == true }
                    && ((mark as? AppNavigator.CoverHost).map { $0.position.navigator === navigator } ?? (mark is AppNavigator.Form))
            }
            return .init(levels: [[]] + (files.isEmpty ? [] : [files]) + navigator.sheets.map { [$0.mark] }, isAsking: hosted?.alert != nil)
        }
        let writing = LinkedWriting(devotional: draft(id: "over"), moduleId: "journal")
        navigator.open(.writing(.init(linked: writing)))
        let shown = Hosted(FilesOverWriting(
            shown: over, sheet: Presented(),
            line: WritingSaveLine(moduleId: "journal", writingID: "over", store: store), store: store
        ).navigates(with: navigator))
        defer { shown.close() }
        hosted = shown
        /// Whether a link to the writing would close Files.
        func closes() -> Bool {
            let last = navigator.returned
            navigator.present(.writing(LinkedWriting(devotional: draft(id: "rivers"), moduleId: "journal")))
            XCTAssertNotNil(navigator.presented?.host, "Files closes for the link")
            navigator.open(.writing(.init(linked: writing)))
            XCTAssertNil(navigator.presented)
            return navigator.returned != last
        }
        /// Whether the person is told of a page that waits for Files.
        func tells() -> Bool {
            let last = told
            navigator.open(.search)
            navigator.settle()
            return told > last
        }
        try await shown.eventually("the list") { shown.fileRows == 2 }
        XCTAssertTrue(closes())
        try shown.pickFileRow(1)
        try await shown.eventually("the new file") { shown.find(UITextField.self) != nil }
        XCTAssertTrue(closes(), "Nothing is typed yet")
        shown.find(UITextField.self)?.insertText("notes.md")
        try await shown.eventually("the name to count") { !closes() }
        // Not kept here: the form is there for as long as its view is.
        try await shown.press("Save", in: shown.window.rootViewController?.presentedViewController?.presentedViewController?.view)
        try await shown.eventually("the saved file to let go") { closes() }

        try await shown.openFile(1, of: 2)
        try await shown.eventually("the page") { await shown.pageText() == "First" }
        XCTAssertTrue(closes(), "It is only read")
        try await shown.press("Edit")
        try await shown.eventually("editing to count") { !closes() }
        XCTAssertTrue(tells(), "Editing ends only when the writer ends it")
        try await shown.eventually("editing") { await shown.pageTakesTyping() == true }
        try await shown.typeOnPage(1, reported: false)
        XCTAssertFalse(closes())
        try await shown.press("Done")
        try await shown.eventually("the saved page to let go") { closes() }
        let saved = try store.database.roots.documentStore.documents(writingID: "over").first { $0.name == "outline.md" }?.text
        XCTAssertEqual(saved?.contains("[^1]"), true)

        // Typed, then refused, and the writing can't be edited any more.
        try await shown.press("Edit")
        try await shown.eventually("editing") { await shown.pageTakesTyping() == true }
        try await store.database.personalWrites.close()
        store.database.personalWrites.leaveUnfinished()
        try await shown.typeOnPage(2)
        try await shown.eventually("the refusal") { shown.alert?.title == "Can’t Save" }
        XCTAssertFalse(tells(), "It says so itself")
        over.canEdit = false
        try await Task.sleep(for: .milliseconds(300))
        XCTAssertFalse(closes(), "What was typed is stored nowhere")
    }

    /// The reader in a full-screen book is given no window's navigator.
    @MainActor func testARescuedWritingShowsFromABooksReader() async throws {
        let store = try await claimedStore()
        let window = AppNavigator.seeing(), reader = AppNavigator()
        await RescueNoticeBanner.showWriting("abc", in: nil, orReaders: reader, store: store)?.value
        XCTAssertEqual(reader.path.last?.writing?.id, LampExactID("abc"))
        XCTAssertNil(reader.presented)
        await RescueNoticeBanner.showWriting("abc", in: window, orReaders: window, store: store)?.value
        XCTAssertEqual(window.presented?.item.writing?.id, LampExactID("abc"))
        XCTAssertTrue(window.path.isEmpty)
    }

    func testALinkInAWritingToOneOfItsIDInAnotherModuleIsFollowed() async throws {
        let store = try await moved(row("abc"))
        let own = await LinkedWriting.load(id: "abc", from: { .init(id: "abc", module: "journal") }, store: store)
        XCTAssertNil(own)
        let other = await LinkedWriting.load(id: "abc", from: { .init(id: "abc", module: "letters") }, store: store)
        XCTAssertEqual(other?.open, .init(id: "abc", module: "journal"))
    }

    /// As a deletion on another device leaves it. What was deleted here is
    /// never recovered.
    private func loseJournalElsewhere(_ store: WritingStore) async throws {
        let library = store.database.phone.library
        try await library.deleteEditableModule(id: "journal", recordingRemoval: false)
        try await DatabaseQueue(path: library.rootURL.appendingPathComponent("UserData.sqlite").path).write {
            try $0.execute(sql: "UPDATE absent_writings SET deleted_here = 0")
        }
    }

    func testLocalWritingDeletionThenModuleLossCannotRecover() async throws {
        let store = try await claimedStore()
        let library = store.database.phone.library
        try await store.delete(id: "abc", moduleId: "journal")
        try await library.deleteEditableModule(id: "journal", recordingRemoval: false)
        let line = await WritingSaveLine(moduleId: "journal", store: store)
        do {
            _ = try await line.saveHeld(.init(writing: draft(), markdown: "Text of Edited"),
                                        moduleId: "journal", over: 42, snapshot: 1, store: store)
            XCTFail("Recovered a locally deleted writing")
        } catch LampLibraryError.moduleNotFound("journal") {}
        let mine = try await library.personalDevotionals()
        XCTAssertTrue(mine.isEmpty)
    }

    /// The recovery changes the text on screen, for a picture that went with it,
    /// and the page reports typing before the view has updated: one change.
    @MainActor func testTypingReportedWithTheRecoveredTextIsSaved() async throws {
        func recovered(
            typing: Bool
        ) async throws -> (hosted: Hosted, line: WritingSaveLine, library: LampLibrary, words: (String) -> String) {
            let store = try await claimedStore(), library = store.database.phone.library
            let picture = try store.saveImage(UIGraphicsImageRenderer(size: .init(width: 2, height: 2)).image { _ in },
                                              id: "pic", writingId: "abc", moduleId: "journal")
            func words(_ text: String) -> String { "\(text) ![Picture](lamp-media://abc/\(picture.filename))" }
            var pictured = draft("Held")
            pictured.media = [picture]
            pictured.markdownContent = words("One")
            try await library.savePersonalDevotional(
                WritingStore.libraryWriting(pictured, moduleId: "journal", moduleName: "Journal"), preserveLastModified: true)
            let entry = try await store.writing(id: "abc", in: "journal")
            let held = try XCTUnwrap(entry?.toDevotional())
            let line = WritingSaveLine(moduleId: "journal", writingID: "abc", store: store, since: store.database.personalWrites.count)
            let hosted = Hosted(NavigationStack {
                DevotionalView(devotional: held, moduleId: "journal", store: store, line: line, since: line.since)
            })
            addTeardownBlock { await hosted.close() }
            try await hosted.eventually("the page") { await hosted.pageText()?.hasPrefix("One") == true }
            try await startEditing(hosted, "Visual Edit")
            let bridge = try XCTUnwrap(hosted.find(WKWebView.self)?.navigationDelegate as? TipTapEditorCoordinator)
            // Posted by the turn that takes the recovered text in.
            var taken = false
            let heard = NotificationCenter.default.addObserver(forName: .writingPutBack, object: nil, queue: nil) { _ in
                MainActor.assumeIsolated {
                    if typing { bridge.onContentChanged?(words("Three")) }
                    taken = true
                }
            }
            defer { NotificationCenter.default.removeObserver(heard) }
            try await loseJournalElsewhere(store)
            bridge.onContentChanged?(words("Two"))
            try await hosted.eventually("the recovery") { line.recovery != nil && taken }
            XCTAssertNotEqual(line.recovery?.updatingLinks(in: words("Two")), words("Two"))
            return (hosted, line, library, words)
        }
        let still = try await recovered(typing: false), typed = try await recovered(typing: true)
        let recovery = try XCTUnwrap(typed.line.recovery)
        let deadline = Date().addingTimeInterval(60), expected = recovery.updatingLinks(in: typed.words("Three"))
        var saved: String?
        while saved != expected, Date() < deadline {
            try await Task.sleep(for: .milliseconds(20))
            saved = try await typed.library.heldWriting(id: recovery.writing.id)?.content
        }
        XCTAssertEqual(saved, expected)
        // Recovered before that one, so an autosave of its own would have come
        // first. The text alone isn't an edit.
        await still.line.drained()
        let before = try XCTUnwrap(still.line.recovery)
        let stored = try await still.library.heldWriting(id: before.writing.id)
        XCTAssertEqual(stored?.content, before.updatingLinks(in: still.words("Two")))
        XCTAssertEqual(stored?.lastModified, before.writing.lastModified)
        // Closing one asks its page for its words, and can save them.
        for each in [still, typed] {
            each.hosted.close()
            let id = try XCTUnwrap(each.line.recovery).writing.id
            try await each.hosted.eventually("the page let go") { !OpenFiles.writings.contains(id) }
            await each.line.drained()
        }
    }

    @MainActor func testLibraryRecoveryFollowsOneCopyAndRewritesQueuedLinks() async throws {
        let store = try await claimedStore()
        let line = WritingSaveLine(moduleId: "journal", store: store)
        let opened = AppNavigator.OpenWriting(id: "abc", module: "journal")
        XCTAssertEqual(line.current(opened), opened)
        let library = store.database.phone.library
        try await loseJournalElsewhere(store)
        let picture = try store.saveImage(UIGraphicsImageRenderer(size: .init(width: 2, height: 2)).image { _ in },
                                          id: "pic", writingId: "abc", moduleId: "journal")
        func edit(_ text: String) -> WritingSaveLine.Edit {
            var writing = draft()
            writing.media = [picture]
            let markdown = "\(text) ![Picture](lamp-media://abc/\(picture.filename))"
            writing.markdownContent = markdown
            return .init(writing: writing, markdown: markdown)
        }
        let first = try await line.saveHeld(edit("One"), moduleId: "journal", over: 42,
                                            snapshot: line.takeSnapshot(), store: store)
        let recovery = try XCTUnwrap(line.recovery)
        let id = recovery.writing.id
        XCTAssertNotEqual(id, "abc")
        XCTAssertEqual(line.current(opened), .init(id: id, module: WritingCollection.id), "A link to it finds this editor")
        let saved = try await library.heldWriting(id: id)
        XCTAssertEqual(saved?.lastModified, recovery.writing.lastModified, "Recovery is the only write")
        let second = Int(try XCTUnwrap(saved?.lastModified).timeIntervalSince1970)
        XCTAssertEqual(first, .saved(second))
        let queued = edit("Two")
        XCTAssertEqual(line.pageText(queued.markdown), "Two ![Picture](lamp-media://\(id)/\(picture.filename))")
        let nextSnapshot = line.takeSnapshot()
        let next = try await line.saveHeld(queued, moduleId: "journal", over: 42,
                                           snapshot: nextSnapshot, store: store)
        guard case .saved(let latest) = next else { return XCTFail("\(next)") }
        XCTAssertGreaterThan(latest, second)
        XCTAssertFalse(line.didRecover(nextSnapshot))
        let all = try await library.personalDevotionals()
        XCTAssertEqual(all.map(\.id), [id])
        XCTAssertEqual(all.first?.content, "Two ![Picture](lamp-media://\(id)/\(picture.filename))")
        let original = try await library.heldWriting(id: "abc")
        XCTAssertNil(original)
        XCTAssertEqual((store.manager as? FixtureManager)?.passes.withLock { $0 }, 2)
    }

    /// The page closes behind a save that moves its writing to My Writing and
    /// a picture still going in. Its last save goes to the new one, and has
    /// the picture.
    @MainActor func testClosingEditUsesMediaRegisteredAfterRecovery() async throws {
        DevotionalView.autosaveIsHeld = true
        defer { DevotionalView.autosaveIsHeld = false }
        var store = try await claimedStore()
        let shown = HeldHost.Shown(), isRecovering = OSAllocatedUnfairLock(initialState: false)
        let (gate, open) = AsyncStream<Void>.makeStream()
        store.beforePutBack = {
            isRecovering.withLock { $0 = true }
            for await _ in gate {}
        }
        let (hosted, line) = try await openHeld(store, in: shown)
        defer { hosted.close() }
        try await startEditing(hosted, "Visual Edit")
        _ = try await XCTUnwrap(hosted.find(WKWebView.self)).evaluateJavaScript(
            "window.webkit.messageHandlers.tiptapBridge.postMessage({ type: 'focusChanged', focused: true }); true")
        try await hosted.modeChoice("Add Image").performWithSender(nil, target: nil)
        func sheet() -> UIViewController? { hosted.window.rootViewController?.presentedViewController }
        try await hosted.eventually("the sheet") { hosted.shown(ImagePickerSheet.self, in: sheet()) != nil }
        let picker = try XCTUnwrap(hosted.shown(ImagePickerSheet.self, in: sheet()))
        try await type(" Later.", in: hosted, markdown: false)
        try await Task.sleep(for: .milliseconds(600))
        try await loseJournalElsewhere(store)

        shown.phase = .background
        try await hosted.eventually("the save that moves it") { isRecovering.withLock { $0 } }
        try await type(" Last.", in: hosted, markdown: false)
        try await Task.sleep(for: .milliseconds(600))
        picker.onImageSelected(UIGraphicsImageRenderer(size: .init(width: 2, height: 2)).image { _ in })
        shown.isOpen = false
        try await hosted.eventually("the view to go") { line.putBack == nil }
        XCTAssertNil(line.recovery)
        open.finish()
        try await hosted.eventually("the last read") { !line.isBusy && OpenFiles.writings.isEmpty }

        let recovered = try XCTUnwrap(line.recovery).writing.id
        XCTAssertNotEqual(recovered, "abc")
        let everywhere = try await store.modificationDates()
        XCTAssertEqual(everywhere.map(\.id), [recovered])
        let held = try await store.database.phone.library.heldWriting(id: recovered)
        let writing = try XCTUnwrap(held)
        XCTAssertTrue(writing.content.hasPrefix("Text of Held Later. Last."), writing.content)
        let media = DevotionalMediaReference.list(fromJSON: writing.mediaJSON) ?? []
        XCTAssertEqual(media.count, 1)
        let picture = try XCTUnwrap(media.first)
        XCTAssertTrue(writing.content.contains("](media/\(picture.id)"), writing.content)
        let file = try XCTUnwrap(store.mediaURL(for: picture, writingId: recovered, moduleId: WritingCollection.id))
        XCTAssertTrue(FileManager.default.fileExists(atPath: file.path))
    }

    /// None of these has a view showing. Only the work holds the writing.
    @MainActor func testAWritingIsHeldUntilItsWorkEndsHoweverItEnds() async throws {
        let store = try await claimedStore(), id = UUID().uuidString
        let line = WritingSaveLine(moduleId: "journal", writingID: id, store: store)
        XCTAssertFalse(OpenFiles.writings.contains(id))
        let gate = AsyncStream<Void>.makeStream()
        line.addMedia { for await _ in gate.stream {} }
        XCTAssertTrue(OpenFiles.writings.contains(id), "A picture copying in")
        gate.continuation.finish()
        await line.drained()
        XCTAssertFalse(OpenFiles.writings.contains(id))
        let save = line.enqueue { .failed }
        XCTAssertTrue(OpenFiles.writings.contains(id), "A save in line")
        _ = await save.value
        XCTAssertFalse(OpenFiles.writings.contains(id))
    }

    @MainActor func testAnImportHoldsItsWritingsUntilItIsPublished() async throws {
        let id = UUID().uuidString
        let files = CopyWatch()
        files.writing = id
        let store = try await claimedStore(files: files)
        let picture = store.database.documentsURL.appendingPathComponent("map.png")
        try Data([1]).write(to: picture)
        let imports = try await store.importStore(newWritingsInto: WritingCollection.id)
        files.copies = []
        _ = try await imports.storeImportedMedia(from: picture, writingID: id)
        XCTAssertEqual(files.copies.map(\.held), [true])
        XCTAssertTrue(OpenFiles.writings.contains(id))
        await imports.publishChanges()
        XCTAssertFalse(OpenFiles.writings.contains(id))
    }

    /// What is held as each writing is saved.
    private final class SavesManager: ModuleSyncManager {
        @MainActor var held: [Set<String>] = []
        override func scheduleLibraryPass() async { await note() }
        @MainActor private func note() { held.append(OpenFiles.writings) }
    }

    /// Has a temporary folder of its own.
    private class FixtureFiles: FileManager, @unchecked Sendable {
        var temporary: URL?
        override var temporaryDirectory: URL { temporary ?? super.temporaryDirectory }
    }

    /// The device fills up as the picture is copied.
    private final class RefusingFiles: FixtureFiles, @unchecked Sendable {
        var foldersMade = 0
        override func createDirectory(
            at url: URL, withIntermediateDirectories: Bool, attributes: [FileAttributeKey: Any]? = nil
        ) throws {
            foldersMade += 1
            try super.createDirectory(at: url, withIntermediateDirectories: withIntermediateDirectories, attributes: attributes)
        }
        override func copyItem(at source: URL, to destination: URL) throws { throw CocoaError(.fileWriteOutOfSpace) }
    }

    /// Asks whether a writing is held as its picture is copied in: the one
    /// named, or the one whose folder the copy goes to.
    private final class CopyWatch: FixtureFiles, @unchecked Sendable {
        @MainActor var copies: [(id: String, held: Bool)] = []
        var writing: String?
        var refuses = false
        override func copyItem(at source: URL, to destination: URL) throws {
            let id = writing ?? destination.deletingLastPathComponent().lastPathComponent
            // The import runs off the main thread, which waits for it unblocked.
            DispatchQueue.main.sync { copies.append((id, OpenFiles.writings.contains(id))) }
            if refuses { throw CocoaError(.fileWriteOutOfSpace) }
            try super.copyItem(at: source, to: destination)
        }
    }

    /// A shared writing's pictures go in before it does, under an ID nothing
    /// else names yet.
    @MainActor func testASharedWritingIsHeldFromBeforeItsPicturesAreCopiedUntilItIsSaved() async throws {
        let fixture = try await claimedStore()
        let manager = SavesManager(database: fixture.database)
        await manager.initialConflictLoad?.value
        let store = WritingStore(database: fixture.database, manager: manager)
        var shared = draft("Shared", id: "shared-out")
        shared.media = [.init(id: "map", type: .image, filename: "map.png", mimeType: "image/png")]
        try store.ensureMediaFolder(writingId: shared.id, moduleId: "journal")
        try Data([1]).write(to: store.mediaFolder(writingId: shared.id, moduleId: "journal").appendingPathComponent("map.png"))
        let temporary = store.database.documentsURL.appendingPathComponent("Temporary")
        try FileManager.default.createDirectory(at: temporary, withIntermediateDirectories: false)
        func leftovers() throws -> [String] { try FileManager.default.contentsOfDirectory(atPath: temporary.path) }
        let exports = FixtureFiles(), files = CopyWatch()
        (exports.temporary, files.temporary) = (temporary, temporary)
        let bundle = try DevotionalSharingManager(fileManager: exports).exportForSharing(shared, moduleId: "journal", store: store)
        XCTAssertEqual(try leftovers(), [bundle.lastPathComponent])

        let saved = try await DevotionalSharingManager(fileManager: files).importAndSave(bundle, moduleId: "journal", store: store)
        let id = try XCTUnwrap(saved.first).id
        XCTAssertEqual(files.copies.map(\.id), [id])
        XCTAssertEqual(files.copies.map(\.held), [true])
        XCTAssertEqual(manager.held.map { $0.contains(id) }, [true])
        XCTAssertFalse(OpenFiles.writings.contains(id))

        files.refuses = true
        do {
            _ = try await DevotionalSharingManager(fileManager: files).importAndSave(bundle, moduleId: "journal", store: store)
            XCTFail("Imported without its picture")
        } catch is CocoaError {}
        XCTAssertEqual(files.copies.map(\.held), [true, true])
        XCTAssertFalse(OpenFiles.writings.contains(try XCTUnwrap(files.copies.last).id))
        XCTAssertEqual(manager.held.count, 1)
        XCTAssertEqual(try leftovers(), [bundle.lastPathComponent])
    }

    @MainActor func testAFailedExportLeavesNothingInTheTemporaryFolder() async throws {
        let store = try await claimedStore()
        var shared = draft("Shared", id: "shared-out")
        shared.media = [.init(id: "map", type: .image, filename: "map.png", mimeType: "image/png")]
        try store.ensureMediaFolder(writingId: shared.id, moduleId: "journal")
        try Data([1]).write(to: store.mediaFolder(writingId: shared.id, moduleId: "journal").appendingPathComponent("map.png"))
        let temporary = store.database.documentsURL.appendingPathComponent("Temporary")
        try FileManager.default.createDirectory(at: temporary, withIntermediateDirectories: false)
        let files = RefusingFiles()
        files.temporary = temporary
        XCTAssertThrowsError(
            try DevotionalSharingManager(fileManager: files).exportForSharing(shared, moduleId: "journal", store: store)
        ) { XCTAssertEqual(($0 as? CocoaError)?.code, .fileWriteOutOfSpace) }
        XCTAssertEqual(files.foldersMade, 2, "The working folder and its media folder")
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: temporary.path), [])
    }

    @MainActor func testEveryWritingInASharedFileIsHeldUntilTheLastIsSaved() async throws {
        let fixture = try await claimedStore()
        let manager = SavesManager(database: fixture.database)
        await manager.initialConflictLoad?.value
        let store = WritingStore(database: fixture.database, manager: manager)
        let file = store.database.documentsURL.appendingPathComponent("shared.lamp")
        try JSONEncoder().encode(DevotionalModuleFile(
            id: "shared", name: "Shared", entries: [draft("One", id: "one"), draft("Two", id: "two")]
        )).write(to: file)
        let saved = try await DevotionalSharingManager.shared.importAndSave(file, moduleId: "journal", store: store)
        let ids = Set(saved.map(\.id))
        XCTAssertEqual(ids.count, 2)
        XCTAssertEqual(manager.held.map { $0.isSuperset(of: ids) }, [true, true])
        XCTAssertTrue(OpenFiles.writings.isDisjoint(with: ids))
    }

    @MainActor func testADocumentSaveHoldsItsWritingHoweverItEnds() async throws {
        guard #available(iOS 26, *) else { throw XCTSkip("Task.immediate needs iOS 26") }
        let store = try await claimedStore()
        let id = "abc"
        let documents = store.database.roots.documentStore
        let source = try XCTUnwrap(LampWritingDocumentText(opening: Data("Words".utf8)))
        func save() async -> Result<String, Error> {
            let save = Task.immediate {
                try await WritingDocuments.saveAsCopy("Edited", writingID: id, of: "outline.md", source: source, store: store)
            }
            XCTAssertTrue(OpenFiles.writings.contains(id))
            let result = await save.result
            XCTAssertFalse(OpenFiles.writings.contains(id))
            return result
        }
        let name = try await save().get()
        XCTAssertEqual(try documents.documents(writingID: id).map(\.text), ["Edited"])

        // A file where the writing's folder goes: nothing can be written.
        let folder = documents.folderURL(writingID: id)
        try FileManager.default.removeItem(at: folder)
        try Data([1]).write(to: folder)
        let refused = await save()
        XCTAssertThrowsError(try refused.get(), "Saved \(name) again")
        XCTAssertEqual(try Data(contentsOf: folder), Data([1]))
    }

    /// What reads a writing to show it holds its files first, and hands that
    /// hold on with it.
    @MainActor func testOpeningAWritingHoldsItsFilesFromBeforeItIsRead() async throws {
        var store = try await claimedStore()
        let held = OSAllocatedUnfairLock(initialState: [Bool]())
        store.afterRead = {
            let open = await OpenFiles.writings.contains("abc")
            held.withLock { $0.append(open) }
        }
        let item = draft().writingPin(moduleID: "journal")
        var linked = await LinkedWriting.load(id: "ABC", store: store)
        XCTAssertEqual(linked?.id, "abc")
        XCTAssertTrue(OpenFiles.writings.contains("abc"))
        linked = nil
        XCTAssertFalse(OpenFiles.writings.contains("abc"))
        linked = await item.loadWriting(store: store)
        XCTAssertNotNil(linked)
        XCTAssertTrue(OpenFiles.writings.contains("abc"))
        linked = nil
        await DevotionalPickerView.open(draft(), in: "journal", store: store, missing: { XCTFail() },
                                        failed: { XCTFail("\($0)") }, show: { linked = $0 })
        XCTAssertNotNil(linked)
        XCTAssertTrue(OpenFiles.writings.contains("abc"))
        linked = nil
        XCTAssertFalse(OpenFiles.writings.contains("abc"))
        XCTAssertEqual(held.withLock { $0 }, [true, true, true])
    }

    /// An export copies the pictures of rows it has read, so they are held
    /// from before that reading.
    @MainActor func testAnExportHoldsItsWritingsFromBeforeTheyAreRead() async throws {
        var store = try await claimedStore()
        let library = store.database.phone.library
        let held = OSAllocatedUnfairLock(initialState: [Set<String>]())
        store.afterRead = {
            let open = await OpenFiles.writings.intersection(["abc", "late"])
            let read = held.withLock { $0.append(open); return $0.count }
            // Another device's writing, brought by a sync after the first read.
            guard read == 1 else { return }
            _ = try? await library.savePersonalDevotional(
                WritingStore.libraryWriting(Devotional(meta: DevotionalMeta(id: "late", title: "Late"), markdownContent: "Words"),
                                            moduleId: "journal", moduleName: "Journal"))
        }
        let (writings, files) = try await DevotionalImportExportManager.shared.exportRows(moduleId: "journal", store: store)
        XCTAssertEqual(Set(writings.map(\.id)), ["abc", "late"])
        XCTAssertEqual(held.withLock { $0 }, [[], ["abc"], ["abc", "late"]])
        XCTAssertTrue(OpenFiles.writings.isSuperset(of: ["abc", "late"]))
        files.end()
        XCTAssertTrue(OpenFiles.writings.isDisjoint(with: ["abc", "late"]))
    }

    @MainActor func testAViewHoldsTheIDARecoverySavedItsWritingUnder() async throws {
        let store = try await claimedStore()
        let line = WritingSaveLine(moduleId: "journal", writingID: "abc", store: store)
        XCTAssertEqual(line.openFiles.writings, ["abc"])
        try await loseJournalElsewhere(store)
        let edit = WritingSaveLine.Edit(writing: draft(), markdown: "Text of Edited")
        _ = try await line.saveHeld(edit, moduleId: "journal", over: 42, snapshot: line.takeSnapshot(), store: store)
        XCTAssertEqual(line.openFiles.writings, [try XCTUnwrap(line.recovery).writing.id])
    }

    @MainActor func testEditorAccessFailureKeepsTypingAndRetry() async throws {
        let access = WritingSaveLine.Access()
        let store = try await claimedStore()
        _ = await access.check { throw CocoaError(.fileReadUnknown) }
        XCTAssertTrue(access.canType)
        XCTAssertNotNil(access.failure)
        let name = await access.check { try await store.editorAccess(moduleId: "journal") }
        XCTAssertEqual(name, "Journal")
        XCTAssertNil(access.message)
        _ = await access.check { throw CocoaError(.fileReadUnknown) }
        XCTAssertTrue(access.canType)
        XCTAssertNotNil(access.failure)
    }

    @MainActor func testEmptyDraftDiscardedOnceOnlyAfterRemoteModuleDeletion() async throws {
        let store = try await claimedStore()
        let library = store.database.phone.library
        let line = WritingSaveLine(moduleId: "journal", store: store)
        let draft = Devotional(meta: DevotionalMeta(id: "empty", title: ""), markdownContent: "")
        let sheet = Devotional(meta: DevotionalMeta(id: "sheet", title: " "),
                               content: .blocks([.paragraph("")]))
        let edit = WritingSaveLine.Edit(writing: draft, markdown: "")
        func mustRefuse(_ base: Int?) async throws {
            do {
                _ = try await line.saveHeld(edit, moduleId: "journal", over: base,
                                            snapshot: line.takeSnapshot(), store: store)
                XCTFail("Discarded without losing the draft’s module")
            } catch LampLibraryError.invalidPersonalContent {}
        }
        try await mustRefuse(nil)
        try await loseJournalElsewhere(store)
        try await mustRefuse(42)
        do {
            try await store.saveNew(sheet, moduleId: "journal")
            XCTFail("Saved an empty sheet")
        } catch LampLibraryError.invalidPersonalContent(let reason) {
            let recovered = try await store.recover(sheet, moduleId: "journal", over: nil, openedAfter: 0,
                                                    after: LampLibraryError.invalidPersonalContent(reason),
                                                    reserving: { _ in true })
            XCTAssertNil(recovered)
        }
        for first in [true, false] {
            let snapshot = line.takeSnapshot()
            let result = try await line.saveHeld(edit, moduleId: "journal", over: nil, snapshot: snapshot, store: store)
            XCTAssertEqual(result, .notStored)
            XCTAssertEqual(line.didRecover(snapshot), first)
            XCTAssertNil(line.recovery)
        }
        store.database.personalWrites.deleted(writingModule: "journal")
        try await mustRefuse(nil)
        XCTAssertNotNil(line.access.stopped)
        let again = try await line.saveHeld(edit, moduleId: "journal", over: nil,
                                            snapshot: line.takeSnapshot(), store: store)
        XCTAssertEqual(again, .notStored)
        let mine = try await library.personalDevotionals()
        XCTAssertTrue(mine.isEmpty)
    }

    @concurrent private func installWriting(_ store: WritingStore, id: String) async throws {
        let row = WritingStore.libraryWriting(draft(id: "reading"), moduleId: id, moduleName: "Daily")
        let url = store.database.documentsURL.appendingPathComponent("\(id).lamp")
        try LampPersonalFile.archive(
            kind: .devotional, moduleID: id, schema: LampPersonalFile.metaSchema + "\n" + LampPersonalWritingFile.schema
        ) { db in
            try LampPersonalWritingFile.write([row], moduleID: id, name: "Daily", into: db)
            try db.execute(sql: "UPDATE module_meta SET is_editable = 0")
        }.write(to: url)
        _ = try await store.database.phone.library.install(from: url)
    }

    @concurrent func testFailedWritingListingKeepsTheSettingsCount() async throws {
        var counts: [Int] = []
        for dictionaries in [[], ["terms"]] {
            let database = try await unlistedWriting(beside: dictionaries)
            XCTAssertThrowsError(try database.registry.getAllModules())
            counts.append(await SettingsView.libraryModuleCount(database: database))
        }
        XCTAssertEqual(counts[1], counts[0] + 1)
    }

    /// Claimed writing whose list can't be read, in a library of `dictionaries`.
    @concurrent private func unlistedWriting(beside dictionaries: [String]) async throws -> ModuleDatabase {
        let moved = try await UserModulesFixture.dictionaries(dictionaries.map { ($0, nil, ["light": "Light"]) }, in: self)
        try await moved.write { try moved.recordClaim(.devotional, in: $0) }
        let data = moved.phone.library.rootURL.appendingPathComponent("UserData.sqlite")
        for suffix in ["", "-wal", "-shm"] where FileManager.default.fileExists(atPath: data.path + suffix) {
            try FileManager.default.removeItem(atPath: data.path + suffix)
        }
        try FileManager.default.createDirectory(at: data, withIntermediateDirectories: false)
        return try ModuleDatabase(at: moved.fileURL)
    }

    @concurrent func testFailedWritingListingKeepsOtherSearchModules() async throws {
        let store = try await unlistedWriting(beside: ["terms"])
        XCTAssertThrowsError(try store.registry.getAllModules(type: .devotional))
        let mine = ModuleSearch(database: store).getSearchableModules().filter { !$0.isBundled && $0.type != .translation }
        XCTAssertEqual(mine.map(\.id), ["terms"])
    }

    func testWritingListingRetriesAnIncompleteInventory() async throws {
        let store = try await claimedStore()
        try await installWriting(store, id: "daily")
        let phone = store.database.phone
        let files = try await phone.library.installedModuleFiles()
        let url = try XCTUnwrap(files.first?.fileURL)
        let aside = url.appendingPathExtension("aside")
        try FileManager.default.moveItem(at: url, to: aside)
        try await phone.load { files }
        try FileManager.default.moveItem(at: aside, to: url)
        let modules = try await store.modules()
        XCTAssertEqual(DevotionalPickerView.selection("daily", in: modules), "daily")
    }

    func testLateWritingListingKeepsSavedModuleSelection() async throws {
        let store = try await claimedStore()
        let database = store.database
        let phone = database.phone
        XCTAssertNil(phone.editableWriting)
        try await MainActor.run {
            XCTAssertThrowsError(try database.registry.getAllModules(type: .devotional))
            XCTAssertThrowsError(try database.registry.getModule(id: "journal"))
        }
        let modules = try await store.modules()
        XCTAssertEqual(modules.map(\.id), [WritingCollection.id, "journal"])
        XCTAssertEqual(DevotionalPickerView.selection("journal", in: modules), "journal")
        XCTAssertEqual(DevotionalPickerView.selection("gone", in: modules), WritingCollection.id)
        XCTAssertEqual(phone.editableWriting?.map(\.id), ["journal"])
        XCTAssertEqual(try database.registry.getModule(id: "journal")?.name, "Journal")
        XCTAssertTrue(try database.registry.contains(id: WritingCollection.id))
        XCTAssertTrue(try database.registry.allIDs().contains(WritingCollection.id))
    }

    @MainActor func testReadOnlyWritingEditorCannotSaveAfterAccessFailure() async throws {
        let store = try await claimedStore()
        try await installWriting(store, id: "daily")
        let line = WritingSaveLine(moduleId: "daily", store: store)
        _ = await line.access.check { throw CocoaError(.fileReadUnknown) }
        XCTAssertFalse(line.access.canEdit)
        XCTAssertNotNil(line.access.message)
        _ = await line.access.check { try await store.editorAccess(moduleId: "daily") }
        XCTAssertFalse(line.access.canEdit)
        XCTAssertEqual(line.access.message, "This writing is read-only.")
        let edit = WritingSaveLine.Edit(writing: draft(id: "reading"), markdown: "Edited here")
        do {
            _ = try await line.saveHeld(edit, moduleId: "daily", over: nil, snapshot: line.takeSnapshot(), store: store)
            XCTFail("Saved into an installed module")
        } catch LampLibraryError.moduleNotFound(let id) { XCTAssertEqual(id, "daily") }
        XCTAssertTrue(line.access.message?.contains("read-only") == true)
        let copies = try await store.database.phone.library.personalDevotionals()
        XCTAssertTrue(copies.isEmpty)
    }

    func testAdoptedWritingSkipsMyWritingAndShowsCount() async throws {
        let store = try await claimedStore()
        let database = store.database
        let library = database.phone.library
        let mine = WritingStore.libraryWriting(draft("Mine", id: "mine"), moduleId: WritingCollection.id, moduleName: "My Writing")
        try await library.savePersonalDevotional(mine)
        let rows = ["mine", "other"].map {
            WritingStore.libraryWriting(draft("Uploaded", id: $0), moduleId: "daily", moduleName: "Daily")
        }
        let file = database.documentsURL.appendingPathComponent("daily.lamp")
        try LampPersonalWritingFile.archive(rows, moduleID: "daily", name: "Daily").write(to: file)
        try await library.install(from: file)
        try await database.adoptInstalledWriting()
        let module = try XCTUnwrap(database.registry.getModule(id: "daily"))
        XCTAssertTrue(module.isEditable)
        let caption = await DisplayModule.heldWritingCaption(for: module, in: database)
        XCTAssertEqual(caption, "1 writing stayed in My Writing")
        let installed = try await library.installedModuleFiles()
        XCTAssertTrue(installed.isEmpty)
        let daily = try await store.all(moduleId: "daily")
        let personal = try await store.all(moduleId: WritingCollection.id)
        XCTAssertEqual(daily.map(\.id), ["other"])
        XCTAssertEqual(personal.map(\.title), ["Mine"])
        try await store.delete(id: "mine", moduleId: WritingCollection.id)
        let afterDelete = await DisplayModule.heldWritingCaption(for: module, in: database)
        XCTAssertNil(afterDelete)
    }

    func testWritingHandPickAfterRemovalKeepsDeletedItemButDownloadDoesNot() async throws {
        for pick in [true, false] {
            let store = try await claimedStore()
            let database = store.database
            let library = database.phone.library
            let path = "Writing/daily.lamp"
            let source = UserModulesFixture.source
            let file = database.documentsURL.appendingPathComponent("daily.lamp")
            var row = DevotionalEntry(from: draft(id: "reading"), moduleId: "daily").writingFileRow(moduleID: "daily")
            row.lastModified = 10
            let bytes = try LampPersonalWritingFile.archive(rows: [row], moduleID: "daily", name: "Daily")
            try bytes.write(to: file)
            var ledger = LampPersonalDeletionLedger()
            ledger.recordDeletion(.devotional, "reading", at: 20_000)
            try await library.mergePersonalDeletionLedger(ledger)
            var records = LampSyncFileRecords()
            records.recordInstall(path, in: source, revision: "held", digest: LibrarySyncPass.digest(bytes))
            try records.save(toLibraryAt: library.rootURL)
            try database.saveLibraryRecords(records, source: source)
            try database.recordSyncLocalDeletion(source: source, path: path, milliseconds: 30_000)
            // An agreement on another source must not turn this pick into a download.
            let other = UserModulesFixture.otherSource
            records.recordInstall(path, in: other, revision: "same", digest: LibrarySyncPass.digest(bytes))
            try database.saveLibraryRecords(records, source: other)
            if pick {
                try await LampLibrary.$beforeRemovingAdoptedInstall.withValue({ _ in
                    XCTAssertTrue(store.manager.isSyncing)
                }) {
                    try await store.manager.importModuleFromFile(url: file, moduleType: .devotional)
                }
            } else {
                try FileManager.default.setAttributes([.modificationDate: Date(timeIntervalSince1970: 0)], ofItemAtPath: file.path)
                try await library.installReporting(from: file, dating: .keepSourceDate)
                try await database.adoptInstalledWriting(source: source)
            }
            let daily = try await store.all(moduleId: "daily")
            XCTAssertEqual(daily.map(\.id), pick ? ["reading"] : [])
            XCTAssertTrue(try database.pendingManifestChanges(source: source).isEmpty)
            XCTAssertEqual(database.phone.editableWriting?.map(\.id).sorted(), ["daily", "journal"])
        }
    }

    @MainActor func testClosingBeforeRefusalKeepsLatestTextForCopy() async throws {
        let store = try await claimedStore()
        try await installWriting(store, id: "daily")
        let line = WritingSaveLine(moduleId: "daily", store: store)
        let unstored = WritingSaveLine.Unstored()
        let first = WritingSaveLine.Edit(writing: draft(), markdown: "Earlier")
        let latest = WritingSaveLine.Edit(writing: draft("Later"), markdown: "Later")
        line.enqueue {
            do {
                _ = try await line.saveHeld(first, moduleId: "daily", over: 42,
                                            snapshot: line.takeSnapshot(), store: store)
                XCTFail("Unexpected save")
            } catch {}
            return .failed
        }
        let pending = unstored.retainIfStopped(line, dirty: false, departure: .init(latest))
        await pending?.value
        XCTAssertEqual(unstored.edits, [latest])
    }

    /// Nothing can be written as the view closes. What a later save of the
    /// same page stores needn't be kept as well.
    @MainActor func testAClosingSaveThatFailsKeepsItsWords() async throws {
        for (reported, typingOn) in [(false, false), (true, false), (true, true)] {
            var store = try await claimedStore()
            let unstored = WritingSaveLine.Unstored()
            // The closing save's, stopped at the write till the test goes on.
            let failing = OSAllocatedUnfairLock(initialState: false), reached = OSAllocatedUnfairLock(initialState: false)
            store.beforeWrite = {
                guard failing.withLock({ $0 }) else { return }
                reached.withLock { $0 = true }
                while failing.withLock({ $0 }) { try? await Task.sleep(for: .milliseconds(20)) }
                throw CocoaError(.fileWriteOutOfSpace)
            }
            let (hosted, line) = try await openHeld(store, unstored: unstored)
            try await startEditing(hosted, "Visual Edit")
            try await type(" Later.", in: hosted, markdown: false)
            if reported { try await Task.sleep(for: .milliseconds(450)) }
            let page = try XCTUnwrap(hosted.find(WKWebView.self))
            failing.withLock { $0 = true }
            hosted.close()
            try await hosted.eventually("the closing save") { reached.withLock { $0 } }
            if typingOn {
                let edit = "const later = window.setTimeout; window.setTimeout = () => 0;"
                    + " try { window.editorAPI.insertFootnoteRef('9') } finally { window.setTimeout = later }"
                _ = try await page.evaluateJavaScript("(() => { \(edit) })(); true")
            }
            failing.withLock { $0 = false }
            if typingOn {
                try await hosted.eventually("the last word") { try await self.text(store)?.contains("[^9]") == true }
                await line.drained()
                try await hosted.eventually("nothing kept") { unstored.edits.isEmpty }
            } else {
                try await hosted.eventually("the words") { !unstored.edits.isEmpty }
                let edit = try XCTUnwrap(unstored.next)
                XCTAssertEqual(edit.markdown, "Text of Held Later.")
                XCTAssertNil(line.access.stopped)
                let app = Hosted(Text("Under").offersUnstored(unstored))
                defer { app.close() }
                try await app.eventually("the offer") { app.alert?.title == "Writing Couldn’t Be Saved" }
                XCTAssertEqual(app.alert?.message?.hasPrefix("Your last changes to “Held” couldn’t be saved."), true)
                try await app.choose("Copy Text")
                try await app.eventually("nothing left") { unstored.edits.isEmpty && !unstored.isFailure(edit) }
            }
        }
    }

    private static let notSetUp = "Lamp hasn’t finished setting up your writing. Close Lamp and open it again."
    private static let notSetUpHolding =
        "Lamp hasn’t finished setting up your writing. Copy your text, then close Lamp and open it again."

    /// Trying again soon won't save them, so the page says what will, and has
    /// the words to copy. Once writing is set up, one try saves them.
    @MainActor func testWordsTypedInWritingNotSetUpStayToBeCopied() async throws {
        for mode in ["Visual Edit", "Markdown Edit"] {
            var store = try await claimedStore()
            let refusing = OSAllocatedUnfairLock(initialState: false), refused = OSAllocatedUnfairLock(initialState: 0)
            store.beforeWrite = {
                guard refusing.withLock({ $0 }) else { return }
                refused.withLock { $0 += 1 }
                throw ModuleDatabase.KindNotReady(kind: .devotional)
            }
            let unstored = WritingSaveLine.Unstored()
            let (hosted, line) = try await openHeld(store, unstored: unstored)
            defer { hosted.close() }
            try await startEditing(hosted, mode)
            refusing.withLock { $0 = true }
            try await type(" Later.", in: hosted, markdown: mode == "Markdown Edit")
            _ = hosted.spoken
            try await hosted.eventually("the notice, \(mode)") { hosted.says(Self.notSetUpHolding) }
            XCTAssertFalse(hosted.says("Your last changes aren’t saved yet."), mode)
            XCTAssertTrue(line.access.isStopped, mode)
            try await hosted.eventually("reading, \(mode)") { await hosted.pageTakesTyping() == false }
            if mode == "Visual Edit" { keepShot("writing-not-set-up", of: hosted) }
            let page = await hosted.pageText()
            XCTAssertEqual(page, "Text of Held Later.", mode)
            var stored = try await text(store)
            XCTAssertEqual(stored, "Text of Held", mode)
            UIPasteboard.general.string = ""
            try await hosted.tap("Copy Text")
            XCTAssertEqual(UIPasteboard.general.string, "Text of Held Later.", mode)

            // Refused again, they're still here.
            let tries = refused.withLock { $0 }
            try await hosted.tap("Retry")
            try await hosted.eventually("another try, \(mode)") {
                refused.withLock { $0 } > tries && !line.isBusy && hosted.says(Self.notSetUpHolding)
            }
            let still = await hosted.pageText()
            XCTAssertEqual(still, "Text of Held Later.", mode)
            refusing.withLock { $0 = false }
            try await hosted.tap("Retry")
            try await hosted.eventually("the save, \(mode)") { try await self.text(store) == "Text of Held Later." }
            await line.drained()
            try await hosted.eventually("nothing said, \(mode)") { !hosted.says("setting up your writing") }
            XCTAssertTrue(line.access.canEdit, mode)
            stored = try await text(store)
            XCTAssertEqual(stored, "Text of Held Later.", mode)
            XCTAssertEqual(unstored.edits, [], mode)
        }
    }

    /// The view is gone, and its words with it but for these.
    @MainActor func testWordsOfAClosedPageNotSetUpAreOfferedToCopy() async throws {
        var store = try await claimedStore()
        store.beforeWrite = { throw ModuleDatabase.KindNotReady(kind: .devotional) }
        let unstored = WritingSaveLine.Unstored()
        let (hosted, line) = try await openHeld(store, unstored: unstored)
        try await startEditing(hosted, "Visual Edit")
        try await type(" Later.", in: hosted, markdown: false)
        hosted.close()
        try await hosted.eventually("the words") { unstored.next?.markdown == "Text of Held Later." }
        await line.drained()
        XCTAssertEqual(unstored.edits.map(\.markdown), ["Text of Held Later."])
        let app = Hosted(Text("Under").offersUnstored(unstored))
        defer { app.close() }
        try await app.eventually("the offer") { app.alert?.title == "Writing Couldn’t Be Saved" }
        XCTAssertEqual(app.alert?.message, "Your last changes to “Held” couldn’t be saved. \(Self.notSetUpHolding)")
        UIPasteboard.general.string = ""
        try await app.choose("Copy Text")
        try await app.eventually("nothing left") { unstored.edits.isEmpty }
        XCTAssertEqual(UIPasteboard.general.string, "Text of Held Later.")
        let stored = try await text(store)
        XCTAssertEqual(stored, "Text of Held")
    }

    @MainActor func testOnlyWritingNotSetUpCanBeAskedAboutAgainOnceStopped() async throws {
        let store = try await claimedStore(), access = WritingSaveLine.Access()
        let why = ModuleDatabase.KindNotReady(kind: .devotional)
        var name = await access.check { throw why }
        XCTAssertNil(name)
        XCTAssertFalse(access.canType)
        XCTAssertEqual(access.mode(for: .edit), .read)
        XCTAssertEqual(access.stopped, Self.notSetUpHolding)
        XCTAssertTrue(access.canAskAgain)
        name = await access.check { try await store.editorAccess(moduleId: "journal") }
        XCTAssertEqual(name, "Journal")
        XCTAssertTrue(access.canEdit)
        XCTAssertNil(access.message)
        // A reason that no check changes is the one said.
        _ = await access.check { throw why }
        access.stop(.writingDeleted)
        XCTAssertFalse(access.canAskAgain)
        XCTAssertEqual(access.stopped?.hasPrefix("This writing was deleted on"), true)
        _ = await access.check { try await store.editorAccess(moduleId: "journal") }
        XCTAssertTrue(access.isStopped)
        access.end()
        access.stop(why)
        XCTAssertNil(access.message)
    }

    /// Whichever comes first, the save or the offer.
    @MainActor func testWordsSavedAfterAllArentOffered() async throws {
        for before in [true, false] {
            let line = WritingSaveLine(moduleId: "journal", store: try await claimedStore(), since: 0)
            let queue = WritingSaveLine.Unstored()
            let edit = WritingSaveLine.Edit(writing: draft(id: UUID().uuidString), markdown: "Latest")
            func save() {
                line.enqueue {
                    line.stored(line.takeSnapshot(), as: 5)
                    return .saved(5)
                }
            }
            let kept = queue.retainIfStopped(line, dirty: true, closing: Task {
                if before { save() }
                return .failed
            }, departure: .init(edit))
            await kept?.value
            if !before {
                XCTAssertEqual(queue.next, edit)
                save()
                await line.drained()
            }
            XCTAssertNil(queue.next)
        }
    }

    @MainActor func testCopyWaitsForCloseAndDeduplicatesByWritingAndText() async throws {
        let line = WritingSaveLine(moduleId: "journal", store: try await claimedStore())
        let queue = WritingSaveLine.Unstored()
        let edit = WritingSaveLine.Edit(writing: draft(), markdown: "Latest")
        let key = LampExactID(edit.writing.id)
        let previous = DevotionalView.openWritings[key]
        defer { DevotionalView.openWritings[key] = previous }
        DevotionalView.openWritings[key] = 1
        line.enqueue {
            line.access.stop(.moduleDeleted)
            return .failed
        }
        await queue.retainIfStopped(line, dirty: false, departure: .init(edit))?.value
        XCTAssertNil(queue.next)
        queue.retainIfStopped(line, dirty: true, departure: .init(.init(writing: draft("Renamed"), markdown: "Latest")))
        XCTAssertEqual(queue.edits, [edit])
        let other = WritingSaveLine.Edit(writing: draft(id: "other"), markdown: "Latest")
        queue.retainIfStopped(line, dirty: true, departure: .init(other))
        XCTAssertEqual(queue.next, other)
        queue.remove(edit)
        XCTAssertEqual(queue.edits, [other])
        queue.remove(other)
        DevotionalView.openWritings[key] = nil
        queue.retainIfStopped(line, dirty: true, departure: .init(edit))
        queue.retainIfStopped(line, dirty: true, departure: .init(.init(writing: draft(), markdown: "Later")))
        XCTAssertEqual(queue.next, edit)
        XCTAssertEqual(queue.edits.map(\.markdown), ["Latest", "Later"])
    }

    @MainActor func testCopyUsesFinalPageReplyWhenLeavingSaveStops() async throws {
        let store = try await claimedStore()
        let line = WritingSaveLine(moduleId: "journal", store: store)
        let unstored = WritingSaveLine.Unstored()
        let departure = WritingSaveLine.Departure(.init(writing: draft(), markdown: "Earlier"))
        line.enqueue {
            departure.received("Last words")
            line.access.stop(.moduleDeleted)
            return .failed
        }
        await unstored.retainIfStopped(line, dirty: false, departure: departure)?.value
        XCTAssertEqual(unstored.edits.map(\.markdown), ["Last words"])
    }

    @MainActor func testRefusalReadsMarkdownWhilePageStillEditing() async throws {
        let store = try await claimedStore()
        try await installWriting(store, id: "daily")
        let line = WritingSaveLine(moduleId: "daily", store: store)
        var edit = WritingSaveLine.Edit(writing: draft(), markdown: "Earlier")
        do {
            _ = try await line.saveHeld(edit, moduleId: "daily", over: 42, snapshot: line.takeSnapshot(),
                                        store: store, beforeStop: {
                XCTAssertEqual(line.access.mode(for: .edit), .edit)
                edit = .init(writing: self.draft(), markdown: "#### Latest")
            })
            XCTFail("Unexpected save")
        } catch LampLibraryError.moduleNotFound { }
        let queue = WritingSaveLine.Unstored()
        queue.retainIfStopped(line, dirty: true, departure: .init(edit))
        XCTAssertEqual(queue.next?.markdown, "#### Latest")
    }

    @MainActor func testReadOnlyAndLocallyDeletedModuleStopAutosaveAndKeepText() async throws {
        var store = try await claimedStore()
        let library = store.database.phone.library
        try await installWriting(store, id: "daily")
        for owner in ["daily", "journal"] {
            let line = WritingSaveLine(moduleId: owner, store: store)
            _ = await line.access.check { try await store.editorAccess(moduleId: owner) }
            if owner == "daily" {
                XCTAssertFalse(line.access.canType)
                XCTAssertTrue(line.access.message?.contains("read-only") == true)
                _ = await line.access.check { throw CocoaError(.fileReadUnknown) }
                XCTAssertFalse(line.access.canType)
            } else {
                try await ModuleDeletion(type: .devotional, moduleID: owner, name: "Journal")
                    .perform(in: store.database, removed: { _ in })
            }
            let attempts = OSAllocatedUnfairLock(initialState: 0)
            store.beforeWrite = { attempts.withLock { $0 += 1 } }
            let edit = WritingSaveLine.Edit(writing: draft(), markdown: "Text of Edited")
            do {
                _ = try await line.saveHeld(edit, moduleId: owner, over: 42, snapshot: line.takeSnapshot(), store: store)
                XCTFail("The first refusal must reach the editor")
            } catch LampLibraryError.moduleNotFound(let id) { XCTAssertEqual(id, owner) }
            let result = try await line.saveHeld(edit, moduleId: owner, over: 42,
                                                 snapshot: line.takeSnapshot(), store: store)
            XCTAssertEqual(result, .notStored)
            XCTAssertTrue(line.access.message?.contains("Copy your text") == true)
            XCTAssertEqual(line.access.mode(for: .edit), .read)
            XCTAssertFalse(line.access.canType)
            let unstored = WritingSaveLine.Unstored()
            unstored.retainIfStopped(line, dirty: false, departure: .init(edit))
            XCTAssertTrue(unstored.edits.isEmpty)
            let last = WritingSaveLine.Edit(writing: draft(), markdown: "Final keystrokes")
            unstored.retainIfStopped(line, dirty: true, departure: .init(last))
            XCTAssertEqual(unstored.edits, [last])
            XCTAssertEqual(line.followingRecovery(edit), edit)
            XCTAssertEqual(attempts.withLock { $0 }, 1)
        }
        let mine = try await library.personalDevotionals()
        XCTAssertTrue(mine.isEmpty)
    }

    @MainActor func testRecoveryRefusalNamesTheDeletedWriting() async throws {
        let store = try await claimedStore()
        store.database.personalWrites.deleted(writing: "abc")
        let access = WritingSaveLine.Access()
        do {
            _ = try await store.recover(draft(), moduleId: "missing", over: 42, openedAfter: 0,
                                        after: LampLibraryError.moduleNotFound("missing"),
                                        stopped: { access.stop($0) }, reserving: { _ in true })
            XCTFail("Recovered a locally deleted writing")
        } catch LampLibraryError.moduleNotFound {}
        XCTAssertTrue(access.message?.hasPrefix("This writing was deleted on \(LibrarySyncPass.here).") == true)
    }

    /// Deletions here that meet another device's: core refuses each, and
    /// notes it. The last only core hears of.
    private enum DeletedHere: CaseIterable {
        case module, writing, duringRecovery

        @MainActor var said: String {
            self == .module ? "This module was deleted here." : "This writing was deleted on \(LibrarySyncPass.here)."
        }
    }

    private func deleteHere(_ way: DeletedHere, in store: WritingStore) async throws {
        switch way {
        case .module:
            // Another device's deletion lands between the look and the delete.
            let deletion = ModuleDeletion(type: .devotional, moduleID: "journal", name: "Journal")
            do {
                try await ModuleDeletion.$afterFindingModule.withValue({ [self] in try await loseJournalElsewhere(store) }) {
                    try await deletion.perform(in: store.database, removed: {})
                }
                XCTFail("The module had gone")
            } catch LampLibraryError.moduleNotFound("journal") {}
        case .writing:
            try await loseJournalElsewhere(store)
            do {
                try await store.delete(id: "abc", moduleId: "journal")
                XCTFail("The module had gone")
            } catch LampLibraryError.moduleNotFound("journal") {}
        case .duringRecovery:
            try await loseJournalElsewhere(store)
        }
        let owner = store.database.personalWrites
        XCTAssertEqual(owner.wasDeleted(writingModule: "journal", after: 0), way == .module)
        XCTAssertEqual(owner.wasDeleted(writing: "abc", after: 0), way == .writing)
    }

    @MainActor func testASaveAfterADeletionOnlyCoreKnowsOfSaysSo() async throws {
        for way in [DeletedHere.module, .writing] {
            let store = try await claimedStore()
            try await deleteHere(way, in: store)
            // Opened after them, as in a later launch, so the phone can't say.
            let line = WritingSaveLine(moduleId: "journal", writingID: "abc", store: store)
            let edit = WritingSaveLine.Edit(writing: draft(), markdown: "Text of Edited")
            do {
                let result = try await line.saveHeld(edit, moduleId: "journal", over: 42, snapshot: line.takeSnapshot(), store: store)
                XCTFail("The editor was told \(result), \(way)")
            } catch LampLibraryError.moduleNotFound {}
            XCTAssertTrue(line.access.message?.hasPrefix("This writing was deleted on \(LibrarySyncPass.here).") == true, "\(way)")
            let mine = try await store.database.phone.library.personalDevotionals()
            XCTAssertTrue(mine.isEmpty, "\(way)")
        }
    }

    @MainActor func testANewWritingItsModuleCannotTakeKeepsItsSheet() async throws {
        for readOnly in [false, true] {
            let store = try await claimedStore()
            let library = store.database.phone.library
            var saved = 0
            let hosted = Hosted(DevotionalEditorSheet(moduleId: "journal", moduleName: "Journal", store: store) { _ in saved += 1 })
            defer { hosted.close() }
            try await hosted.eventually("the title") { hosted.find(UITextField.self) != nil }
            let field = try XCTUnwrap(hosted.find(UITextField.self))
            field.text = "Dawn"
            field.sendActions(for: .editingChanged)
            if readOnly {
                try await loseJournalElsewhere(store)
                try await installWriting(store, id: "journal")
            } else {
                try await ModuleDeletion(type: .devotional, moduleID: "journal", name: "Journal")
                    .perform(in: store.database, removed: {})
            }
            try await hosted.press("Create")
            try await hosted.eventually("why") { hosted.alert != nil }
            XCTAssertEqual(hosted.alert?.message, readOnly
                ? "“Journal” is read-only now, so it can’t take a new writing."
                : "“Journal” was deleted here, so it can’t take a new writing.")
            try await hosted.choose("OK")
            XCTAssertEqual(field.text, "Dawn")
            XCTAssertEqual(saved, 0)
            let mine = try await library.personalDevotionals()
            XCTAssertFalse(mine.contains { $0.title == "Dawn" })
        }
    }

    /// The deletion was made in an earlier launch, so only core knows of it.
    @MainActor func testRecoveryOfAWritingCoreKnowsWasDeletedHereSaysSo() async throws {
        let store = try await claimedStore()
        let library = store.database.phone.library
        try await store.saveNew(draft(), moduleId: "journal", publishing: false)
        _ = try await library.deleteEditableModuleWriting(moduleID: "journal", id: "abc")
        try await library.deleteEditableModule(id: "journal", recordingRemoval: false)
        let line = WritingSaveLine(moduleId: "journal", writingID: "abc", store: store)
        let edit = WritingSaveLine.Edit(writing: draft(), markdown: "Text of Edited")
        do {
            let result = try await line.saveHeld(edit, moduleId: "journal", over: 42, snapshot: line.takeSnapshot(), store: store)
            XCTFail("The editor was told \(result)")
        } catch LampLibraryError.moduleNotFound {}
        XCTAssertTrue(line.access.message?.hasPrefix("This writing was deleted on \(LibrarySyncPass.here).") == true)
        XCTAssertTrue(line.access.isStopped)
        let mine = try await library.personalDevotionals()
        XCTAssertTrue(mine.isEmpty)
    }

    func testLibraryRecoveryGuards() async throws {
        let store = try await claimedStore()
        let library = store.database.phone.library
        func refused(_ id: String, _ error: LampLibraryError) async {
            do {
                _ = try await store.recover(draft(), moduleId: id, over: 42, openedAfter: 0,
                                            after: error, reserving: { _ in true })
                XCTFail("Recovered \(id) after \(error)")
            } catch let actual {
                XCTAssertEqual(actual.localizedDescription, error.localizedDescription)
            }
        }
        await refused("journal", .moduleNotFound("journal"))
        await refused(WritingCollection.id, .moduleNotFound(LampPersonalModule.writing.id))
        await refused("missing", .moduleNotFound("different"))
        await refused("missing", .invalidPersonalContent("refused"))
        store.database.personalWrites.deleted(writingModule: "local")
        await refused("local", .moduleNotFound("local"))
        let row = WritingStore.libraryWriting(draft(id: "reading"), moduleId: "daily", moduleName: "Daily")
        let url = store.database.documentsURL.appendingPathComponent("daily.lamp")
        try LampPersonalWritingFile.archive([row], moduleID: "daily", name: "Daily").write(to: url)
        _ = try await library.install(from: url)
        await refused("daily", .moduleNotFound("daily"))
        let mine = try await library.personalDevotionals()
        XCTAssertTrue(mine.isEmpty)
        XCTAssertEqual((store.manager as? FixtureManager)?.passes.withLock { $0 }, 0)
    }

    @MainActor func testEachWritePublishesOnceOnlyWhenRequestedAndStored() async throws {
        let store = try await moved(row("abc"), row("copy"))
        var asked = passes(store)
        func check(_ name: String, _ expected: Int) {
            XCTAssertEqual(passes(store) - asked, expected, name)
            asked = passes(store)
        }
        for (name, write) in writes(store) {
            try await write()
            check(name, 1)
        }
        _ = try await store.saveHeld(draft(), moduleId: "journal", over: 42)
        _ = try await store.saveHeld(draft(id: "copy"), moduleId: "journal", over: 42)
        _ = try await store.saveKeptCopy(draft(id: "copy"), moduleId: "journal", over: 42)
        let new = try await store.saveNew(draft(), moduleId: "journal", publishing: false)
        let kept = try await store.saveKeptCopy(draft(), moduleId: "journal", over: new, publishing: false)
        XCTAssertNotNil(kept)
        check("refusals and unpublished copies", 0)
        _ = try await store.saveHeld(draft(id: "absent"), moduleId: "journal", over: 42)
        check("put back", 1)
    }

    func testClaimedImportRoutesNewAndHeldAndNamesInstalledRefusal() async throws {
        let store = try await claimedStore()
        let library = store.database.phone.library
        try await installWriting(store, id: "daily")
        _ = try await library.createEditableModule(kind: .devotional, name: "Talks", id: "talks")
        let planner = try await store.importStore(newWritingsInto: WritingCollection.id)
        let files = ["new", "abc", "reading"].map { id in
            LampWritingImportFile(path: "\(id).md", markdown: "---\nid: \(id)\ntitle: Imported \(id)\n---\n\nNew words.")
        }
        let workspace = LampWritingImportNoWorkspace()
        let plan = try await LampWritingImport.plan(files, in: planner, workspace: workspace, comparingWithLibrary: true)
        let refused = try XCTUnwrap(plan.items.first { $0.writingID == "reading" })
        XCTAssertEqual(refused.action, .rejected)
        XCTAssertEqual(refused.errors, ["“Edited” belongs to a subscription or a collection you can’t edit, so an import can’t change it."])
        let applying = try await store.importStore(newWritingsInto: "talks")
        let result = try await LampWritingImport.apply(
            plan, selecting: Set(plan.items.map(\.id)), to: applying, workspace: workspace
        )
        await applying.publishChanges()
        XCTAssertEqual(Set(result.imported.map(\.writingID)), ["abc", "new"], "\(result.failed)")
        XCTAssertEqual((store.manager as? FixtureManager)?.passes.withLock { $0 }, 1)
        let held = try await library.heldWriting(id: "abc")
        let added = try await library.heldWriting(id: "new")
        XCTAssertEqual(held?.moduleID, "journal")
        XCTAssertEqual(held?.title, "Imported abc")
        XCTAssertEqual(added?.moduleID, "talks")
        XCTAssertEqual(try store.database.getDevotionalEntry(id: "abc")?.title, "Old")
        let undo = try await LampWritingImport.undo(result.undo, in: applying, workspace: workspace)
        let restored = undo.restored.values.compactMap { LampSyncConflictPayload.devotional(from: $0) }
        XCTAssertEqual(restored.map { LampExactID($0.id) }, [LampExactID("abc")])
        let after = try await library.heldWritingIDs()
        XCTAssertEqual(after, ["abc"])
    }

    func testImportVanishedDestinationThrowsAndVanishedHolderRefuses() async throws {
        let store = try await claimedStore()
        let library = store.database.phone.library
        let adapter = try await store.importStore(newWritingsInto: "journal")
        let offered = try await adapter.importableWritings()
        let held = try XCTUnwrap(offered.first)
        _ = try await library.deleteEditableModule(id: "journal")
        let incoming = WritingStore.libraryWriting(draft(id: "new"), moduleId: WritingCollection.id, moduleName: "Mine")
        do {
            _ = try await adapter.saveImportedWriting(incoming, expecting: nil)
            XCTFail("A vanished destination must refuse the import")
        } catch LampLibraryError.invalidPersonalContent(let reason) {
            XCTAssertEqual(reason, "The collection chosen for new writing is no longer here. Import again and choose another.")
        }
        let saved = try await adapter.saveImportedWriting(held, expecting: held)
        XCTAssertNil(saved)
        let mine = try await library.personalDevotionals()
        XCTAssertTrue(mine.isEmpty)
    }

    func testClaimedImportPictureOnlyUsesLibrary() async throws {
        let store = try await claimedStore()
        let adapter = try await store.importStore(newWritingsInto: "journal")
        let root = store.database.documentsURL
        let image = root.appendingPathComponent("image.png")
        try Data([1, 2, 3]).write(to: image)
        let name = try await adapter.storeImportedMedia(from: image, writingID: "abc")
        let stored = store.database.phone.library.rootURL.appendingPathComponent("Media/Devotionals/abc/\(name)")
        XCTAssertEqual(try Data(contentsOf: stored), Data([1, 2, 3]))
        XCTAssertFalse(FileManager.default.fileExists(atPath: root.appendingPathComponent("WritingMedia").path))
        try await adapter.removeImportedMedia(writingID: "abc", filename: name)
        XCTAssertFalse(FileManager.default.fileExists(atPath: stored.path))
    }

    func testClaimedPlanAndApplyLeaveDecksToMac() async throws {
        let store = try await claimedStore()
        let planner = try await store.importStore(newWritingsInto: WritingCollection.id)
        let deck = LampPresentationDeck(id: "watch", title: "Watch", slides: [
            LampPresentationSlide(layout: .title, blocks: [.init(kind: .title, text: "Watch")])
        ])
        let file = LampWritingImportFile(path: "watch.md", markdown: "# Watch\n\nBe ready.", deck: .init(
            path: "watch.lampdeck", data: try JSONEncoder().encode(deck), assetsDirectory: nil
        ))
        let workspace = LampWritingImportNoWorkspace()
        let plan = try await LampWritingImport.plan([file], in: planner, workspace: workspace)
        XCTAssertFalse(planner.supportsDecks)
        XCTAssertEqual(plan.items.map(\.action), [.create, .rejected])
        XCTAssertEqual(plan.items.last?.errors, ["Decks are imported on the Mac."])
        let applying = try await store.importStore(newWritingsInto: "journal")
        XCTAssertFalse(applying.supportsDecks)
        let result = try await LampWritingImport.apply(
            plan, selecting: Set(plan.items.map(\.id)), to: applying, workspace: workspace
        )
        XCTAssertEqual(result.imported.map(\.kind), [.writing])
        XCTAssertTrue(result.undo.decks.isEmpty)
        do {
            _ = try await applying.saveImportedDeck(deck, assets: [:], expecting: nil)
            XCTFail("The phone must refuse decks")
        } catch {
            XCTAssertEqual(error.localizedDescription, "Decks are imported on the Mac.")
        }
    }

    func testLibraryDeletionsAreCountedByTheirOwner() async throws {
        let store = try await claimedStore()
        let library = store.database.phone.library
        try await library.savePersonalDevotional(
            WritingStore.libraryWriting(draft(id: "mine"), moduleId: WritingCollection.id, moduleName: "Mine"),
            preserveLastModified: true
        )
        for (id, module, displayed) in [("mine", WritingCollection.id, 10), ("abc", "journal", 99)] {
            try await store.delete(id: id, moduleId: module)
            let owner = store.database.personalWrites
            XCTAssertTrue(owner.wasDeleted(writing: id, after: owner.deletions - 1))
            XCTAssertFalse(owner.wasDeleted(writing: id, after: owner.deletions))
        }
    }

    func testMarkdownDatesEachDraftAndPublishesOnce() async throws {
        let store = try await moved()
        let markdown = "# Journal\n\n---\n\n## First\n\nOne.\n\n---\n\n## Second\n\nTwo.\n\n---\n\n"
        let before = Int(Date().timeIntervalSince1970)
        let count = try await MarkdownConverter.importDevotionalsFromMarkdown(markdown, moduleId: "journal", store: store)
        XCTAssertEqual(count, 2)
        XCTAssertEqual(passes(store), 1)
        let rows = try await library(store)
        XCTAssertEqual(Set(rows.map { "\($0.title): \($0.content)" }), ["First: One.", "Second: Two."])
        let ledger = try await store.database.phone.library.personalDeletionLedger()
        for row in rows {
            let second = try XCTUnwrap(row.lastModified).timeIntervalSince1970
            XCTAssertGreaterThanOrEqual(second, TimeInterval(before))
            let presence = try XCTUnwrap(ledger.entry(.devotional, row.id)?.presentSince)
            XCTAssertGreaterThanOrEqual(presence, Int64(second) * 1_000)
        }
        let exported = try await MarkdownConverter.exportDevotionalsToMarkdown(moduleId: "journal", store: store)
        XCTAssertEqual(exported, markdown)
    }

    @MainActor func testResetRecordsEachDeletionHereOffMainAndKeepsModule() async throws {
        var store = try await moved(row("a"), row("b"))
        let threads = OSAllocatedUnfairLock(initialState: [Bool]())
        store.beforeWrite = { threads.withLock { $0.append(Thread.isMainThread) } }
        try await store.reset(moduleId: "journal")
        XCTAssertEqual(threads.withLock { $0 }, [false])
        let core = store.database.phone.library
        let module = try await core.editableModule(id: "journal")
        XCTAssertEqual(module?.name, "Journal")
        let rows = try await library(store)
        XCTAssertEqual(rows, [])
        for id in ["a", "b"] {
            let deletion = try await core.writingDeletion(id: id)
            XCTAssertNotNil(deletion?.deletedAt)
            let outcome = try await store.saveHeld(draft(id: id), moduleId: "journal", over: 42)
            XCTAssertEqual(outcome, .notStored)
        }
    }

    @MainActor func testOpenWaitsForWholeWriting() async throws {
        var store = try await moved()
        let rich = Devotional(meta: DevotionalMeta(id: "a", title: "Full"), summary: .plain("Summary"),
                              footnotes: [DevotionalFootnote(id: "one", content: .plain("Note"))],
                              markdownContent: "Body")
        try await store.saveNew(rich, moduleId: "journal", publishing: false)
        let list = try await store.list(moduleId: "journal", sort: .titleAZ)
        let row = try XCTUnwrap(list.writings.first)
        XCTAssertNil(row.footnotes)
        let events = OSAllocatedUnfairLock(initialState: [String]())
        store.afterRead = { events.withLock { $0.append("read") } }
        func show(_ linked: LinkedWriting) {
            events.withLock { $0.append(linked.devotional.footnotesText ?? "row") }
        }
        await DevotionalPickerView.open(row, in: "journal", store: store,
                                        missing: { XCTFail() }, failed: { XCTFail("\($0)") }, show: show)
        XCTAssertEqual(events.withLock { $0 }, ["read", "[^one]: Note"])
    }

    @MainActor func testMissingWritingRefreshesWithoutOpeningListCopy() async throws {
        let store = try await moved()
        var refreshed = false
        await DevotionalPickerView.open(draft(), in: "journal", store: store,
                                        missing: { refreshed = true }, failed: { XCTFail("\($0)") },
                                        show: { _ in XCTFail("Opened the list copy") })
        XCTAssertTrue(refreshed)
    }

    @MainActor func testFailedWritingReadReportsErrorWithoutOpeningListCopy() async throws {
        let store = try await moved()
        try spoil(store)
        var failure: Error?
        await DevotionalPickerView.open(draft(), in: "journal", store: store,
                                        missing: { XCTFail() }, failed: { failure = $0 },
                                        show: { _ in XCTFail("Opened the list copy") })
        XCTAssertTrue(failure is GRDB.DatabaseError)
    }

    @discardableResult
    private func pending(_ ids: [String], in store: WritingStore) throws -> [DevotionalConflict] {
        let conflicts = try ids.map { id in
            let local = draft("Here \(id)", id: id)
            try store.database.saveDevotionalEntry(DevotionalEntry(from: local, moduleId: "journal"))
            return DevotionalConflict(id: id, localEntry: local, cloudEntry: draft("There \(id)", id: id))
        }
        try store.database.replacePendingModuleConflicts(moduleId: "journal", type: .devotional,
                                                         conflicts: conflicts, key: { $0.id })
        return conflicts
    }

    /// A writing here and another device's copy of it, for each.
    @discardableResult
    @concurrent private func disagree(_ ids: [String], in store: WritingStore) async throws -> [DevotionalConflict] {
        for id in ids {
            try await arrive("Text of Here \(id)", 42, id: id, title: "Here \(id)", in: store)
            try await setAside(store, id: id, title: "There \(id)")
        }
        return try await store.conflicts(droppingSettled: false)?.conflicts ?? []
    }

    @concurrent private func setAside(
        _ store: WritingStore, id: String = "abc", module: String = "journal",
        title: String = "Other", picture: Bool = false
    ) async throws {
        let library = store.database.phone.library
        let incoming = LampDevotional(
            id: id, moduleID: module, moduleName: module, title: title,
            content: picture ? "Other ![Sun](lamp-media://abc/sun.png)" : "Other words",
            mediaJSON: picture ? #"[{"id":"lamp-media://abc/sun.png","filename":"sun.png"}]"# : nil,
            created: Date(timeIntervalSince1970: 1), lastModified: Date(timeIntervalSince1970: 43)
        )
        let db = try DatabaseQueue(path: library.rootURL.appendingPathComponent("UserData.sqlite").path)
        let payload = try LampSyncConflictPayload.encode(incoming)
        try await db.write {
            try $0.execute(sql: """
                INSERT OR REPLACE INTO sync_conflicts(kind, id, detected, payload_json)
                VALUES ('devotional', ?, 100, ?)
                """, arguments: [id, payload])
        }
        try db.close()
    }

    private func pair(_ store: WritingStore) async throws -> DevotionalConflict {
        let list = try await store.conflicts(droppingSettled: true)
        return try XCTUnwrap(list?.conflicts.first)
    }

    @MainActor private func choose(
        _ choice: DevotionalConflictResolution, for pair: DevotionalConflict, in store: WritingStore
    ) async throws -> [DevotionalConflict] {
        let manager = store.manager
        manager.resolveDevotionalConflict(pair, resolution: choice)
        try await manager.conflictTask?.value
        return manager.pendingDevotionalConflicts
    }

    func testReadingWritingConflictsSweepsOnlyWhenRequested() async throws {
        let store = try await claimedStore()
        try await setAside(store, id: "missing")
        try await setAside(store)
        let root = store.database.phone.library.rootURL
        let db = try DatabaseQueue(path: root.appendingPathComponent("UserData.sqlite").path)
        defer { try? db.close() }
        for drop in [false, true] {
            let list = try await store.conflicts(droppingSettled: drop)
            XCTAssertEqual(list?.conflicts.map(\.id), ["abc"])
            let ids = try await db.read { try String.fetchAll($0, sql: "SELECT id FROM sync_conflicts ORDER BY id") }
            XCTAssertEqual(ids, drop ? ["abc"] : ["abc", "missing"])
        }
    }

    func testLibraryChoicesGroupByModuleAndPublishOnlyTheLast() async throws {
        for choice in [DevotionalConflictResolution.keepLocal, .keepCloud, .keepBoth, .dismiss] {
            let store = try await claimedStore()
            let library = store.database.phone.library
            for (id, module) in [("xyz", "journal"), ("mine", LampPersonalModule.writing.id)] {
                try await library.savePersonalDevotional(
                    WritingStore.libraryWriting(draft(id: id), moduleId: module, moduleName: module),
                    preserveLastModified: true
                )
                try await setAside(store, id: id, module: module)
            }
            try await setAside(store)
            let manager = try XCTUnwrap(store.manager as? FixtureManager)
            try await manager.reloadPendingModuleConflicts()
            let shown = await MainActor.run { manager.pendingDevotionalConflicts }
            XCTAssertEqual(shown.map(\.id), ["abc", "xyz"])
            let first = try XCTUnwrap(shown.first)
            let decoded = try JSONDecoder().decode(DevotionalConflict.self, from: JSONEncoder().encode(first))
            XCTAssertNil(decoded.libraryCopies)
            XCTAssertNil(decoded.libraryID)
            let remaining = try await choose(choice, for: first, in: store)
            XCTAssertEqual(remaining.map(\.id), ["xyz"])
            XCTAssertEqual(manager.passes.withLock { $0 }, 0)
            let next = try await choose(.keepLocal, for: XCTUnwrap(remaining.first), in: store)
            XCTAssertEqual(next.map(\.id), ["mine"])
            XCTAssertEqual(manager.passes.withLock { $0 }, 1)
            let rows = try await library.devotionals(moduleID: "journal")
            let kept = try XCTUnwrap(rows.first { $0.id == "abc" })
            XCTAssertEqual(kept.title, choice == .keepCloud ? "Other" : "Held")
            if choice == .dismiss { XCTAssertEqual(kept.lastModified?.timeIntervalSince1970, 42) }
            else { XCTAssertGreaterThan(try XCTUnwrap(kept.lastModified).timeIntervalSince1970, 43) }
            XCTAssertEqual(rows.count, choice == .keepBoth ? 3 : 2)
            if choice == .keepBoth { XCTAssertTrue(rows.contains { $0.title == "[From other device] Other" }) }
        }
    }

    func testReplacedWritingChoiceAndDismissReturnFalseAndReload() async throws {
        for choice in [DevotionalConflictResolution.keepCloud, .dismiss] {
            let store = try await claimedStore()
            try await setAside(store)
            try await store.manager.reloadPendingModuleConflicts()
            let shown = try await pair(store)
            try await setAside(store, title: "Replacement")
            let settled = try await store.resolve(shown, in: "journal", keeping: choice)
            XCTAssertFalse(settled)
            let refreshed = try await choose(choice, for: shown, in: store)
            XCTAssertEqual(refreshed.map(\.cloudEntry.meta.title), ["Replacement"])
            let held = try await store.database.phone.library.heldWriting(id: "abc")
            XCTAssertEqual(held?.title, "Held")
            XCTAssertEqual((store.manager as? FixtureManager)?.passes.withLock { $0 }, 0)
        }
    }

    func testKeepBothRestartsWithOneCopyAndItsOwnPictures() async throws {
        let store = try await claimedStore()
        try await setAside(store, picture: true)
        let shown = try await pair(store)
        let library = store.database.phone.library
        try store.ensureMediaFolder(writingId: "abc", moduleId: "journal")
        let source = try store.mediaFolder(writingId: "abc", moduleId: "journal").appendingPathComponent("sun.png")
        try Data([1, 2]).write(to: source)
        let settled = try await store.resolve(shown, in: "journal", keeping: .keepBoth)
        XCTAssertTrue(settled)
        // Reopen at the first point where the phone could be killed after the write.
        let reopened = LampLibrary(rootURL: library.rootURL)
        let pairs = try await reopened.pendingSyncConflictPairs(kind: .devotional)
        XCTAssertTrue(pairs.isEmpty)
        let rows = try await reopened.devotionals(moduleID: "journal")
        XCTAssertEqual(rows.count, 2)
        let copy = try XCTUnwrap(rows.first { $0.id != "abc" })
        XCTAssertEqual(copy.title, "[From other device] Other")
        XCTAssertEqual(copy.content, "Other ![Sun](lamp-media://\(copy.id)/sun.png)")
        XCTAssertTrue(copy.mediaJSON?.contains("lamp-media://\(copy.id)/sun.png") == true)
        let target = try store.mediaFolder(writingId: copy.id, moduleId: "journal").appendingPathComponent("sun.png")
        XCTAssertEqual(try Data(contentsOf: target), try Data(contentsOf: source))
        let again = try await store.resolve(shown, in: "journal", keeping: .keepBoth)
        XCTAssertFalse(again)
        let after = try await library.devotionals(moduleID: "journal")
        XCTAssertEqual(after, rows)
    }

    func testKeepBothRollsBackIfRemovingThePairFails() async throws {
        let store = try await claimedStore()
        try await setAside(store)
        let shown = try await pair(store)
        let library = store.database.phone.library
        let db = try DatabaseQueue(path: library.rootURL.appendingPathComponent("UserData.sqlite").path)
        try await db.write {
            try $0.execute(sql: """
                CREATE TRIGGER refuse_discard BEFORE DELETE ON sync_conflicts
                BEGIN SELECT RAISE(ABORT, 'keep the conflict'); END
                """)
        }
        try db.close()
        do {
            _ = try await store.resolve(shown, in: "journal", keeping: .keepBoth)
            XCTFail("Expected the write to roll back")
        } catch is GRDB.DatabaseError {}
        let rows = try await library.devotionals(moduleID: "journal")
        XCTAssertEqual(rows.map(\.title), ["Held"])
        XCTAssertEqual(rows.first?.lastModified?.timeIntervalSince1970, 42)
        let pending = try await pair(store)
        XCTAssertEqual(pending.libraryCopies, shown.libraryCopies)
    }

    func testKeepBothMissingPictureExplainsRetryAndKeepsPair() async throws {
        let store = try await claimedStore()
        try await setAside(store, picture: true)
        try await store.manager.reloadPendingModuleConflicts()
        let shown = try await pair(store)
        let refreshed = try await choose(.keepBoth, for: shown, in: store)
        let error = await MainActor.run { store.manager.writingConflictError }
        XCTAssertEqual(error, "A picture in the other copy hasn't arrived on this device yet. Sync, then try again.")
        XCTAssertEqual(refreshed.first?.libraryCopies, shown.libraryCopies)
        let rows = try await store.database.phone.library.heldWritingIDs()
        XCTAssertEqual(rows, ["abc"])
        let rest = try await choose(.keepLocal, for: shown, in: store)
        XCTAssertTrue(rest.isEmpty)
    }

    func testMissingPictureNamesTheRefusedWritingAmongSeveral() async throws {
        let store = try await claimedStore()
        try await setAside(store, picture: true)
        try await store.database.phone.library.savePersonalDevotional(
            WritingStore.libraryWriting(draft(id: "xyz"), moduleId: "journal", moduleName: "Journal")
        )
        try await setAside(store, id: "xyz")
        try await store.manager.reloadPendingModuleConflicts()
        let shown = try await pair(store)
        let remaining = try await choose(.keepBoth, for: shown, in: store)
        XCTAssertEqual(remaining.count, 2)
        let error = await MainActor.run { store.manager.writingConflictError }
        XCTAssertTrue(error?.contains("“Held”") == true)
    }

    func testResolvingAnotherPairPreservesTheFirstRefusal() async throws {
        let store = try await claimedStore()
        try await setAside(store, picture: true)
        try await store.database.phone.library.savePersonalDevotional(
            WritingStore.libraryWriting(draft(id: "xyz"), moduleId: "journal", moduleName: "Journal")
        )
        try await setAside(store, id: "xyz")
        try await store.manager.reloadPendingModuleConflicts()
        let shown = try await pair(store)
        let remaining = try await choose(.keepBoth, for: shown, in: store)
        let next = try XCTUnwrap(remaining.first { $0.id == "xyz" })
        let pending = try await choose(.keepLocal, for: next, in: store)
        XCTAssertEqual(pending.map(\.id), ["abc"])
        let error = await MainActor.run { store.manager.writingConflictError }
        XCTAssertEqual(error, "A picture in the other copy hasn't arrived on this device yet. Sync, then try again.")
    }

    func testLibraryConflictRowsKeepUnicodeTwinsSeparate() async throws {
        let store = try await claimedStore()
        let library = store.database.phone.library
        for id in ["Café", "Cafe\u{301}"] {
            try await library.savePersonalDevotional(
                WritingStore.libraryWriting(draft(id: id), moduleId: "journal", moduleName: "Journal")
            )
            try await setAside(store, id: id)
        }
        let list = try await store.conflicts(droppingSettled: true)
        let rows = try XCTUnwrap(list?.conflicts)
        XCTAssertEqual(Set(rows.map(\.listID)).count, 2)
        XCTAssertEqual(rows.map { LampExactID($0.id) }, ["Cafe\u{301}", "Café"].map(LampExactID.init))
    }

    func testChoiceAfterLocalWritingDisappearsOnlyClearsPair() async throws {
        let store = try await claimedStore()
        try await setAside(store)
        let shown = try await pair(store)
        let library = store.database.phone.library
        try await library.deleteEditableModuleWriting(moduleID: "journal", id: "abc")
        let last = try await store.resolve(shown, in: "journal", keeping: .keepCloud)
        XCTAssertFalse(last)
        let ids = try await library.heldWritingIDs()
        XCTAssertTrue(ids.isEmpty)
        let db = try DatabaseQueue(path: library.rootURL.appendingPathComponent("UserData.sqlite").path)
        let count = try await db.read { try Int.fetchOne($0, sql: "SELECT COUNT(*) FROM sync_conflicts") }
        try db.close()
        XCTAssertEqual(count, 0)
    }

    func testFailedCountAfterCommitUsesSheetForPublication() async throws {
        for lastShown in [false, true] {
            var store = try await claimedStore()
            try await setAside(store)
            let shown = try await pair(store)
            store.hasPendingWriting = { _, _ in throw CocoaError(.fileReadUnknown) }
            let publish = try await store.resolve(shown, in: "journal", keeping: .keepCloud, lastShown: lastShown)
            XCTAssertEqual(publish, lastShown)
            let held = try await store.database.phone.library.heldWriting(id: "abc")
            XCTAssertEqual(held?.title, "Other")
        }
    }

    func testReloadClearsRefusalFromReplacedPair() async throws {
        let store = try await claimedStore()
        try await setAside(store, picture: true)
        try await store.manager.reloadPendingModuleConflicts()
        let shown = try await pair(store)
        _ = try await choose(.keepBoth, for: shown, in: store)
        let first = await MainActor.run { store.manager.writingConflictError }
        XCTAssertNotNil(first)
        try await setAside(store, title: "Replacement")
        try await store.manager.reloadPendingModuleConflicts()
        let after = await MainActor.run { store.manager.writingConflictError }
        XCTAssertNil(after)
    }

    func testWritingConflictsMatchFirstPendingModule() async throws {
        let store = try await moved()
        try await disagree(["z", "a"], in: store)
        let result = try await store.conflicts(droppingSettled: false)
        let list = try XCTUnwrap(result)
        XCTAssertEqual(list.moduleId, "journal")
        XCTAssertEqual(list.conflicts.map(\.id), ["a", "z"])
        func said(_ side: KeyPath<DevotionalConflict, Devotional>) -> [String] {
            list.conflicts.map { $0[keyPath: side] }.map { "\($0.meta.title), \($0.markdownContent ?? ""), \($0.meta.lastModified ?? 0)" }
        }
        XCTAssertEqual(said(\.localEntry), ["Here a, Text of Here a, 42", "Here z, Text of Here z, 42"])
        XCTAssertEqual(said(\.cloudEntry), ["There a, Other words, 43", "There z, Other words, 43"])
    }

    @MainActor func testStaleChoiceLeavesNewConflictAndWritingUntouched() async throws {
        let store = try await moved(), manager = store.manager
        let old = try await disagree(["a"], in: store)[0]
        try await manager.reloadPendingModuleConflicts()
        let before = try await library(store)
        XCTAssertEqual(before.map(\.title), ["Here a"])
        try await setAside(store, id: "a", title: "New cloud")

        manager.resolveDevotionalConflict(old, resolution: .keepCloud)
        try await manager.conflictTask?.value
        let after = try await library(store)
        XCTAssertEqual(after, before)
        XCTAssertEqual(manager.pendingDevotionalConflicts.map(\.cloudEntry.meta.title), ["New cloud"])
        XCTAssertEqual(passes(store), 0)
    }

    @MainActor func testEachChoicePublishesOnLastConflictAndCannotBeRepeated() async throws {
        for choice in [DevotionalConflictResolution.keepLocal, .keepCloud, .keepBoth] {
            let store = try await moved(), manager = store.manager
            let conflicts = try await disagree(["a", "b"], in: store)
            try await manager.reloadPendingModuleConflicts()
            manager.resolveDevotionalConflict(conflicts[0], resolution: choice)
            try await manager.conflictTask?.value
            XCTAssertEqual(passes(store), 0)
            XCTAssertEqual(manager.pendingDevotionalConflicts.map(\.id), ["b"])
            manager.resolveDevotionalConflict(conflicts[1], resolution: choice)
            try await manager.conflictTask?.value
            XCTAssertTrue(manager.pendingDevotionalConflicts.isEmpty)
            XCTAssertEqual(passes(store), 1)
            let rows = try await library(store)
            for id in ["a", "b"] {
                let original = try XCTUnwrap(rows.first { $0.id == id })
                XCTAssertEqual(original.title, choice == .keepCloud ? "There \(id)" : "Here \(id)")
                XCTAssertGreaterThan(try XCTUnwrap(original.lastModified), Date(timeIntervalSince1970: 43))
                if choice == .keepBoth {
                    XCTAssertTrue(rows.contains { $0.title == "[From other device] There \(id)" })
                }
            }
            XCTAssertEqual(rows.count, choice == .keepBoth ? 4 : 2)
            let again = try await store.resolve(conflicts[1], in: "journal", keeping: .keepBoth)
            XCTAssertFalse(again)
            let after = try await library(store)
            XCTAssertEqual(after, rows)
            XCTAssertEqual(passes(store), 1)
        }
    }

    @MainActor func testRefusedChoiceReturnsAfterImmediateRemoval() async throws {
        let store = try await moved(), manager = store.manager
        let conflict = try await disagree(["a"], in: store)[0]
        try await manager.reloadPendingModuleConflicts()
        try await file(of: store).write {
            try $0.execute(sql: """
                CREATE TRIGGER refuse BEFORE DELETE ON sync_conflicts BEGIN SELECT RAISE(ABORT, 'keep the conflict'); END
                """)
        }
        manager.resolveDevotionalConflict(conflict, resolution: .keepLocal)
        XCTAssertTrue(manager.pendingDevotionalConflicts.isEmpty)
        try await manager.conflictTask?.value
        XCTAssertEqual(manager.pendingDevotionalConflicts.map(\.id), ["a"])
    }

    @MainActor func testResolveAllFollowsListOrder() async throws {
        let store = try await moved(), manager = store.manager
        try await disagree(["c", "a", "b"], in: store)
        let held = try file(of: store)
        try await held.write { db in
            try db.execute(sql: """
                CREATE TABLE choices (id TEXT);
                CREATE TRIGGER choice AFTER DELETE ON sync_conflicts
                BEGIN INSERT INTO choices VALUES (OLD.id); END;
                """)
        }
        try await manager.reloadPendingModuleConflicts()
        let order = manager.pendingDevotionalConflicts.map(\.id)
        XCTAssertEqual(order, ["a", "b", "c"])
        manager.resolveAllDevotionalConflicts(resolution: .keepCloud)
        XCTAssertTrue(manager.pendingDevotionalConflicts.isEmpty)
        try await manager.conflictTask?.value
        let choices = try await held.read { try String.fetchAll($0, sql: "SELECT id FROM choices ORDER BY rowid") }
        XCTAssertEqual(choices, order)
    }

    @MainActor func testOneUnreadableConflictListStillPublishesTheOther() async throws {
        for failed in [ModuleType.notes, .devotional] {
            let store = try await moved(), database = store.database, library = database.phone.library
            try database.write { try database.recordClaim(.notes, in: $0) }
            let manager = store.manager
            try await disagree(["a"], in: store)
            func note(_ text: String, _ time: TimeInterval) -> LampVerseNote {
                .init(id: "personal-notes:1001001", reference: 1_001_001, content: text, lastModified: Date(timeIntervalSince1970: time))
            }
            try await library.saveVerseNote(note("Here", 1), preserveLastModified: true)
            let file = database.documentsURL.appendingPathComponent("notes.lamp")
            try LampPersonalNotesFile.archive([note("There", 2)], moduleID: "notes").write(to: file)
            let result = try await library.setAsideSyncConflicts(from: file)
            XCTAssertEqual(result.setAside, ["personal-notes:1001001"])
            // A column that no whole row can be read with.
            let table = failed == .notes ? "personal_notes" : "personal_devotionals"
            try await self.file(of: store).write {
                try $0.execute(sql: "ALTER TABLE \(table) ADD COLUMN lost GENERATED ALWAYS AS (json('lost')) VIRTUAL")
            }
            do {
                try await manager.reloadPendingModuleConflicts()
                XCTFail("Expected a failed read of \(failed)")
            } catch is GRDB.DatabaseError {}
            XCTAssertEqual(manager.pendingConflicts.map(\.id), failed == .notes ? [] : ["1001001"])
            XCTAssertEqual(manager.pendingDevotionalConflicts.map(\.id), failed == .devotional ? [] : ["a"])
        }
    }

    @MainActor func testLoadWaitsForAutosaveAndTheSaveAsTheViewGoes() async throws {
        guard #available(iOS 26, *) else { throw XCTSkip("Task.immediate needs iOS 26") }
        let ahead = 4_000_000_000
        var fixture = try await moved(row("abc", second: ahead))
        let started = AsyncStream<Void>.makeStream()
        let gate = AsyncStream<Void>.makeStream()
        let events = OSAllocatedUnfairLock(initialState: [String]())
        fixture.beforeWrite = {
            let first = events.withLock { log in
                log.append("write")
                return log.count == 1
            }
            if first {
                started.continuation.finish()
                for await _ in gate.stream {}
            }
        }
        fixture.afterRead = { events.withLock { $0.append("load") } }
        let store = fixture
        let line = WritingSaveLine()
        var live = draft("First")
        let text = try XCTUnwrap(live.markdownContent)
        let first = Task.immediate {
            await line.run {
                defer { started.continuation.finish() }
                let edit = WritingSaveLine.Edit(writing: live, markdown: text)
                let result = try? await line.saveHeld(
                    edit, moduleId: "journal", over: line.base(over: ahead),
                    snapshot: line.takeSnapshot(), store: store
                )
                guard case .saved(let revision) = result else { return .failed }
                // The title changed while saving, with identical Markdown.
                XCTAssertNotEqual(edit, .init(writing: live, markdown: text))
                events.withLock { $0.append(edit.writing.meta.title) }
                return .saved(revision)
            }
        }
        for await _ in started.stream {}
        XCTAssertTrue(line.isBusy)
        let load = Task.immediate { await line.load(id: "abc", moduleId: "journal", store: store) }
        // Disappearance cancels the autosave's caller and synchronously
        // queues a value snapshot without waiting for either write.
        first.cancel()
        live.meta.title = "Last"
        let last = live
        let leaving = line.enqueueLeaving(over: ahead, text: text, carry: nil) { base, _, _ in
            guard case .saved(let revision) = try? await store.saveHeld(last, moduleId: "journal", over: base)
            else { return .failed }
            events.withLock { $0.append(last.meta.title) }
            return .saved(revision)
        }
        XCTAssertEqual(events.withLock { $0 }, ["write"])
        gate.continuation.finish()

        let initial = await first.value
        let final = await leaving.value
        let loaded = await load.value
        XCTAssertEqual(initial, .saved(ahead + 1))
        XCTAssertEqual(final, .saved(ahead + 2))
        XCTAssertEqual(line.storedRevision, ahead + 2)
        XCTAssertEqual(loaded?.meta.title, "Last")
        XCTAssertEqual(loaded?.meta.lastModified, ahead + 2)
        XCTAssertEqual(events.withLock { $0 }, ["write", "First", "write", "Last", "load"])
        XCTAssertFalse(line.isBusy)
    }

    @MainActor func testLoadRepeatsWhenASaveFinishesDuringItsRead() async throws {
        var fixture = try await moved(row("abc"))
        let started = AsyncStream<Void>.makeStream()
        let gate = AsyncStream<Void>.makeStream()
        let reads = OSAllocatedUnfairLock(initialState: 0)
        fixture.afterRead = {
            let first = reads.withLock { count in
                count += 1
                return count == 1
            }
            if first {
                started.continuation.finish()
                for await _ in gate.stream {}
            }
        }
        let store = fixture
        let line = WritingSaveLine()
        let load = Task {
            defer { started.continuation.finish() }
            return await line.load(id: "abc", moduleId: "journal", store: store)
        }
        for await _ in started.stream {}
        let edit = WritingSaveLine.Edit(writing: draft(), markdown: "Text of Edited")
        let saved = await line.run {
            let result = try? await line.saveHeld(
                edit, moduleId: "journal", over: 42, snapshot: line.takeSnapshot(), store: store
            )
            guard case .saved(let second) = result else { return .failed }
            return .saved(second)
        }
        gate.continuation.finish()
        let loaded = await load.value
        XCTAssertEqual(reads.withLock { $0 }, 2)
        XCTAssertEqual(loaded?.meta.title, "Edited")
        XCTAssertEqual(saved, loaded?.meta.lastModified.map { .saved($0) })
    }
    // MARK: Before writing has moved

    /// A store whose writing hasn't moved: a collection's row and My
    /// Writing's, a conflict, a picture and a document, as they'd move from.
    @concurrent private func unmoved() async throws -> WritingStore {
        let database = try UserModulesFixture.empty(in: self)
        for (id, name) in [("journal", "Journal"), (WritingCollection.id, "My Writing")] {
            try database.saveModule(Module(id: id, type: .devotional, name: name, filePath: "\(id).lamp", isEditable: true))
        }
        var held = row("abc", title: "Held", content: "Text of Held"), mine = row("mine", title: "Mine", content: "Text of Mine")
        held.mediaJson = Self.sun
        mine.moduleId = WritingCollection.id
        try database.write { [held, mine] db in
            try held.insert(db)
            try mine.insert(db)
        }
        for (folder, name, words) in [("WritingMedia/journal/abc", "sun.png", "A picture"), ("WritingDocuments/abc", "outline.md", "Outline")] {
            let folder = database.documentsURL.appendingPathComponent(folder)
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            try Data(words.utf8).write(to: folder.appendingPathComponent(name))
        }
        let local = try XCTUnwrap(held.toDevotional())
        try database.replacePendingModuleConflicts(moduleId: "journal", type: .devotional, conflicts: [
            DevotionalConflict(id: "abc", localEntry: local, cloudEntry: draft("There"))
        ], key: { $0.id })
        let manager = FixtureManager(database: database)
        await manager.initialConflictLoad?.value
        return WritingStore(database: database, manager: manager)
    }

    private static let sun = #"[{"id":"sun","type":"image","filename":"sun.png","mimeType":"image/png"}]"#

    /// The old store, whole.
    private func frozen(_ store: WritingStore) throws -> [[Row]] {
        try store.database.read { db in
            try ["modules", "devotional_entries", "personal_sync_ledger", "sync_pending_module_conflicts",
                 "sync_pending_module_publications"].map { try Row.fetchAll(db, sql: "SELECT * FROM \($0) ORDER BY rowid") }
        }
    }

    /// Every file and folder of the store's but the old database's own.
    private func files(of store: WritingStore) throws -> [String: Data?] {
        let root = store.database.documentsURL.resolvingSymlinksInPath()
        var found: [String: Data?] = [:]
        for case let url as URL in try XCTUnwrap(FileManager.default.enumerator(at: root, includingPropertiesForKeys: nil))
        where !url.lastPathComponent.hasPrefix(store.database.fileURL.lastPathComponent) {
            found[String(url.resolvingSymlinksInPath().path.dropFirst(root.path.count))] = try? Data(contentsOf: url)
        }
        return found
    }

    private func refused(_ what: String, _ body: () async throws -> Void) async {
        do {
            try await body()
            XCTFail("\(what) was let through")
        } catch {
            XCTAssertEqual(error as? ModuleDatabase.KindNotReady, .init(kind: .devotional), what)
            XCTAssertEqual(error.localizedDescription, Self.notSetUp, what)
        }
    }

    private struct Attempt {
        let what: String
        let act: @MainActor () async throws -> Void
        init(_ what: String, _ act: @escaping @MainActor () async throws -> Void) { (self.what, self.act) = (what, act) }
    }

    /// Everything that saves writing or a file beside it, and could wait to.
    @MainActor private func saves(_ store: WritingStore, importing file: URL) async throws -> [Attempt] {
        let database = store.database, manager = store.manager
        let module = Module(id: "journal", type: .devotional, name: "New", filePath: "journal.lamp", isEditable: true)
        var mine = module, fresh = module
        mine.id = WritingCollection.id
        fresh.id = "fresh"
        let draft = draft(), new = self.draft("New", id: "new")
        let conflict = DevotionalConflict(id: "abc", localEntry: draft, cloudEntry: self.draft("There"))
        let opened = WritingDocumentContents(Data("Outline".utf8), beside: "abc")
        let source = try XCTUnwrap(opened.decoded)
        let markdown = "# Journal\n\n---\n\n## First\n\nOne.\n\n---\n\n"
        // Planned while it could be: writing went back to waiting since.
        let planned = try await WritingImporter.plan([file], in: moved())
        return [
            .init("An edit") { _ = try await store.saveHeld(draft, moduleId: "journal", over: 42) },
            .init("My Writing's") { _ = try await store.saveHeld(self.draft(id: "mine"), moduleId: WritingCollection.id, over: 42) },
            .init("A kept copy") { _ = try await store.saveKeptCopy(draft, moduleId: "journal", over: 42) },
            .init("A new one") { _ = try await store.saveNew(new, moduleId: WritingCollection.id) },
            .init("One put back") {
                _ = try await store.putBack(draft, moduleId: "journal", over: 42, openedAfter: 0, since: database.personalWrites.count)
            },
            .init("A draft brought back") {
                _ = try await store.recover(
                    draft, moduleId: "journal", over: 42, openedAfter: 0, after: LampLibraryError.moduleNotFound("journal"),
                    reserving: { _ in true }
                )
            },
            .init("A deletion") { try await store.delete(id: "abc", moduleId: "journal") },
            .init("Every writing deleted") { try await store.reset(moduleId: "journal") },
            .init("Every writing deleted from the list") { try await ModuleReset(module: mine, since: 0).perform(in: database, manager: manager) },
            .init("A choice of copy") { _ = try await store.resolve(conflict, in: "journal", keeping: .keepBoth) },
            .init("A new module") { _ = try await store.createModule(fresh) },
            .init("A new module from a form") { _ = try await NewModule(module: fresh, since: 0).perform(in: database, manager: manager) },
            .init("A rename") { try await store.updateModule(module) },
            .init("A rename in the list") { try await ModuleMetadataEdit(module: module, since: 0).save(module, in: database, manager: manager) },
            .init("Markdown") {
                _ = try await MarkdownConverter.importDevotionalsFromMarkdown(markdown, moduleId: "journal", store: store)
            },
            .init("A shared file") { _ = try await DevotionalSharingManager.shared.importAndSave(file, store: store) },
            .init("A plan of an import") { _ = try await WritingImporter.plan([file], in: store) },
            .init("An import") {
                _ = try await WritingImporter.apply(
                    planned, selecting: Set(planned.plan.items.map(\.id)), into: WritingCollection.id, in: store
                )
            },
            .init("A document") {
                _ = try await WritingDocuments.save("Typed", writingID: "abc", name: "outline.md", opened: opened, store: store)
            },
            .init("A new document") {
                _ = try await WritingDocuments.save("Typed", writingID: "abc", name: "notes.md", opened: nil, store: store)
            },
            .init("A document restored") {
                _ = try await WritingDocuments.saveRestored(
                    "Before", writingID: "abc", name: "outline.md", opened: opened, plan: .init(edits: []), base: "Outline", known: [],
                    store: store
                )
            },
            .init("A document's copy") {
                _ = try await WritingDocuments.saveAsCopy("Typed", writingID: "abc", of: "outline.md", source: source, store: store)
            },
            .init("A document deleted") {
                _ = try await WritingDocuments.delete(writingID: "abc", name: "outline.md", seen: opened.bytes, store: store)
            },
        ]
    }

    @MainActor private func importedFile() throws -> URL {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: folder) }
        let file = folder.appendingPathComponent("Imported.md")
        try Data("# Imported\n\nNew words.".utf8).write(to: file)
        return file
    }

    /// The old rows stay as they are, for the move, and nothing is put in a
    /// library they haven't moved to.
    @MainActor func testEveryUseOfWritingYetToMoveIsRefusedAndChangesNothing() async throws {
        let store = try await unmoved(), database = store.database, door = database.personalWrites
        let file = try importedFile(), saves = try await saves(store, importing: file)
        // A shared writing with a picture, whose folder is made before its row.
        let ready = try await claimedStore()
        let sun = DevotionalMediaReference(id: "sun", type: .image, filename: "sun.png", mimeType: "image/png")
        try ready.ensureMediaFolder(writingId: "abc", moduleId: "journal")
        try Data("A picture".utf8).write(to: ready.mediaFolder(writingId: "abc", moduleId: "journal").appendingPathComponent("sun.png"))
        var pictured = draft()
        pictured.media = [sun]
        let bundle = try DevotionalSharingManager.shared.exportForSharing(pictured, moduleId: "journal", store: ready)
        defer { try? FileManager.default.removeItem(at: bundle) }
        let exports = file.deletingLastPathComponent().appendingPathComponent("Exports")

        let before = try frozen(store), kept = try files(of: store), count = door.count
        XCTAssertEqual(before.map(\.count), [2, 2, 0, 1, 0])
        XCTAssertEqual(kept["/WritingMedia/journal/abc/sun.png"], Data("A picture".utf8))
        XCTAssertEqual(kept["/WritingDocuments/abc/outline.md"], Data("Outline".utf8))
        func untouched(_ what: String) throws {
            XCTAssertEqual(try frozen(store), before, what)
            XCTAssertEqual(try files(of: store), kept, what)
            XCTAssertEqual([door.count, door.insideCount, door.waitingCount], [count, 0, 0], what)
            XCTAssertEqual(passes(store), 0, what)
        }
        let image = UIGraphicsImageRenderer(size: CGSize(width: 2, height: 2)).image { _ in }
        let uses = saves + [
            .init("A shared bundle") { _ = try await DevotionalSharingManager.shared.importAndSave(bundle, store: store) },
            .init("A writing") { _ = try await store.writing(id: "abc", in: "journal") },
            .init("One by its ID") { _ = try await store.held(spelled: "ABC") },
            .init("The library's own") { _ = try await store.heldWriting(spelled: "abc") },
            .init("Its time") { _ = try await store.storedSecond(id: "abc") },
            .init("Whether it can be edited") { _ = try await store.canEdit(moduleId: "journal") },
            .init("Whether My Writing can") { _ = try await store.canEdit(moduleId: WritingCollection.id) },
            .init("An editor") { _ = try await store.editorAccess(moduleId: "journal") },
            .init("The titles") { _ = try await store.titles() },
            .init("The times") { _ = try await store.modificationDates() },
            .init("The list") { _ = try await store.list(moduleId: "journal", sort: .titleAZ) },
            .init("Every writing") { _ = try await store.all(moduleId: "journal") },
            .init("Every writing, held") { _ = try await store.allHeld(moduleId: "journal") },
            .init("The categories") { _ = try await store.usedCategories() },
            .init("Publishing") { try await store.publish(moduleId: "journal") },
            .init("An export") { _ = try await MarkdownConverter.exportDevotionalsToMarkdown(moduleId: "journal", store: store) },
            .init("A folder export") { _ = try await DevotionalImportExportManager.shared.exportRows(moduleId: "journal", store: store) },
            .init("One writing exported") {
                _ = try DevotionalImportExportManager.shared.exportDevotional(pictured, moduleId: "journal", to: exports, store: store)
            },
            .init("One writing exported to the person's folder") {
                _ = try await DevotionalImportExportManager.shared.exportDevotional(pictured, moduleId: "journal", store: store)
            },
            .init("Every writing exported") {
                _ = try await DevotionalImportExportManager.shared.exportAllDevotionals(moduleId: "journal", store: store)
            },
            .init("Every writing in one file") {
                _ = try await DevotionalImportExportManager.shared.exportAllToSingleFile(moduleId: "journal", store: store)
            },
            .init("One shared") { _ = try DevotionalSharingManager.shared.exportForSharing(pictured, moduleId: "journal", store: store) },
            .init("A picture's folder") { _ = try store.mediaFolder(writingId: "abc", moduleId: "journal") },
            .init("The folder made") { try store.ensureMediaFolder(writingId: "new", moduleId: "journal") },
            .init("A picture's file") { _ = try store.mediaURL(for: sun, writingId: "abc", moduleId: "journal") },
            .init("A picture") { _ = try store.saveImage(image, id: "new", writingId: "abc", moduleId: "journal") },
            .init("A recording") { _ = try store.saveAudio(from: file, id: "new", writingId: "abc", moduleId: "journal") },
            .init("The pictures a copy takes") {
                _ = try database.personalWrites.now { try store.sourceFolder(for: pictured, moduleId: "journal", in: $0) }
            },
            .init("A module deleted") {
                try await ModuleDeletion(type: .devotional, moduleID: "journal", name: "Journal").perform(in: database, removed: { _ in })
            },
        ]
        for use in uses {
            await refused(use.what, use.act)
            try untouched(use.what)
        }

        // What only decorates a screen shows nothing.
        let modules = try await store.modules()
        XCTAssertEqual(modules.map(\.id), [])
        let copy = await DevotionalView.keepAsCopy(
            .init(writing: draft(), markdown: "Typed"), moduleId: "journal", store: store, since: count
        )
        XCTAssertNil(copy)
        let fault = try await store.pictureFault(writingId: "abc", moduleId: "journal")
        XCTAssertNil(fault)
        let waiting = await store.isWaiting(writingId: "abc", moduleId: "journal")
        XCTAssertFalse(waiting)
        let linked = await LinkedWriting.load(id: "abc", store: store)
        XCTAssertNil(linked)
        let unsent = await LibrarySyncPass.hasUnsentWriting(
            "abc", inModule: "journal", source: "https://library.test/", database: database
        )
        XCTAssertFalse(unsent)
        try untouched("What is drawn")
    }

    /// The folder for imports is as it was left, under either name.
    func testTheImportFolderIsLeftAloneUntilWritingHasMoved() async throws {
        let store = try await unmoved(), files = FileManager.default, suite = TemporaryDefaults()
        let root = files.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? files.removeItem(at: root) }
        let earlier = root.appendingPathComponent("Devotionals"), folder = root.appendingPathComponent("Writing")
        try files.createDirectory(at: earlier, withIntermediateDirectories: true)
        try Data("# Dropped\n\nNew words.".utf8).write(to: earlier.appendingPathComponent("Dropped.md"))
        var offered = await WritingDropFolder.pendingImport(in: folder, earlierFolder: earlier, defaults: suite.defaults, store: store)
        XCTAssertNil(offered)
        XCTAssertEqual(try files.subpathsOfDirectory(atPath: root.path).sorted(), ["Devotionals", "Devotionals/Dropped.md"])
        try await UserModulesFixture.move([.devotional], in: store.database)
        offered = await WritingDropFolder.pendingImport(in: folder, earlierFolder: earlier, defaults: suite.defaults, store: store)
        XCTAssertEqual(offered?.plan.items.map(\.title), ["Dropped"])
        XCTAssertEqual(try files.subpathsOfDirectory(atPath: root.path).sorted(), ["Writing", "Writing/Dropped.md"])
    }

    /// No conflict is offered that couldn't be settled, and there being none
    /// is no failure to print at every launch.
    @MainActor func testConflictsOfWritingYetToMoveAreNotListed() async throws {
        let store = try await unmoved(), manager = store.manager, before = try frozen(store)
        for asked in [true, false] {
            let list = try await store.conflicts(droppingSettled: asked)
            XCTAssertNil(list)
        }
        try await manager.reloadPendingModuleConflicts()
        XCTAssertEqual(manager.pendingDevotionalConflicts.map(\.id), [])
        XCTAssertNil(manager.writingConflictError)
        XCTAssertEqual(try frozen(store), before)
        XCTAssertFalse(FileManager.default.fileExists(atPath: libraryFile(store).path))

        try await UserModulesFixture.move([.devotional], in: store.database)
        try await manager.reloadPendingModuleConflicts()
        XCTAssertEqual(manager.pendingDevotionalConflicts.map(\.id), ["abc"])
        XCTAssertEqual(manager.pendingDevotionalConflicts.map(\.cloudEntry.meta.title), ["There"])
        XCTAssertEqual(manager.pendingDevotionalConflicts.map(\.localEntry.meta.title), ["Held"])
    }

    private func libraryFile(_ store: WritingStore) -> URL {
        store.database.phone.library.rootURL.appendingPathComponent("UserData.sqlite")
    }

    /// While a wipe is under way a save waits for how it ends. One that would
    /// be refused in any case is refused then, not made to wait.
    @MainActor func testASaveOfWritingYetToMoveDoesNotWaitForAWipe() async throws {
        let store = try await unmoved(), door = store.database.personalWrites
        let saves = try await saves(store, importing: importedFile())
        try await door.close()
        for save in saves {
            var over = false
            let asked = Task { await refused(save.what, save.act); over = true }
            let deadline = Date().addingTimeInterval(5)
            while !over, door.waitingCount == 0, Date() < deadline { try await Task.sleep(for: .milliseconds(5)) }
            XCTAssertEqual(door.waitingCount, 0, save.what)
            XCTAssertTrue(over, save.what)
            if !over { break }
            await asked.value
        }
        door.reopen()
    }

    /// The writing's own view, on a store that can't be read for it.
    @MainActor private func openUnmoved(_ store: WritingStore) async throws -> (Hosted, WritingSaveLine) {
        let line = WritingSaveLine(moduleId: "journal", writingID: "abc", store: store, since: store.database.personalWrites.count)
        let hosted = Hosted(HeldHost(shown: .init(), held: draft("Held"), store: store, line: line).environment(WritingSaveLine.Unstored()))
        try await hosted.eventually("the page") { await hosted.pageText() == "Text of Held" }
        return (hosted, line)
    }

    /// No editor opens on what can't be saved, and one does on the next try
    /// once writing has moved.
    @MainActor func testAWritingOpensOnATryAfterWritingHasMoved() async throws {
        let store = try await unmoved(), before = try frozen(store)
        let (hosted, line) = try await openUnmoved(store)
        defer { hosted.close() }
        _ = hosted.spoken
        try await hosted.eventually("why") { hosted.says(Self.notSetUp) }
        keepShot("writing-not-ready-to-open", of: hosted)
        XCTAssertFalse(line.access.canType)
        let takesTyping = await hosted.pageTakesTyping()
        XCTAssertEqual(takesTyping, false)
        try await hosted.tap("Retry")
        try await hosted.eventually("the answer") { hosted.says(Self.notSetUp) }
        XCTAssertFalse(line.access.canEdit)
        XCTAssertEqual(try frozen(store), before)

        try await UserModulesFixture.move([.devotional], in: store.database)
        try await hosted.tap("Retry")
        try await hosted.eventually("the editor") { line.access.canEdit && !hosted.says("setting up your writing") }
        try await startEditing(hosted, "Visual Edit")
        try await type(" Later.", in: hosted, markdown: false)
        try await hosted.eventually("the save") { try await self.text(store) == "Text of Held Later." }
        await line.drained()
    }

    // MARK: Words held as writing stops being ready

    /// Starts the old store over as the next save of `store`'s reads the
    /// library, which takes the claims from under it.
    private final class StartingOver: @unchecked Sendable {
        private let armed = OSAllocatedUnfairLock(initialState: false)
        private(set) var frozen: [[Row]] = []
        func arm() { armed.withLock { $0 = true } }
        var isArmed: Bool { armed.withLock { $0 } }
        /// Only inside a save, so that nothing the page reads by itself is
        /// what's refused.
        func strike(_ database: ModuleDatabase) {
            guard database.personalWrites.insideCount > 0, armed.withLock({ old in defer { old = false }; return old }) else { return }
            do { try database.forceResetDatabase() } catch { XCTFail("\(error)") }
        }
    }

    private enum Refused: CaseIterable { case edit, keptCopy, putBack }

    /// Each can hold the only copy of what was typed: an edit about to be
    /// saved, one about to be kept beside a newer version, and one about to
    /// be put back after another device deleted its writing. Its words stay
    /// on the page and to copy, neither store has part of them, and they're
    /// saved once writing is ready again.
    @MainActor func testWordsStayWhereverASaveIsRefused() async throws {
        for way in Refused.allCases {
            let base = try await claimedStore(), database = base.database, library = database.phone.library
            let over = StartingOver()
            var store = base
            store.afterRead = { over.strike(database) }
            let unstored = WritingSaveLine.Unstored()
            let (hosted, line) = try await openHeld(store, unstored: unstored)
            defer { hosted.close() }
            let writings = { try await self.library(base).map { "\($0.title): \($0.content)" }.sorted() }
            var expected = ["Held: Text of Held"], document: String?

            switch way {
            case .edit:
                try await startEditing(hosted, "Visual Edit")
                try await Task.detached { try database.forceResetDatabase() }.value
                try await type(" Later.", in: hosted, markdown: false)
            case .keptCopy:
                try await startEditing(hosted, "Visual Edit")
                try await arrive("Newer words", 50, in: base)
                expected = ["Held: Newer words"]
                over.arm()
                try await type(" Later.", in: hosted, markdown: false)
            case .putBack:
                try await startEditing(hosted, "Visual Edit")
                try await loseWritingElsewhere(base)
                expected = []
                over.arm()
                try await type(" Later.", in: hosted, markdown: false)
                do {
                    _ = try await WritingDocuments.save(
                        "Outline", writingID: "abc", name: "outline.md", opened: nil, store: store, beside: line, since: line.since
                    )
                    XCTFail("Not said")
                } catch { document = error.localizedDescription }
            }
            _ = hosted.spoken
            try await hosted.eventually("the notice, \(way)") { hosted.says(Self.notSetUpHolding) }
            await line.drained()
            XCTAssertFalse(over.isArmed, "\(way)")
            if way == .putBack {
                XCTAssertEqual(document, Self.notSetUpHolding)
                XCTAssertEqual(try database.readRoots.documentStore.documents(writingID: "abc").map(\.text), ["Outline"])
            }
            // On screen, and to copy.
            try await hosted.eventually("reading, \(way)") { await hosted.pageTakesTyping() == false }
            let page = await hosted.pageText()
            XCTAssertEqual(page, "Text of Held Later.", "\(way)")
            XCTAssertFalse(line.access.canType, "\(way)")
            XCTAssertNil(line.keptCopy, "\(way)")
            UIPasteboard.general.string = ""
            try await hosted.tap("Copy Text")
            XCTAssertEqual(UIPasteboard.general.string, "Text of Held Later.", "\(way)")
            // Neither store has them, or part of a copy of them.
            var held = try await writings()
            XCTAssertEqual(held, expected, "\(way)")
            XCTAssertEqual(try frozen(store).map(\.count), [0, 0, 0, 0, 0], "\(way)")
            let media = library.rootURL.appendingPathComponent("Media/Devotionals")
            XCTAssertEqual((try? FileManager.default.contentsOfDirectory(atPath: media.path)) ?? [], [], "\(way)")
            // Still there after another try that is refused.
            try await hosted.tap("Retry")
            try await hosted.eventually("another answer, \(way)") { !line.isBusy && hosted.says(Self.notSetUpHolding) }
            XCTAssertEqual(unstored.edits, [], "\(way)")

            try await Task.detached { try database.write { try database.recordClaim(.devotional, in: $0) } }.value
            try await hosted.tap("Retry")
            try await hosted.eventually("the save, \(way)") {
                try await writings().contains { $0.hasSuffix("Text of Held Later.") }
            }
            await line.drained()
            held = try await writings()
            XCTAssertEqual(held, way == .keptCopy ? ["Held (your edits): Text of Held Later.", "Held: Newer words"]
                           : ["Held: Text of Held Later."], "\(way)")
            try await hosted.eventually("nothing said, \(way)") { !hosted.says("setting up your writing") }
        }
    }

    /// The same three as the page goes: its words are handed on to be copied.
    @MainActor func testWordsOfAPageClosedAsASaveIsRefusedAreHandedOn() async throws {
        for way in Refused.allCases {
            let base = try await claimedStore(), database = base.database
            let over = StartingOver()
            var store = base
            store.afterRead = { over.strike(database) }
            let unstored = WritingSaveLine.Unstored()
            let (hosted, line) = try await openHeld(store, unstored: unstored)
            try await startEditing(hosted, "Visual Edit")
            var expected = ["Text of Held"]
            switch way {
            case .edit: break
            case .keptCopy:
                try await arrive("Newer words", 50, in: base)
                expected = ["Newer words"]
            case .putBack:
                try await loseWritingElsewhere(base)
                expected = []
            }
            over.arm()
            try await type(" Later.", in: hosted, markdown: false)
            hosted.close()
            try await hosted.eventually("the words, \(way)") { unstored.next?.markdown == "Text of Held Later." }
            await line.drained()
            XCTAssertEqual(unstored.edits.map(\.markdown), ["Text of Held Later."], "\(way)")
            XCTAssertEqual(line.access.stopped, Self.notSetUpHolding, "\(way)")
            let held = try await self.library(base)
            XCTAssertEqual(held.map(\.content), expected, "\(way)")
            XCTAssertEqual(try frozen(store).map(\.count), [0, 0, 0, 0, 0], "\(way)")
        }
    }

    /// A document saved beside a writing deleted elsewhere brings it back.
    /// Where that failed the page still owes it, and asks core again as it
    /// closes: core may have heard since that it was deleted here.
    @MainActor func testAPutBackThatFailedIsTriedAgainAsThePageCloses() async throws {
        enum End: CaseIterable { case back, deletedHere, refused }
        DevotionalView.autosaveIsHeld = true
        defer { DevotionalView.autosaveIsHeld = false }
        for end in End.allCases {
            let base = try await claimedStore(), database = base.database, over = StartingOver()
            var store = base
            store.afterRead = { over.strike(database) }
            let queue = try DatabaseQueue(path: database.phone.library.rootURL.appendingPathComponent("UserData.sqlite").path)
            let unstored = WritingSaveLine.Unstored()
            let (hosted, line) = try await openHeld(store, unstored: unstored)
            defer { hosted.close() }
            try await startEditing(hosted, "Visual Edit")
            try await loseWritingElsewhere(base)
            try await queue.write {
                try $0.execute(sql: "CREATE TRIGGER refuse BEFORE INSERT ON personal_devotionals BEGIN SELECT RAISE(ABORT, 'full'); END")
            }
            _ = try? await WritingDocuments.save(
                "Outline", writingID: "abc", name: "outline.md", opened: nil, store: store, beside: line, since: line.since
            )
            await line.drained()
            let missing = try await text(base)
            XCTAssertNil(missing, "\(end)")
            XCTAssertFalse(line.access.isStopped, "\(end)")
            try await queue.write {
                try $0.execute(sql: "DROP TRIGGER refuse")
                if end == .deletedHere { try $0.execute(sql: "UPDATE absent_writings SET deleted_here = 1") }
            }
            if end == .refused { over.arm() }
            hosted.close()
            try await hosted.eventually("the view to go, \(end)") { line.putBack == nil }
            try await hosted.eventually("the last read, \(end)") { !line.isBusy && !OpenFiles.writings.contains("abc") }
            let words = try await text(base)
            XCTAssertEqual(words, end == .back ? "Text of Held" : nil, "\(end)")
            XCTAssertEqual(unstored.edits.map(\.markdown), end == .back ? [] : ["Text of Held"], "\(end)")
            if end == .refused { XCTAssertEqual(line.access.stopped, Self.notSetUpHolding) }
            XCTAssertEqual(line.access.isStopped, end != .back, "\(end)")
            XCTAssertFalse(over.isArmed, "\(end)")
        }
    }

    /// The page reports typing after a pause. Words typed just before it's
    /// stopped by something else stay, and can be copied.
    @MainActor func testWordsNotYetReportedStayAsAPictureIsRefused() async throws {
        for mode in ["Visual Edit", "Markdown Edit"] {
            let store = try await claimedStore(), database = store.database
            let (hosted, line) = try await openHeld(store)
            defer { hosted.close() }
            try await startEditing(hosted, mode)
            try await Task.detached { try database.forceResetDatabase() }.value
            try await type(" Later.", in: hosted, markdown: mode == "Markdown Edit")
            var finished: [WritingSaveLine.Inserted] = [], media: [DevotionalMediaReference]?, saved = 0
            line.insertMedia(
                store: store, page: { XCTFail("Asked the page"); return nil }, listed: Binding(get: { media }, set: { media = $0 }),
                save: { _, _ in saved += 1; throw CocoaError(.fileWriteUnknown) }, place: { _, _, placed in placed(true) },
                finished: { finished.append($0) }
            )
            XCTAssertEqual(finished, [.refused], mode)
            XCTAssertTrue(line.access.isStopped, mode)
            _ = hosted.spoken
            try await hosted.eventually("the notice, \(mode)") { hosted.says(Self.notSetUpHolding) }
            let page = await hosted.pageText()
            XCTAssertEqual(page, "Text of Held Later.", mode)
            UIPasteboard.general.string = ""
            try await hosted.tap("Copy Text")
            XCTAssertEqual(UIPasteboard.general.string, "Text of Held Later.", mode)
            XCTAssertNil(media, mode)
            XCTAssertEqual(saved, 0, mode)
            let folder = database.phone.library.rootURL.appendingPathComponent("Media/Devotionals")
            XCTAssertEqual((try? FileManager.default.contentsOfDirectory(atPath: folder.path)) ?? [], [], mode)
            let held = try await text(store)
            XCTAssertEqual(held, "Text of Held", mode)
        }
    }

    /// Typed over a document in the Files sheet: the page keeps the words,
    /// and the file its own.
    @MainActor func testWordsTypedInADocumentNotSetUpStayOnItsPage() async throws {
        let store = try await claimedStore(), database = store.database, documents = database.roots.documentStore
        XCTAssertTrue(try documents.write(Data("Outline".utf8), writingID: "abc", name: "outline.md", replacing: nil))
        let shown = Hosted(FilesHost(shown: ShownWriting("abc"), store: store))
        defer { shown.close() }
        try await shown.openFile(0, of: 1)
        try await shown.eventually("the page") { await shown.pageText() == "Outline" }
        try await shown.press("Edit")
        try await shown.eventually("editing") { await shown.pageTakesTyping() == true }
        try await Task.detached { try database.forceResetDatabase() }.value
        try await shown.typeOnPage(9)
        try await shown.eventually("why") { shown.alert?.message == Self.notSetUpHolding }
        keepShot("document-not-set-up", of: shown)
        try await shown.choose("OK")
        let page = await shown.pageText()
        XCTAssertEqual(page?.contains("Outline"), true)
        XCTAssertEqual(page?.contains("[^9]"), true, page ?? "")
        XCTAssertEqual(try database.readRoots.documentStore.documents(writingID: "abc").map(\.text), ["Outline"])
    }
}

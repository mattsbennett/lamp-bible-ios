import Foundation
import GRDB
@testable import LampCore
import SwiftUI
import LampModuleKit
import XCTest
import os
@testable import Lamp_Bible

@MainActor
final class HighlightStoreTests: XCTestCase {
    private let first = HighlightManager.Chapter(book: 1, chapter: 1)
    private let second = HighlightManager.Chapter(book: 1, chapter: 2)
    /// Held for the test: nothing else keeps a window.
    private var shownWindow: UIWindow?

    /// Counts the reads a reader waits for, and refuses those it is told to.
    private final class ReadGate: Sendable {
        private let state = OSAllocatedUnfairLock(initialState: (reads: 0, refuse: false, failOnRead: Int?.none))
        var reads: Int { state.withLock { $0.reads } }
        var refuse: Bool {
            get { state.withLock { $0.refuse } }
            set { state.withLock { $0.refuse = newValue } }
        }

        init(failOnRead: Int? = nil) { state.withLock { $0.failOnRead = failOnRead } }

        func beforeRead() throws {
            let refused = state.withLock { state in
                state.reads += 1
                return state.refuse || state.reads == state.failOnRead
            }
            if refused { throw HighlightError.noActiveSet }
        }
    }

    /// Two sets of "DEMO" and what `adding` writes beside them, moved to the
    /// library. No test may change the rows they came from.
    nonisolated private func fixture(
        adding: @Sendable (ModuleDatabase) throws -> Void = { _ in }
    ) async throws -> ModuleDatabase {
        let store = try UserModulesFixture.empty(in: self)
        for id in ["a", "b"] {
            try Self.saveSet(id, translation: "DEMO", in: store)
            try store.saveHighlight(HighlightEntry(setId: id, ref: 1001001, sc: 2, ec: 4, color: .yellow))
            try store.saveHighlightTheme(HighlightTheme(setId: id, color: .yellow, style: .highlight, name: id))
        }
        try store.saveHighlight(HighlightEntry(setId: "b", ref: 1002001, sc: 1, ec: 2, color: .pink))
        try adding(store)
        try await moved(store)
        return store
    }

    nonisolated private static func saveSet(_ id: String, translation: String, in store: ModuleDatabase) throws {
        try store.saveModule(Module(id: id, type: .highlights, name: id, filePath: "\(id).lamp", isEditable: true))
        try store.saveHighlightSet(HighlightSet(id: id, moduleId: id, name: id, translationId: translation))
    }

    nonisolated private func moved(_ store: ModuleDatabase) async throws {
        try await UserModulesFixture.move([.highlights], in: store)
        let before = try Self.frozen(store)
        addTeardownBlock { try XCTAssertEqual(Self.frozen(store), before, "A test wrote to the old tables") }
    }

    /// A mark as a sync or an import brings one: no reader is told.
    nonisolated private func bring(_ entry: HighlightEntry, to store: ModuleDatabase) async throws {
        try await store.phone.library.saveVerseHighlight(inExistingSet: XCTUnwrap(entry.libraryKey))
    }

    @concurrent nonisolated func testAddNotifiesPersonalMarksButThemeDoesNot() async throws {
        let database = try await fixture()
        ModuleDatabase.marksQueue.sync {}
        let store = HighlightStore(database: database)
        let count = OSAllocatedUnfairLock(initialState: 0)
        let token = NotificationCenter.default.addObserver(
            forName: .personalMarksChanged, object: database, queue: nil
        ) { _ in count.withLock { $0 += 1 } }
        defer { NotificationCenter.default.removeObserver(token) }

        let mark = HighlightEntry(setId: "a", ref: 1001002, sc: 0, ec: 2, color: .pink)
        try await store.writeLibrary(.add(mark))
        ModuleDatabase.marksQueue.sync {}
        XCTAssertEqual(count.withLock { $0 }, 1, "Missing highlight notice")

        count.withLock { $0 = 0 }
        let theme = HighlightTheme(setId: "a", color: .pink, style: .highlight, name: "Promise")
        try await store.writeLibrary(.theme(theme, removing: false))
        ModuleDatabase.marksQueue.sync {}
        XCTAssertEqual(count.withLock { $0 }, 0, "Theme posted a notice")
        let themes = try await store.themes(setID: "a")
        XCTAssertEqual(themes.map(\.name), ["a", "Promise"])
    }

    func testAPassageHasTheMarksAndThemesOfEverySet() async throws {
        let database = try await fixture()
        let passage = try await HighlightStore(database: database).passage(
            translation: "DEMO", chapters: [first, second]
        )
        XCTAssertEqual(passage.sets.map(\.id), ["a", "b"])
        XCTAssertEqual(passage.marks[LampExactID("a")]?[1001001]?.map(\.sc), [2])
        XCTAssertEqual(passage.marks[LampExactID("b")]?[1002001]?.map(\.sc), [1])
        XCTAssertEqual(passage.themes[LampExactID("a")]?.map(\.name), ["a"])
        XCTAssertEqual(passage.themes[LampExactID("b")]?.map(\.name), ["b"])
    }

    func testClaimMessageAlreadyExplainsTheFailedSave() {
        let claim = ModuleDatabase.PersonalWriteError.claimed(.highlights)
        XCTAssertEqual(HighlightPanelModel.saveErrorMessage(claim), claim.localizedDescription)
        let other = HighlightError.noActiveSet
        XCTAssertEqual(HighlightPanelModel.saveErrorMessage(other), "Couldn’t save the highlight. \(other.localizedDescription)")
    }

    /// The eraser and the theme editor say what stopped them only here.
    func testAChangeRefusedBeforeHighlightsAreSetUpIsSaid() throws {
        let manager = HighlightManager(database: try UserModulesFixture.empty(in: self))
        manager.report(PersonalWriteEnded.wiped)
        manager.report(HighlightError.noActiveSet)
        XCTAssertNil(manager.writeFailure)
        manager.report(ModuleDatabase.KindNotReady(kind: .highlights))
        XCTAssertEqual(manager.writeFailure,
                       "Lamp hasn’t finished setting up your highlights. Close Lamp and open it again.")
    }

    func testAReadersReadsCanBeFailedInTheStore() async throws {
        let database = try UserModulesFixture.empty(in: self)
        let store = HighlightStore(database: database, beforeRead: { throw HighlightError.noActiveSet })
        do {
            _ = try await store.passage(translation: "DEMO", chapters: [first])
            XCTFail("A passage was read")
        } catch HighlightError.noActiveSet {}
        do {
            _ = try await store.marks(setId: "a", refs: [1001001])
            XCTFail("Marks were read")
        } catch HighlightError.noActiveSet {}
        let manager = HighlightManager(database: database, beforeRead: { throw HighlightError.noActiveSet })
        await manager.loadHighlights(forChapters: [first], translation: "DEMO")
        XCTAssertTrue(manager.loadFailed)
    }

    func testFirstPublishedPassageAlreadyHasItsMarks() async throws {
        let row = TranslationVerse(translationId: "DEMO", ref: 1001001, book: 1, chapter: 1, verse: 1, text: "In the beginning")
        let next = TranslationVerse(translationId: "DEMO", ref: 1002001, book: 1, chapter: 2, verse: 1, text: "Thus")
        for navigation in [ReaderView.Navigation.chapterOrRange("current", nil), .plan(scrollToEnd: false)] {
            let manager = HighlightManager(database: try await fixture())
            var state = ReaderView.LoadState()
            let fetch: ReaderView.VerseFetch
            let rows: [TranslationVerse]
            if case .plan = navigation {
                manager.activeSetId = "b"
                fetch = .planReading(translationId: "DEMO", startRef: row.ref, endRef: next.ref)
                rows = [row, next]
            } else {
                fetch = .chapter(translationId: "DEMO", book: 1, chapter: 1)
                rows = [row]
            }
            let loaded = try await ReaderView.LoadedVerses(rows, translationId: "DEMO")
            guard case let .read(_, generation) = state.begin(fetch, navigation: navigation)
            else { return XCTFail("Expected a passage read") }
            // Sample the manager at the actual write to reader state. Looking
            // after publish returns would miss a frame of unmarked text.
            var frames: [[Int]] = []
            let binding = Binding(get: { state }, set: { next in
                state = next
                let visible = next.passage(for: "DEMO").verses
                if !visible.isEmpty {
                    frames.append(visible.flatMap { manager.getHighlights(for: $0.ref).map(\.ref) })
                }
            })
            let published = await ReaderView.publish(
                .passage(loaded, missingBook: nil, translation: nil), generation: generation, navigation: navigation,
                state: binding, translationId: "DEMO", currentVerseId: row.ref, highlightManager: manager
            )
            XCTAssertTrue(published)
            XCTAssertEqual(frames, [rows.map(\.ref)], "\(navigation)")
        }
    }

    /// Marks for every chapter of the words shown, and, once a translation is
    /// renamed under the reader, under its new name.
    /// The panel can then choose another set for words in all of them.
    func testAPassagesMarksAreOfItsWords() async throws {
        for navigation in [ReaderView.Navigation.chapterOrRange("current", nil), .plan(scrollToEnd: false)] {
            try await checkMarksOfSeveralChapters(navigation)
        }
    }

    private func checkMarksOfSeveralChapters(_ navigation: ReaderView.Navigation) async throws {
        let store = try await fixture { store in
            for id in ["c", "d"] {
                try Self.saveSet(id, translation: "BSBs", in: store)
                for ref in [1001001, 1002001] { try store.saveHighlight(HighlightEntry(setId: id, ref: ref, sc: 0, ec: 2)) }
            }
        }
        let gate = ReadGate(), manager = HighlightManager(database: store, beforeRead: gate.beforeRead)
        var state = ReaderView.LoadState()
        func load(_ id: String, _ navigation: ReaderView.Navigation) async throws {
            let rows = [1, 2].map {
                TranslationVerse(translationId: id, ref: 1_000_001 + $0 * 1000, book: 1, chapter: $0, verse: 1, text: "Beginning")
            }
            let fetch = ReaderView.VerseFetch.range(translationId: id, startRef: rows[0].ref, endRef: rows[1].ref)
            guard case let .read(_, generation) = state.begin(fetch, navigation: navigation) else {
                return XCTFail("Expected a passage read")
            }
            manager.beginTranslation(id)
            let loaded = try await ReaderView.LoadedVerses(rows, translationId: id)
            let published = await ReaderView.publish(
                .passage(loaded, missingBook: nil, translation: nil), generation: generation, navigation: navigation,
                state: Binding(get: { state }, set: { state = $0 }), translationId: id,
                currentVerseId: rows[0].ref, highlightManager: manager
            )
            XCTAssertTrue(published)
        }
        try await load("BSBs", navigation)
        XCTAssertEqual(manager.highlightsByVerse.keys.sorted(), [1001001, 1002001])
        let model = HighlightPanelModel(
            manager: manager, spans: [.init(ref: 1001001, sc: 0, ec: 9), .init(ref: 1002001, sc: 0, ec: 9)],
            target: manager.target, text: "", citation: "", current: []
        )
        model.useSet("d")
        XCTAssertEqual(model.target.setId, "d", "\(navigation)")
        XCTAssertEqual(model.current.map(\.ref), [1001001, 1002001])
        let reads = gate.reads
        XCTAssertGreaterThan(reads, 0)
        try await load("BSBs", .refresh)
        XCTAssertEqual(gate.reads, reads, "A refresh keeps the marks it has")
        try await load("BSB", .refresh)
        XCTAssertEqual(manager.highlightsByVerse.keys.sorted(), [1001001, 1002001])
        XCTAssertNotNil(manager.target(in: "BSB", chapters: [first, second]))
    }

    /// The panel opened from the reader's own menu, on words with marks in two
    /// sets. Remove, once the other is chosen, takes that one's from the words
    /// and leaves what each has beyond them. The first set keeps its own.
    ///
    /// The panel is the reader's it opens over, whatever another shows, and it
    /// doesn't open once that reader is on its way to another translation.
    func testRemoveInTheReaderTakesTheMarksOfTheSetChosen() async throws {
        let store = try await fixture { store in
            // Within the words, past their end, and past both.
            for (sc, ec) in [(7, 10), (10, 20), (0, 28)] {
                try store.saveHighlight(HighlightEntry(setId: "b", ref: 1001001, sc: sc, ec: ec, color: .pink))
            }
            try store.saveHighlight(HighlightEntry(setId: "a", ref: 1001001, sc: 7, ec: 20, color: .green))
        }
        let writes = HighlightWrites(database: store)
        let reader = HighlightManager(writes: writes), other = HighlightManager(writes: writes)
        await reader.loadHighlights(forChapters: [first], translation: "DEMO")
        await other.loadHighlights(forChapters: [first], translation: "DEMO")
        other.selectSet("b")
        let (hosting, highlight) = try await menuItem(over: reader)
        defer { hosting.view.window?.isHidden = true }

        highlight.performWithSender(nil, target: nil)
        let panel = try XCTUnwrap(hosting.presentedViewController as? UIHostingController<HighlightPanel>)
        let model = panel.rootView.model
        XCTAssertEqual(model.target.setId, "a")
        XCTAssertEqual(model.current.map(\.setId), ["a", "a"])
        try await settled { !panel.isBeingPresented }
        model.useSet("b")
        XCTAssertEqual(model.current.map(\.setId), ["b", "b", "b", "b"])
        model.remove()
        try await settled { hosting.presentedViewController == nil }
        await writes.writeTail?.value
        let kept = try await extents(in: store), chosen = try await extents(of: "b", in: store)
        XCTAssertEqual(kept, [[2, 4], [7, 20]])
        XCTAssertEqual(chosen, [[0, 2], [17, 20], [17, 28]])
        XCTAssertEqual(reader.getHighlights(for: 1001001).map(\.setId), ["b", "b", "b"])

        reader.beginTranslation("OTHER")
        highlight.performWithSender(nil, target: nil)
        XCTAssertNil(hosting.presentedViewController)
    }

    /// A link opens its passage in a reader of its own, in the place of the one
    /// that was there. The panel goes with the words it was opened on, and a
    /// mark just made in it is saved though its reader has gone.
    func testThePanelGoesWithTheReaderItOpenedOver() async throws {
        let store = try await oneSet([]), writes = HighlightWrites(database: store)
        weak var gone: HighlightManager?
        let hosting: UIHostingController<AnyView>
        do {
            let reader = HighlightManager(writes: writes)
            gone = reader
            await reader.loadHighlights(forChapters: [first], translation: "DEMO")
            let (host, highlight) = try await menuItem(over: reader)
            hosting = host
            highlight.performWithSender(nil, target: nil)
            let panel = try XCTUnwrap(hosting.presentedViewController as? UIHostingController<HighlightPanel>)
            try await settled { !panel.isBeingPresented }
            panel.rootView.model.apply(color: .pink, style: .highlight)
        }
        defer { hosting.view.window?.isHidden = true }
        hosting.rootView = AnyView(Text("Another reader"))
        try await settled { hosting.presentedViewController == nil }
        try await settled { gone == nil }
        await writes.writeTail?.value
        let kept = try await extents(in: store)
        XCTAssertEqual(kept, [[3, 16]])
        XCTAssertNil(writes.writeFailure)
    }

    /// A chapter change closes the panel as its words go, and again as their
    /// text view does. In a book's reader the second must not take the book,
    /// whether or not the panel has its colour picker up.
    func testAPanelClosedTwiceLeavesWhatPresentedIt() async throws {
        for picking in [false, true] {
            let label = "picking=\(picking)"
            let store = try await oneSet([]), reader = HighlightManager(database: store)
            await reader.loadHighlights(forChapters: [first], translation: "DEMO")
            let (book, highlight) = try await menuItem(over: reader, presented: true)
            defer { book.view.window?.isHidden = true }
            highlight.performWithSender(nil, target: nil)
            let panel = try XCTUnwrap(book.presentedViewController as? UIHostingController<HighlightPanel>, label)
            try await settled { !panel.isBeingPresented }
            if picking {
                // In the picker's place, which can take the system seconds to load.
                let picker = UIViewController()
                panel.present(picker, animated: false)
                try await settled { picker.viewIfLoaded?.window != nil && !picker.isBeingPresented }
            }

            var ran: [Int] = []
            let model = panel.rootView.model
            model.dismiss { ran.append(0) }
            model.dismiss { ran.append(1) }
            try await Task.sleep(for: .milliseconds(100))
            XCTAssertNotNil(panel.presentingViewController, "\(label): it is still closing")
            model.dismiss { ran.append(2) }
            try await settled { ran.count == 3 && book.presentedViewController == nil }
            // Time for anything else to go.
            try await Task.sleep(for: .seconds(1))
            XCTAssertNotNil(book.presentingViewController, label)
            XCTAssertNotNil(book.viewIfLoaded?.window, label)
            model.dismiss { ran.append(3) }
            XCTAssertEqual(ran.sorted(), [0, 1, 2, 3], label)
        }
    }

    /// Closed while it is still coming in, or as its colour picker goes, the
    /// panel closes once that is done, and nothing under it does.
    func testAPanelClosedAsItOpensStillCloses() async throws {
        for (pickerLeaving, readerGoes) in [(false, false), (true, false), (false, true), (true, true)] {
            let label = "pickerLeaving=\(pickerLeaving) readerGoes=\(readerGoes)"
            let store = try await oneSet([]), reader = HighlightManager(database: store)
            await reader.loadHighlights(forChapters: [first], translation: "DEMO")
            let (book, highlight) = try await menuItem(over: reader, presented: true)
            defer { book.view.window?.isHidden = true }
            highlight.performWithSender(nil, target: nil)
            let panel = try XCTUnwrap(book.presentedViewController as? UIHostingController<HighlightPanel>, label)
            if pickerLeaving {
                try await settled { !panel.isBeingPresented }
                let picker = UIViewController()
                panel.present(picker, animated: false)
                try await settled { picker.viewIfLoaded?.window != nil && !picker.isBeingPresented }
                picker.dismiss(animated: true)
                XCTAssertTrue(picker.isBeingDismissed, label)
            } else {
                XCTAssertTrue(panel.isBeingPresented, label)
            }

            var ran: [Int] = []
            if readerGoes {
                book.rootView = AnyView(Text("Another reader"))
                try await settled { book.presentedViewController == nil }
            } else {
                panel.rootView.model.dismiss { ran.append(0) }
                panel.rootView.model.dismiss { ran.append(1) }
                try await settled { ran.count == 2 && book.presentedViewController == nil }
            }
            // Time for anything else to go.
            try await Task.sleep(for: .seconds(1))
            XCTAssertEqual(ran.sorted(), readerGoes ? [] : [0, 1], label)
            XCTAssertNotNil(book.presentingViewController, label)
            XCTAssertNotNil(book.viewIfLoaded?.window, label)
        }
    }

    /// A window made narrower, as turning an iPad does, sets the text again.
    /// The panel goes on pointing at its words, and closes if they were
    /// drawn again as others.
    func testThePanelFollowsItsWordsAsTheTextIsSetAgain() async throws {
        let store = try await oneSet([]), reader = HighlightManager(database: store)
        await reader.loadHighlights(forChapters: [first], translation: "DEMO")
        let earlier = String(repeating: "And there was evening and there was morning. ", count: 6)
        let (hosting, highlight) = try await menuItem(over: reader, after: earlier)
        let window = try XCTUnwrap(shownWindow)
        defer { window.isHidden = true }
        let textView = try XCTUnwrap(ReaderTaggedWordTests.findTextView(in: hosting.view))
        let words = (textView.attributedText.string as NSString).range(of: "the beginning")
        func drawn() -> CGRect {
            let glyphs = textView.layoutManager.glyphRange(forCharacterRange: words, actualCharacterRange: nil)
            return textView.layoutManager.boundingRect(forGlyphRange: glyphs, in: textView.textContainer)
                .offsetBy(dx: textView.textContainerInset.left, dy: textView.textContainerInset.top)
        }
        highlight.performWithSender(nil, target: nil)
        let panel = try XCTUnwrap(hosting.presentedViewController as? UIHostingController<HighlightPanel>)
        let popover = try XCTUnwrap(panel.popoverPresentationController)
        try await settled { !panel.isBeingPresented }
        var places = [drawn()]
        for width in [320.0, 390] {
            window.frame.size.width = width
            try await settled { textView.frame.width == width }
            try await Task.sleep(for: .milliseconds(500))
            places.append(drawn())
            XCTAssertGreaterThan(abs(places[places.count - 1].midY - places[places.count - 2].midY), 20, "The words moved")
            XCTAssertEqual(popover.sourceRect.midY, drawn().midY, accuracy: 8, "\(width)")
            XCTAssertEqual(popover.sourceRect.midX, drawn().midX, accuracy: 8, "\(width)")
            XCTAssertNotNil(hosting.presentedViewController)
        }

        hosting.rootView = page("Now " + earlier + "In the beginning God created", over: reader)
        try await settled { textView.attributedText.string.contains("Now And") }
        XCTAssertNotNil(hosting.presentedViewController)
        window.frame.size.width = 320
        try await settled { hosting.presentedViewController == nil }
    }

    /// The reader's own text view over "In the beginning God created", and the
    /// Highlight item of the menu for "the beginning".
    private func menuItem(
        over reader: HighlightManager, after earlier: String = "", presented: Bool = false
    ) async throws -> (UIHostingController<AnyView>, UIAction) {
        let scene = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first
        let window = scene.map { UIWindow(windowScene: $0) } ?? UIWindow(frame: UIScreen.main.bounds)
        shownWindow = window
        window.frame = CGRect(x: 0, y: 0, width: 390, height: 600)
        let hosting = UIHostingController(rootView: page(earlier + "In the beginning God created", over: reader))
        hosting.modalPresentationStyle = .fullScreen
        window.rootViewController = presented ? UIViewController() : hosting
        window.makeKeyAndVisible()
        if presented { window.rootViewController?.present(hosting, animated: false) }
        hosting.view.layoutIfNeeded()
        try await Task.sleep(for: .milliseconds(300))
        let textView = try XCTUnwrap(ReaderTaggedWordTests.findTextView(in: hosting.view))
        let coordinator = try XCTUnwrap(textView.delegate as? ChapterTextView.Coordinator)
        let whole = try XCTUnwrap(coordinator.verseTextRanges[1001001])
        let range = NSRange(location: whole.location + (earlier as NSString).length + 3, length: 13)
        let menu = coordinator.textView(textView, editMenuForTextIn: range, suggestedActions: [])
        return (hosting, try XCTUnwrap(menu?.children.first { $0.title == "Highlight" } as? UIAction))
    }

    /// As wide as its window.
    private func page(_ text: String, over reader: HighlightManager) -> AnyView {
        let verse = TranslationVerse(translationId: "DEMO", ref: 1001001, book: 1, chapter: 1, verse: 1, text: text)
        return AnyView(ChapterTextView(
            verses: [verse], headings: [], fontSize: 22, bookName: "Genesis", translationId: "DEMO", chapter: 1,
            showBookTitle: false, showStrongsHints: false, highlightsByVerse: reader.highlightsByVerse,
            highlightManager: reader, onAddNote: { _ in }, onShowStrongs: { _ in },
            scrollToVerseId: .constant(nil), positionTracker: VersePositionTracker(),
            onScrollToPosition: nil, onPositionsCalculated: nil, isUserScrolling: false,
            // Other words under the same verse are drawn as another reading of it.
            contentGeneration: text.count
        ).frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top))
    }

    private func settled(_ done: () -> Bool, line: UInt = #line) async throws {
        let deadline = Date().addingTimeInterval(15)
        while !done(), Date() < deadline { try await Task.sleep(for: .milliseconds(50)) }
        XCTAssertTrue(done(), line: line)
    }

    /// One set, "a", with the marks given over 1001001.
    private func oneSet(_ marks: [(sc: Int, ec: Int)]) async throws -> ModuleDatabase {
        let store = try UserModulesFixture.empty(in: self)
        try Self.saveSet("a", translation: "DEMO", in: store)
        for mark in marks {
            try store.saveHighlight(HighlightEntry(setId: "a", ref: 1001001, sc: mark.sc, ec: mark.ec, color: .yellow))
        }
        try await moved(store)
        return store
    }

    private func extents(of set: String = "a", in store: ModuleDatabase) async throws -> [[Int]] {
        try await HighlightStore(database: store).marks(setId: set, refs: [1001001])[1001001, default: []]
            .map { [$0.sc, $0.ec] }.sorted { $0.lexicographicallyPrecedes($1) }
    }

    /// A panel left open while one of its marks is shortened, by another
    /// window or by a sync. Remove takes the others and leaves that one: its
    /// words aren't those it had, and what was cut from it stays cut.
    func testRemoveLeavesAMarkChangedSinceThePanelOpened() async throws {
        for bySync in [false, true] {
            let label = "bySync=\(bySync)"
            // The first runs past the words both ways, the second is within them.
            let store = try await oneSet([(0, 28), (5, 14)])
            let (writes, reader, other) = twoReaders(store)
            for each in [reader, other] { await each.loadHighlights(forChapters: [first], translation: "DEMO") }
            let (hosting, highlight) = try await menuItem(over: reader)
            defer { hosting.view.window?.isHidden = true }
            highlight.performWithSender(nil, target: nil)
            let panel = try XCTUnwrap(hosting.presentedViewController as? UIHostingController<HighlightPanel>, label)
            XCTAssertEqual(panel.rootView.model.current.count, 2, label)
            try await settled { !panel.isBeingPresented }

            let long = try XCTUnwrap(other.getHighlights(for: 1001001).first { $0.ec == 28 })
            if bySync {
                var short = long
                short.ec = 10
                let moved = try await store.phone.library.moveVerseHighlight(
                    from: XCTUnwrap(long.libraryKey), to: XCTUnwrap(short.libraryKey)
                )
                XCTAssertTrue(moved)
                await writes.externalChange()
            } else {
                try other.updateHighlight(long, newSc: 0, newEc: 10, since: other.since)
            }
            panel.rootView.model.remove()
            try await settled { hosting.presentedViewController == nil }
            await writes.writeTail?.value
            let kept = try await extents(in: store)
            XCTAssertEqual(kept, [[0, 10]], label)
            XCTAssertNil(writes.writeFailure, label)
            for each in [reader, other] {
                await each.pendingReload?.value
                XCTAssertEqual(each.getHighlights(for: 1001001).map(\.ec), [10], label)
            }
        }
    }

    /// Interleave imports and edits after the snapshot, before publication.
    /// Keep the number of changes finite even if the retry bound regresses.
    @MainActor private final class Reads {
        weak var manager: HighlightManager?
        var count = 0
        var action: @MainActor (Int, HighlightManager) async throws -> Void = { _, _ in }

        func afterRead() async {
            count += 1
            guard let manager else { return }
            do { try await action(count, manager) }
            catch { XCTFail("After read \(count): \(error)") }
        }
    }

    func testContinuousImportsLetTheReaderPublishThenCatchUp() async throws {
        let store = try await fixture()
        let reads = Reads()
        let manager = HighlightManager(database: store) { await reads.afterRead() }
        reads.manager = manager
        reads.action = { count, manager in
            if count == 3 {
                try await self.bring(HighlightEntry(setId: "a", ref: 1001001, sc: 6, ec: 8), to: store)
            }
            if count <= 4 { await manager.reloadAfterExternalChange() }
        }
        await manager.loadHighlights(forChapters: [first], translation: "DEMO")
        XCTAssertEqual(reads.count, 3)
        XCTAssertEqual(manager.getHighlights(for: 1001001).map(\.sc), [2])
        await manager.pendingReload?.value
        XCTAssertEqual(manager.getHighlights(for: 1001001).map(\.sc), [2, 6])
    }

    func testLocalMarkAfterTwoImportsIsPresentAtPublication() async throws {
        let reads = Reads()
        let manager = HighlightManager(database: try await fixture()) { await reads.afterRead() }
        reads.manager = manager
        await manager.loadHighlights(forChapters: [first], translation: "DEMO")
        reads.count = 0
        reads.action = { count, manager in
            if count <= 2 { await manager.reloadAfterExternalChange() }
            if count == 3 {
                try manager.addHighlight(ref: 1001001, startChar: 6, endChar: 8, style: .highlight,
                                         color: .pink, to: manager.target)
            }
        }
        await manager.loadSetsForTranslation("DEMO", chapters: [first])
        XCTAssertEqual(manager.getHighlights(for: 1001001).map(\.sc), [2, 6])
        XCTAssertEqual(reads.count, 4)
    }

    func testSetCreatedAfterTwoImportsStaysSelectedAtPublication() async throws {
        let reads = Reads()
        let manager = HighlightManager(database: try await fixture()) { await reads.afterRead() }
        reads.manager = manager
        var created: String?
        reads.action = { count, manager in
            if count <= 2 { await manager.reloadAfterExternalChange() }
            if count == 3 { created = try await manager.createHighlightSet(name: "new").id }
        }
        await manager.loadHighlights(forChapters: [first], translation: "DEMO")
        let id = try XCTUnwrap(created)
        XCTAssertEqual(manager.activeSetId, id)
        XCTAssertTrue(manager.availableSets.contains { $0.id == id })
        XCTAssertEqual(reads.count, 4)
        manager.beginTranslation("OTHER")
        let remembered = try await manager.resolved(.init(setId: nil, translationId: "DEMO"))
        XCTAssertEqual(remembered.setId, id)
    }

    func testLocalEditsLeaveBothImportRestartsAvailable() async throws {
        let reads = Reads()
        let manager = HighlightManager(database: try await fixture()) { await reads.afterRead() }
        reads.manager = manager
        await manager.loadHighlights(forChapters: [first], translation: "DEMO")
        reads.count = 0
        reads.action = { count, manager in
            switch count {
            case 1: manager.selectSet("b")
            case 2: manager.changeTheme(try XCTUnwrap(manager.themes(for: "b")?.first), removing: true)
            case 3, 4: await manager.reloadAfterExternalChange()
            case 5: try manager.removeHighlight(XCTUnwrap(manager.getHighlights(for: 1001001).first))
            default: break
            }
        }
        await manager.loadSetsForTranslation("DEMO", chapters: [first])
        XCTAssertEqual(reads.count, 6)
        XCTAssertEqual(manager.activeSetId, "b")
        XCTAssertEqual(manager.themes(for: "b"), [])
        XCTAssertFalse(manager.hasHighlights(for: 1001001))
        XCTAssertNil(manager.pendingReload)
    }

    func testRetiredLoadRefreshesTheChaptersStillShown() async throws {
        let store = try await fixture()
        let reads = Reads()
        let manager = HighlightManager(database: store) { await reads.afterRead() }
        reads.manager = manager
        await manager.loadHighlights(forChapters: [first], translation: "DEMO")
        reads.action = { count, manager in
            guard count == 2 else { return }
            try await self.bring(HighlightEntry(setId: "a", ref: 1001001, sc: 6, ec: 8), to: store)
            await manager.reloadAfterExternalChange()
        }
        await manager.loadHighlights(forChapters: [second], translation: "DEMO") { reads.count < 2 }
        await manager.pendingReload?.value
        XCTAssertEqual(manager.getHighlights(for: 1001001).map(\.sc), [2, 6])
    }

    func testFailedReadAfterTwoImportsSchedulesARefresh() async throws {
        let gate = ReadGate(failOnRead: 3), reads = Reads()
        let manager = HighlightManager(
            database: try await fixture(), beforeRead: gate.beforeRead, afterRead: { await reads.afterRead() }
        )
        reads.manager = manager
        reads.action = { count, manager in
            if count <= 2 { await manager.reloadAfterExternalChange() }
        }
        await manager.loadHighlights(forChapters: [first], translation: "DEMO")
        XCTAssertTrue(manager.loadFailed)
        await manager.pendingReload?.value
        XCTAssertFalse(manager.loadFailed)
        XCTAssertTrue(manager.hasHighlights(for: 1001001))
    }

    func testUncachedMarksBoundImportsButRetryALocalEdit() async throws {
        let store = try await fixture()
        let reads = Reads()
        // A captured target can outlive its translation. No passage is showing.
        let target = HighlightManager.Target(setId: "a", translationId: "DEMO")
        let manager = HighlightManager(database: store) { await reads.afterRead() }
        reads.manager = manager
        reads.action = { count, manager in
            if count == 3 {
                try manager.addHighlight(ref: 1001001, startChar: 6, endChar: 8, style: .highlight,
                                         color: .pink, to: target)
            }
            if count <= 5 { await manager.reloadAfterExternalChange() }
        }
        try await manager.mark([.init(ref: 1001001, sc: 0, ec: 10)], style: .highlight, color: .green, to: target)
        XCTAssertEqual(reads.count, 4)
        await manager.writeTail?.value
        let saved = try await extents(in: store)
        XCTAssertEqual(saved, [[0, 10]])
    }

    func testSwitchingSetsShowsMarksAndEditsImmediately() async throws {
        let store = try await fixture(), gate = ReadGate()
        let manager = HighlightManager(database: store, beforeRead: gate.beforeRead)
        await manager.loadHighlights(forChapters: [first, second], translation: "DEMO")
        XCTAssertEqual(manager.getHighlights(for: 1001001).map(\.setId), ["a"])
        XCTAssertFalse(manager.hasHighlights(for: 1002001))
        manager.selectSet("b")
        XCTAssertEqual(manager.getHighlights(for: 1001001).map(\.setId), ["b"])
        XCTAssertEqual(manager.getHighlights(for: 1002001).map(\.sc), [1])
        XCTAssertEqual(manager.themes(for: "b")?.map(\.name), ["b"])
        let added = try manager.addHighlight(ref: 1002001, startChar: 5, endChar: 9,
                                             style: .highlight, color: .yellow, to: manager.target)
        XCTAssertEqual(manager.getHighlights(for: 1002001).last?.id, try XCTUnwrap(added.id))
        try manager.updateHighlight(added, newSc: 6, newEc: 8)
        manager.selectSet("a")
        XCTAssertFalse(manager.hasHighlights(for: 1002001))
        manager.selectSet("b")
        XCTAssertEqual(manager.getHighlights(for: 1002001).map(\.sc), [1, 6])
        XCTAssertNil(manager.pendingReload)
        XCTAssertEqual(gate.reads, 1)
        try manager.removeHighlight(XCTUnwrap(manager.getHighlights(for: 1002001).last))
        XCTAssertEqual(manager.getHighlights(for: 1002001).map(\.sc), [1])
        manager.changeTheme(try XCTUnwrap(manager.themes(for: "b")?.first), removing: true)
        XCTAssertEqual(manager.themes(for: "b"), [])
        await manager.reloadAfterExternalChange()
        XCTAssertEqual(manager.themes(for: "b"), [])
        XCTAssertEqual(manager.getHighlights(for: 1002001).map(\.sc), [1])
        XCTAssertNil(manager.writeFailure)
    }

    func testCapturedTargetAfterPageTurnReadsOldVerseWithoutChangingNewPage() async throws {
        let store = try await fixture()
        let manager = HighlightManager(database: store)
        await manager.loadHighlights(forChapters: [first], translation: "DEMO")
        let target = manager.target
        await manager.loadHighlights(forChapters: [second], translation: "DEMO")
        try await manager.mark([.init(ref: 1001001, sc: 1, ec: 5)], style: .highlight, color: .green, to: target)
        XCTAssertFalse(manager.hasHighlights(for: 1001001))
        await manager.loadHighlights(forChapters: [first], translation: "DEMO")
        XCTAssertEqual(manager.getHighlights(for: 1001001).map(\.sc), [1])
    }

    func testSwitchingTranslationsHidesTheOldSetsBeforeReading() async throws {
        let manager = HighlightManager(database: try await fixture())
        await manager.loadHighlights(forChapters: [first], translation: "DEMO")
        manager.beginTranslation("OTHER")
        XCTAssertTrue(manager.availableSets.isEmpty)
        XCTAssertNil(manager.activeSetId)
        XCTAssertFalse(manager.hasHighlights(for: 1001001))
    }

    func testFailedPageLoadStillShowsNewMarksAcrossSetSwitches() async throws {
        let store = try await fixture(), gate = ReadGate()
        let manager = HighlightManager(database: store, beforeRead: gate.beforeRead)
        await manager.loadHighlights(forChapters: [first], translation: "DEMO")
        gate.refuse = true
        await manager.loadHighlights(forChapters: [second], translation: "DEMO")
        XCTAssertTrue(manager.loadFailed)
        XCTAssertFalse(manager.hasHighlights(for: 1001001))
        let added = try manager.addHighlight(ref: 1002001, startChar: 5, endChar: 9,
                                             style: .highlight, color: .yellow, to: manager.target)
        let id = try XCTUnwrap(added.id)
        XCTAssertEqual(manager.getHighlights(for: 1002001).first?.id, id)
        manager.selectSet("b")
        XCTAssertFalse(manager.hasHighlights(for: 1002001))
        manager.selectSet("a")
        XCTAssertEqual(manager.getHighlights(for: 1002001).first?.id, id)
        await manager.writeTail?.value
        XCTAssertNil(manager.writeFailure)
        let saved = try await HighlightStore(database: store).marks(setId: "a", refs: [1002001])
        XCTAssertEqual(saved[1002001]?.map(\.sc), [5])
    }

    func testDeletingActiveSetSurvivesFailedReload() async throws {
        let gate = ReadGate()
        let manager = HighlightManager(database: try await fixture(), beforeRead: gate.beforeRead)
        await manager.loadHighlights(forChapters: [first], translation: "DEMO")
        let deleted = manager.target
        gate.refuse = true
        try await manager.deleteHighlightSet(id: "a")
        XCTAssertTrue(manager.loadFailed)
        XCTAssertEqual(manager.availableSets.map(\.id), ["b"])
        XCTAssertEqual(manager.activeSetId, "b")
        XCTAssertEqual(manager.getHighlights(for: 1001001).map(\.setId), ["b"])
        XCTAssertNil(manager.cachedMarks(for: deleted, refs: [1001001]))
        XCTAssertNil(manager.themes(for: "a"))
    }

    func testFailedLoadRetriesBeforeMakingAFirstSet() async throws {
        let gate = ReadGate()
        let manager = HighlightManager(database: try await fixture(), beforeRead: gate.beforeRead)
        gate.refuse = true
        await manager.loadHighlights(forChapters: [first], translation: "DEMO")
        XCTAssertTrue(manager.loadFailed)
        XCTAssertNil(manager.pendingReload)
        XCTAssertEqual(gate.reads, 2)
        gate.refuse = false
        let target = try await manager.resolved(manager.target)
        XCTAssertEqual(target.setId, "a")
        XCTAssertTrue(manager.hasHighlights(for: 1001001))
        XCTAssertFalse(manager.loadFailed)
    }

    func testSearchRemovalChecksTheSetAndUpdatesTheShownMarks() async throws {
        let store = try await fixture()
        let manager = HighlightManager(database: store)
        await manager.loadHighlights(forChapters: [first], translation: "DEMO")
        let entry = try XCTUnwrap(manager.getHighlights(for: 1001001).first)
        let other = try await manager.removeSearchHit(entry, setId: "b")
        XCTAssertFalse(other)
        XCTAssertTrue(manager.hasHighlights(for: 1001001))
        let removed = try await manager.removeSearchHit(entry, setId: "a")
        XCTAssertTrue(removed)
        XCTAssertFalse(manager.hasHighlights(for: 1001001))
        await manager.reloadAfterExternalChange()
        XCTAssertFalse(manager.hasHighlights(for: 1001001))
    }

    /// Stop one result after the database has answered, without sleeping
    /// or occupying a worker thread.
    private actor Pause {
        let started = AsyncStream<Void>.makeStream()
        private var waiting: CheckedContinuation<Void, Never>?
        private var used = false
        func once() async {
            if used { return }
            used = true
            await withCheckedContinuation { continuation in
                waiting = continuation
                started.continuation.finish()
            }
        }
        func resume() { waiting?.resume() }
    }

    func testOlderTranslationCannotReplaceTheNewOne() async throws {
        let pause = Pause()
        let manager = HighlightManager(database: try await fixture()) { await pause.once() }
        let old = Task {
            defer { pause.started.continuation.finish() }
            await manager.loadHighlights(forChapters: [first], translation: "DEMO")
        }
        for await _ in pause.started.stream {}
        await manager.loadHighlights(forChapters: [second], translation: "OTHER")
        await pause.resume()
        await old.value
        XCTAssertEqual(manager.currentTranslationId, "OTHER")
        XCTAssertTrue(manager.availableSets.isEmpty)
        XCTAssertTrue(manager.highlightsByVerse.isEmpty)
    }

    func testEditDuringReadSurvivesPublication() async throws {
        let pause = Pause()
        let manager = HighlightManager(database: try await fixture()) { await pause.once() }
        let reading = Task {
            defer { pause.started.continuation.finish() }
            await manager.loadHighlights(forChapters: [first], translation: "DEMO")
        }
        for await _ in pause.started.stream {}
        try manager.addHighlight(ref: 1001001, startChar: 5, endChar: 8, style: .highlight,
                                 color: .pink, to: .init(setId: "a", translationId: "DEMO"))
        await pause.resume()
        await reading.value
        XCTAssertEqual(manager.getHighlights(for: 1001001).map(\.sc), [2, 5])
    }

    /// The marks made while a wipe is at the door.
    func testMarksMadeDuringAWipeWaitForHowItEnds() async throws {
        for undone in [false, true] {
            let label = "undone=\(undone)"
            let (database, _) = try UserModulesFixture.personal(in: self)
            await flip(database)
            let ref = UserModulesFixture.verse
            let door = database.personalWrites
            let manager = HighlightManager(database: database)
            await manager.loadHighlights(forChapters: [first], translation: "HEB1")
            manager.selectSet("verbs")
            let before = manager.getHighlights(for: ref).map(\.sc)
            try await door.close()

            // Both draw at once. The second names a mark not saved yet.
            let kept = try manager.addHighlight(ref: ref, startChar: 3, endChar: 5, style: .highlight, color: .pink,
                                                to: manager.target)
            let gone = try manager.addHighlight(ref: ref, startChar: 4, endChar: 6, style: .highlight, color: .blue,
                                                to: manager.target)
            XCTAssertLessThan(try XCTUnwrap(kept.id), 0, label)
            try manager.removeHighlight(gone)
            XCTAssertEqual(manager.getHighlights(for: ref).map(\.sc), before + [3], label)
            while door.waitingCount == 0 { await Task.yield() }

            if undone {
                door.reopen()
            } else {
                door.commit()
                NotificationCenter.default.post(name: .personalDataWiped, object: database)
                XCTAssertTrue(manager.getHighlights(for: ref).isEmpty, label)
            }
            await manager.writeTail?.value
            XCTAssertNil(manager.writeFailure, label)
            let held = try await HighlightStore(database: database).marks(setId: "verbs", refs: [ref])
            XCTAssertEqual(held[ref, default: []].map(\.sc).sorted(), (before + (undone ? [3] : [])).sorted(), label)
        }
    }

    /// Words chosen before a wipe, their panel still up after it. The panel's
    /// set is named as a new one would be.
    func testAPanelOpenedBeforeAWipeMarksNothing() async throws {
        let (database, _) = try UserModulesFixture.personal(in: self)
        await flip(database)
        let ref = UserModulesFixture.verse
        let manager = HighlightManager(database: database)
        await manager.loadHighlights(forChapters: [first], translation: "HEB1")
        manager.selectSet("verbs")
        let target = manager.target
        let shown = try XCTUnwrap(manager.getHighlights(for: ref).first)
        database.personalWrites.commit()
        NotificationCenter.default.post(name: .personalDataWiped, object: database)
        XCTAssertNil(manager.activeSetId)
        await manager.pendingReload?.value
        let before = try await HighlightStore(database: database).marks(setId: "verbs", refs: [ref])
        for change in [
            { _ = try manager.addHighlight(ref: ref, startChar: 3, endChar: 5, style: .highlight, color: .pink, to: target) },
            { try manager.removeHighlight(shown, since: target.since) },
            { try manager.updateHighlight(shown, newSc: 1, newEc: 2, since: target.since) },
        ] {
            XCTAssertThrowsError(try change()) {
                XCTAssertEqual($0 as? PersonalWriteEnded, .wiped)
                XCTAssertNil(HighlightPanelModel.saveErrorMessage($0))
                manager.report($0)
            }
        }
        XCTAssertNil(manager.writeFailure)
        await manager.writeTail?.value
        let after = try await HighlightStore(database: database).marks(setId: "verbs", refs: [ref])
        XCTAssertEqual(after[ref]?.map(\.sc), before[ref]?.map(\.sc))
    }

    func testAMarkRefusedWhileAWipeIsUnfinishedIsNotDrawn() async throws {
        let (database, _) = try UserModulesFixture.personal(in: self)
        await flip(database)
        let ref = UserModulesFixture.verse
        let manager = HighlightManager(database: database)
        await manager.loadHighlights(forChapters: [first], translation: "HEB1")
        manager.selectSet("verbs")
        let before = manager.getHighlights(for: ref).map(\.sc)
        database.personalWrites.leaveUnfinished()
        XCTAssertThrowsError(try manager.addHighlight(ref: ref, startChar: 3, endChar: 5, style: .highlight,
                                                      color: .pink, to: manager.target)) {
            XCTAssertEqual(HighlightPanelModel.saveErrorMessage($0),
                           "Couldn’t save the highlight. \(PersonalWriteEnded.unfinished.localizedDescription)")
            manager.report($0)
        }
        XCTAssertEqual(manager.writeFailure, PersonalWriteEnded.unfinished.localizedDescription)
        XCTAssertEqual(manager.getHighlights(for: ref).map(\.sc), before)
        XCTAssertNil(manager.writeTail)
    }

    private func flip(_ database: ModuleDatabase) async {
        await LibraryConversion(database: database, phone: database.phone,
                                support: database.documentsURL.appendingPathComponent("Support"),
                                kinds: [.highlights], exceptionDefaults: conversionDefaults()).run(nil)
        XCTAssertTrue(database.isClaimed(.highlights))
    }

    nonisolated private static func frozen(_ database: ModuleDatabase) throws -> [[Row]] {
        try database.read { db in
            try ["modules", "highlight_sets", "highlights", "highlight_themes", "personal_sync_ledger"].map {
                try Row.fetchAll(db, sql: "SELECT * FROM \($0) ORDER BY rowid")
            }
        }
    }

    func testClaimedEditsUseKeysAndLeaveOldTablesFrozen() async throws {
        let (database, _) = try UserModulesFixture.personal(in: self)
        await flip(database)
        let before = try Self.frozen(database)
        let store = HighlightStore(database: database)
        let manager = HighlightManager(database: database)
        let ref = UserModulesFixture.verse
        await manager.loadHighlights(forChapters: [first], translation: "HEB1")
        manager.selectSet("verbs")
        let entries = manager.getHighlights(for: ref)
        XCTAssertEqual(entries.map(\.sc), [0, 7])
        var stale = try XCTUnwrap(entries.first)
        stale.id = entries.last?.id
        try manager.removeHighlight(stale)
        XCTAssertEqual(manager.getHighlights(for: ref).map(\.sc), [7])
        try manager.updateHighlight(XCTUnwrap(entries.last), newSc: 8, newEc: 11)
        let theme = HighlightTheme(setId: "verbs", color: .blue, style: .underlineDotted, name: "Blue")
        manager.changeTheme(theme)
        await manager.loadSetsForTranslation("HEB1", chapters: [first])
        XCTAssertEqual(manager.getHighlights(for: ref).map(\.sc), [8])
        XCTAssertEqual(manager.themes(for: "verbs")?.contains(theme), true)
        manager.changeTheme(theme, removing: true)
        try manager.removeHighlightsForVerse(ref: ref)
        await manager.writeTail?.value
        let rows = try await store.marks(setId: "verbs", refs: [ref])
        XCTAssertTrue(rows[ref, default: []].isEmpty)
        let again = try await store.passage(translation: "HEB1", chapters: [first])
        XCTAssertFalse(again.themes[LampExactID("verbs"), default: []].contains(theme))
        let made = try await manager.createHighlightSet(name: "New")
        XCTAssertEqual(made.moduleId, "")
        let next = try await manager.createHighlightSet(name: "Next")
        XCTAssertEqual(next.moduleId, "")
        XCTAssertNotEqual(made.id, next.id)
        try await manager.deleteHighlightSet(id: made.id)
        let deleted = try await store.set(id: made.id)
        XCTAssertNil(deleted)
        XCTAssertNil(manager.writeFailure)
        XCTAssertEqual(try Self.frozen(database), before)
    }

    func testClaimedTapDrawsImmediatelyAndReadWaitsForFIFO() async throws {
        let (database, _) = try UserModulesFixture.personal(in: self)
        await flip(database)
        let manager = HighlightManager(database: database)
        await manager.loadHighlights(forChapters: [first], translation: "HEB1")
        manager.selectSet("verbs")
        let ref = 1001000
        let mark = try manager.addHighlight(ref: ref, startChar: 0, endChar: 2, style: .highlight,
                                            color: .pink, to: manager.target)
        XCTAssertLessThan(try XCTUnwrap(mark.id), 0)
        XCTAssertEqual(manager.getHighlights(for: ref).map(\.sc), [0])
        try manager.removeHighlight(mark)
        XCTAssertFalse(manager.hasHighlights(for: ref))
        try manager.addHighlight(ref: ref, startChar: 3, endChar: 7, style: .highlight,
                                 color: .green, to: manager.target)
        XCTAssertEqual(manager.getHighlights(for: ref).map(\.sc), [3])
        await manager.loadSetsForTranslation("HEB1", chapters: [first])
        XCTAssertEqual(manager.getHighlights(for: ref).map(\.sc), [3])
        XCTAssertGreaterThan(try XCTUnwrap(manager.getHighlights(for: ref).first?.id), 0)
        await manager.writeTail?.value
        let saved = try await database.phone.library.verseHighlights(setIDs: ["verbs"], references: [ref])
        XCTAssertEqual(saved.map(\.startOffset), [3])
    }

    func testClaimedAddOfAlreadyVisibleKeyLeavesOneCopy() async throws {
        let (database, _) = try UserModulesFixture.personal(in: self)
        await flip(database)
        let manager = HighlightManager(database: database)
        await manager.loadHighlights(forChapters: [first], translation: "OTHER")
        let ref = 1001001
        let target = HighlightManager.Target(setId: "blank", translationId: nil)
        let mark = try manager.addHighlight(ref: ref, startChar: 4, endChar: 8, style: .highlight,
                                            color: .pink, to: target)
        let key = try XCTUnwrap(mark.libraryKey)
        XCTAssertEqual(manager.getHighlights(for: ref).map(\.libraryKey), [key])

        // The trailing part of a split can match a mark already on screen.
        try manager.addHighlight(ref: ref, startChar: 4, endChar: 8, style: .highlight,
                                 color: .pink, to: target)
        XCTAssertEqual(manager.getHighlights(for: ref).map(\.libraryKey), [key])
        await manager.writeTail?.value
        XCTAssertNil(manager.writeFailure)
        let saved = try await database.phone.library.verseHighlights(setIDs: ["blank"])
        XCTAssertEqual(saved.map(\.key), [key])
    }

    @concurrent private func execute(_ sql: String, in library: LampLibrary) async throws {
        let queue = try DatabaseQueue(path: library.rootURL.appendingPathComponent("UserData.sqlite").path)
        try await queue.write { try $0.execute(sql: sql) }
        try queue.close()
    }

    func testFailedMoveKeepsOnlyOriginalSpanAndLedger() async throws {
        // Refuse each half separately. A save-first implementation leaks the
        // destination on DELETE failure, a delete-first one loses the source on INSERT failure.
        for operation in ["INSERT", "DELETE"] {
            let database = try await Task.detached { try UserModulesFixture.personal(in: self).0 }.value
            await flip(database)
            let library = database.phone.library
            let original = try await library.saveVerseHighlight(inExistingSet: .init(
                setID: "blank", reference: 1001001, startOffset: 1, endOffset: 4, color: "ABCDEF"
            ))
            let before = try await library.personalDeletionLedger()
            try await execute("""
                CREATE TRIGGER refuse_move BEFORE \(operation) ON highlights
                BEGIN SELECT RAISE(ABORT, 'refused move'); END
                """, in: library)
            do {
                try await HighlightStore(database: database).writeLibrary(.move(HighlightEntry(original), 2, 6))
                XCTFail("Expected \(operation) to fail")
            } catch let error as GRDB.DatabaseError {
                XCTAssertEqual(error.message, "refused move")
            }
            let rows = try await library.verseHighlights(setIDs: ["blank"])
            let after = try await library.personalDeletionLedger()
            XCTAssertEqual(rows, [original], operation)
            XCTAssertEqual(after, before, operation)
        }
    }

    /// A new colour over marks in two verses, and a mark cut in two, are each
    /// saved whole. Refused at any step, the words keep just what they had.
    func testAMarkReplacedIsAsItWasWhenAnyPartOfTheSaveFails() async throws {
        let first = 1_001_001, second = 1_001_002
        typealias Way = (name: String, refuse: String, change: (HighlightManager, [HighlightEntry]) throws -> Void)
        func recolour(_ manager: HighlightManager, _ marks: [HighlightEntry]) throws {
            _ = try manager.mark([first, second].map { HighlightSpan(ref: $0, sc: 0, ec: 10) }, style: .highlight, color: .green,
                                 to: manager.target, replacing: Dictionary(grouping: marks, by: \.ref))
        }
        func split(_ manager: HighlightManager, _ marks: [HighlightEntry]) throws {
            try manager.cut(marks[0], to: [(1, 3), (6, 9)], since: manager.since)
        }
        let ways: [Way] = [
            ("the first new colour", "INSERT ON highlights WHEN NEW.ref = \(first)", recolour),
            ("the second new colour", "INSERT ON highlights WHEN NEW.ref = \(second)", recolour),
            ("the first old mark", "DELETE ON highlights WHEN OLD.ref = \(first)", recolour),
            ("the second old mark", "DELETE ON highlights WHEN OLD.ref = \(second)", recolour),
            ("the first part", "INSERT ON highlights WHEN NEW.sc = 1", split),
            ("the second part", "INSERT ON highlights WHEN NEW.sc = 6", split),
            ("the whole", "DELETE ON highlights", split)
        ]
        for way in ways {
            let database = try await Task.detached { try UserModulesFixture.personal(in: self).0 }.value
            await flip(database)
            let library = database.phone.library
            for (ref, color) in [(first, HighlightColor.pink), (second, .yellow)] {
                try await library.saveVerseHighlight(inExistingSet: .init(
                    setID: "blank", reference: ref, startOffset: 1, endOffset: 9, color: color.hex
                ))
            }
            let before = try await library.verseHighlights(setIDs: ["blank"])
            let ledger = try await library.personalDeletionLedger()
            try await execute("CREATE TRIGGER refuse_part BEFORE \(way.refuse) BEGIN SELECT RAISE(ABORT, 'refused'); END",
                              in: library)
            let writes = HighlightWrites(database: database), manager = HighlightManager(writes: writes)
            var passes = 0
            writes.requestPass = { passes += 1 }
            await manager.loadHighlights(forChapters: [self.first], translation: "OTHER")
            func shown() -> [HighlightEntry] { [first, second].flatMap { manager.getHighlights(for: $0) } }
            let marks = shown()
            XCTAssertEqual(marks.count, 2)
            try way.change(manager, marks)
            XCTAssertNotEqual(shown().map(\.key), marks.map(\.key), way.name)
            await writes.writeTail?.value
            await manager.pendingReload?.value
            XCTAssertTrue(writes.writeFailure?.hasPrefix("Couldn’t save the highlight.") ?? false, way.name)
            let rows = try await library.verseHighlights(setIDs: ["blank"]), after = try await library.personalDeletionLedger()
            XCTAssertEqual(rows, before, way.name)
            XCTAssertEqual(after, ledger, way.name)
            XCTAssertEqual(shown().map(\.key), marks.map(\.key), way.name)
            XCTAssertEqual(passes, 0, way.name)
        }
    }

    /// The same change where nothing refuses it.
    func testAColourOverMarksInTwoVersesTakesTheirPlace() async throws {
        let database = try await fixture { store in
            try store.saveHighlight(HighlightEntry(setId: "a", ref: 1001002, sc: 1, ec: 9, color: .pink))
        }
        let writes = HighlightWrites(database: database), reader = HighlightManager(writes: writes)
        await reader.loadHighlights(forChapters: [first], translation: "DEMO")
        _ = try reader.mark([HighlightSpan(ref: 1001001, sc: 0, ec: 8), HighlightSpan(ref: 1001002, sc: 0, ec: 10)],
                            style: .highlight, color: .green, to: reader.target, replacing: reader.highlightsByVerse)
        await writes.writeTail?.value
        XCTAssertNil(writes.writeFailure)
        let rows = try await database.phone.library.verseHighlights(setIDs: ["a"])
        XCTAssertEqual(rows.map { [$0.reference, $0.startOffset, $0.endOffset] }, [[1001001, 0, 8], [1001002, 0, 10]])
        XCTAssertEqual(rows.map(\.color), [HighlightColor.green.hex, HighlightColor.green.hex])
        XCTAssertEqual([1001001, 1001002].map { reader.getHighlights(for: $0).map(\.ec) }, [[8], [10]])
    }

    /// What was drawn over a mark stays over its parts, as it is read back.
    func testThePartsOfAMarkAreDrawnWhereItWas() async throws {
        let database = try await fixture()
        let writes = HighlightWrites(database: database), reader = HighlightManager(writes: writes)
        await reader.loadHighlights(forChapters: [first], translation: "DEMO")
        try reader.addHighlight(ref: 1001001, startChar: 0, endChar: 30, style: .highlight, color: .green, to: reader.target)
        try reader.addHighlight(ref: 1001001, startChar: 5, endChar: 8, style: .highlight, color: .pink, to: reader.target)
        let whole = try XCTUnwrap(reader.getHighlights(for: 1001001).first { $0.ec == 30 })
        try reader.cut(whole, to: [(0, 10), (20, 30)], since: reader.since)
        func order() -> [[Int]] { reader.getHighlights(for: 1001001).map { [$0.sc, $0.ec] } }
        XCTAssertEqual(order(), [[2, 4], [0, 10], [20, 30], [5, 8]])
        await writes.writeTail?.value
        XCTAssertNil(writes.writeFailure)
    }

    /// Each part of an imported mark keeps its colour as it is stored, so it
    /// meets a part that is there already.
    func testAMarkCutInTwoKeepsItsStoredColour() async throws {
        let database = try await fixture(), library = database.phone.library
        for (sc, ec) in [(6, 20), (6, 9)] {
            try await library.saveVerseHighlight(inExistingSet: .init(
                setID: "a", reference: 1001001, startOffset: sc, endOffset: ec, color: "salmon"
            ))
        }
        let writes = HighlightWrites(database: database), reader = HighlightManager(writes: writes)
        await reader.loadHighlights(forChapters: [first], translation: "DEMO")
        let whole = try XCTUnwrap(reader.getHighlights(for: 1001001).first { $0.ec == 20 })
        try reader.cut(whole, to: [(6, 9), (12, 20)], since: reader.since)
        await writes.writeTail?.value
        XCTAssertNil(writes.writeFailure)
        let rows = try await library.verseHighlights(setIDs: ["a"]).filter { $0.startOffset > 5 }
        XCTAssertEqual(rows.map { [$0.startOffset, $0.endOffset] }, [[6, 9], [12, 20]])
        XCTAssertEqual(rows.map(\.color), ["salmon", "salmon"])
    }

    /// Gone from the library but still on the page, it isn't brought back in
    /// parts.
    func testAMarkThatHasGoneIsNotCutInTwo() async throws {
        let database = try await fixture(), library = database.phone.library
        let writes = HighlightWrites(database: database), reader = HighlightManager(writes: writes)
        var passes = 0
        writes.requestPass = { passes += 1 }
        await reader.loadHighlights(forChapters: [first], translation: "DEMO")
        let shown = try XCTUnwrap(reader.getHighlights(for: 1001001).first)
        try await library.deleteVerseHighlight(key: XCTUnwrap(shown.libraryKey))
        try reader.cut(shown, to: [(2, 3), (3, 4)], since: reader.since)
        await writes.writeTail?.value
        await reader.pendingReload?.value
        XCTAssertNotNil(writes.writeFailure)
        XCTAssertEqual(passes, 0)
        XCTAssertFalse(reader.hasHighlights(for: 1001001))
        let rows = try await library.verseHighlights(setIDs: ["a"])
        XCTAssertTrue(rows.isEmpty)
    }

    /// The same words and colour again, in a set folded into another with no
    /// reader told, or stored twice: one mark, and no deletion of it.
    func testTheSameMarkMadeAgainStaysOnce() async throws {
        for folded in [false, true] {
            let database = try await fixture(), library = database.phone.library
            let writes = HighlightWrites(database: database), reader = HighlightManager(writes: writes)
            await reader.loadHighlights(forChapters: [first], translation: "DEMO")
            let target = reader.target, set = folded ? "b" : "a"
            XCTAssertEqual(target.setId, "a")
            let key = LampVerseHighlightKey(setID: set, reference: 1001001, startOffset: 2, endOffset: 4, color: HighlightColor.yellow.hex)
            if folded {
                let fold = try await library.foldHighlightSet("a", into: "b")
                XCTAssertNotNil(fold)
                await writes.externalChange()
            } else {
                try await library.saveVerseHighlight(inExistingSet: key)
            }
            _ = try await reader.mark([HighlightSpan(ref: 1001001, sc: 2, ec: 4)], style: .highlight, color: .yellow, to: target)
            await writes.writeTail?.value
            XCTAssertNil(writes.writeFailure)
            let rows = try await library.verseHighlights(setIDs: [set], references: [1001001])
            XCTAssertEqual(rows.map(\.key), [key], "folded=\(folded)")
            let ledger = try await library.personalDeletionLedger()
            XCTAssertNil(ledger.entries(of: .highlight)[key.ledgerKey]?.deletedAt, "folded=\(folded)")
        }
    }

    /// Each change asks for one pass, and leaves just what it says.
    func testEveryChangeAsksForAPassOnce() async throws {
        let database = try await fixture(), library = database.phone.library
        let writes = HighlightWrites(database: database), reader = HighlightManager(writes: writes)
        await reader.loadHighlights(forChapters: [first], translation: "DEMO")
        var passes = 0
        writes.requestPass = { passes += 1 }
        func mark(_ sc: Int, _ ec: Int, _ color: HighlightColor) throws {
            _ = try reader.mark([HighlightSpan(ref: 1001001, sc: sc, ec: ec)], style: .highlight, color: color,
                                to: reader.target, replacing: [1001001: reader.getHighlights(for: 1001001)])
        }
        func shown() throws -> HighlightEntry { try XCTUnwrap(reader.getHighlights(for: 1001001).first) }
        let changes: [(name: String, rows: [[Int]], change: () async throws -> Void)] = [
            ("a mark beside it", [[2, 4], [20, 24]], { try mark(20, 24, .pink) }),
            ("one over both", [[1, 30]], { try mark(1, 30, .green) }),
            ("the same again", [[1, 30]], { try mark(1, 30, .green) }),
            ("cut in two", [[1, 8], [12, 30]], { try reader.cut(shown(), to: [(1, 8), (12, 30)], since: reader.since) }),
            ("cut short", [[1, 6], [12, 30]], { try reader.cut(shown(), to: [(1, 6)], since: reader.since) }),
            ("cut away", [[12, 30]], { try reader.cut(shown(), to: [], since: reader.since) }),
            ("a verse cleared", [], { try reader.removeHighlightsForVerse(ref: 1001001) }),
            ("one more", [[3, 5]], { try mark(3, 5, .pink) }),
            ("removed in Search", [], { _ = try await reader.removeSearchHit(shown(), setId: "a") }),
            ("a theme", [], { reader.changeTheme(HighlightTheme(setId: "a", color: .pink, style: .highlight, name: "Promise")) }),
            ("a set", [], { _ = try await writes.makeSet(name: "New", translationId: "DEMO", since: writes.since) })
        ]
        for (name, rows, change) in changes {
            passes = 0
            try await change()
            await writes.writeTail?.value
            XCTAssertNil(writes.writeFailure, name)
            XCTAssertEqual(passes, 1, name)
            let saved = try await extents(in: database)
            XCTAssertEqual(saved, rows, name)
            if name != "a set" { XCTAssertEqual(reader.getHighlights(for: 1001001).map(\.sc).sorted(), rows.map { $0[0] }, name) }
        }
        let other = try await library.verseHighlights(setIDs: ["b"])
        XCTAssertEqual(other.map(\.startOffset), [2, 1])
    }

    /// A set folded into another as it is being deleted stays with its marks
    /// in the other, and no file is queued for removal.
    func testASetFoldedAsItIsDeletedIsLeftAlone() async throws {
        for (folds, byModule) in [(false, false), (true, false), (true, true)] {
            let database = try await fixture { store in
                try store.saveHighlight(HighlightEntry(setId: "a", ref: 1001002, sc: 7, ec: 9, color: .pink))
            }
            let library = database.phone.library
            try await database.write {
                try SyncFileRecord(source: UserModulesFixture.source, path: "Highlights/a.lamp", updatedAt: 1).save($0)
            }
            var store = HighlightStore(database: database)
            if folds {
                store.beforeDeletion = {
                    let fold = try await library.foldHighlightSet("a", into: "b")
                    XCTAssertNotNil(fold)
                }
            }
            if byModule {
                do {
                    try await store.deleteModule(id: "a", source: UserModulesFixture.source)
                    XCTFail("A set that was left alone was said to be deleted")
                } catch ModuleSyncError.moduleNotFound("a") {}
            } else {
                let deletion = try await store.deleteSet(id: "a", source: UserModulesFixture.source)
                XCTAssertEqual(deletion?.moduleIDs, folds ? nil : ["a"])
            }
            let queued = LampSyncRemovedModules.load(fromLibraryAt: library.rootURL).removedAt.count
                + (try database.pendingManifestChanges(source: UserModulesFixture.source).count)
            XCTAssertEqual(queued, folds ? 0 : 1)
            let sets = try await library.highlightSets()
            XCTAssertEqual(sets.map(\.id), ["b"])
            let kept = try await library.verseHighlights(setIDs: ["b"])
            XCTAssertEqual(kept.map(\.startOffset), folds ? [2, 7, 1] : [2, 1], "What the other had comes with it")
            let ledger = try await library.personalDeletionLedger()
            XCTAssertNil(ledger.entries(of: .highlightSet)["b"]?.deletedAt)
        }
    }

    /// The editor of a theme can be open while its set is folded into another.
    func testAThemeOpenedBeforeItsSetWasFoldedIsChangedInTheOther() async throws {
        for removing in [false, true] {
            let database = try await fixture(), kept = TemporaryDefaults()
            let writes = HighlightWrites(database: database, preferences: kept.defaults), reader = HighlightManager(writes: writes)
            await reader.loadHighlights(forChapters: [first], translation: "DEMO")
            var theme = try XCTUnwrap(reader.themes(for: "a")?.first)
            let fold = try await database.phone.library.foldHighlightSet("a", into: "b")
            await writes.applyFolds([try XCTUnwrap(fold)], defaults: kept.defaults)
            await reader.pendingReload?.value
            theme.name = "Promise"
            writes.changeTheme(theme, removing: removing, since: writes.since)
            XCTAssertEqual(reader.themes(for: "b")?.map(\.name), removing ? [] : ["Promise"])
            await writes.writeTail?.value
            XCTAssertNil(writes.writeFailure)
            let saved = try await database.phone.library.highlightThemes(setID: "b")
            XCTAssertEqual(saved.map(\.name), removing ? [] : ["Promise"])
        }
    }

    func testAddAfterPassDeletesCheckedSetPublishesFailure() async throws {
        let database = try await Task.detached { try UserModulesFixture.personal(in: self).0 }.value
        await flip(database)
        let library = database.phone.library
        let manager = HighlightManager(database: database)
        await manager.loadHighlights(forChapters: [first], translation: "OTHER")
        let target = manager.target
        XCTAssertEqual(target.setId, "blank")
        var incoming = LampPersonalDeletionLedger()
        incoming.recordDeletion(.highlightSet, "blank", at: 4_000_000_000_000)
        try await library.mergePersonalDeletionLedger(incoming)
        try await library.applyPersonalDeletionLedger()
        let sets = try await library.highlightSets()
        XCTAssertFalse(sets.contains { $0.id == "blank" })

        try manager.addHighlight(ref: 1001001, startChar: 1, endChar: 4, style: .highlight, color: .pink, to: target)
        await manager.writeTail?.value
        await manager.pendingReload?.value
        let error = LampLibraryError.highlightSetNotFound("blank")
        XCTAssertEqual(manager.writeFailure, "Couldn’t save the highlight. \(error.localizedDescription)")
        let after = try await library.highlightSets()
        let rows = try await library.verseHighlights(setIDs: ["blank"])
        XCTAssertFalse(after.contains { $0.id == "blank" })
        XCTAssertTrue(rows.isEmpty)
        XCTAssertFalse(manager.hasHighlights(for: 1001001))
    }

    func testRemoveDeletesBothCopiesAndRecordsOneDeletion() async throws {
        let database = try await Task.detached { try UserModulesFixture.personal(in: self).0 }.value
        await flip(database)
        let library = database.phone.library
        let key = LampVerseHighlightKey(setID: "blank", reference: 1001001, startOffset: 1, endOffset: 4,
                                        style: .underlineSolid, color: "ABCDEF")
        let original = try await library.saveVerseHighlight(inExistingSet: key)
        try await library.saveVerseHighlight(inExistingSet: key)
        // The ledger upserts, so counting final rows alone would miss a second write.
        try await execute("""
            CREATE TRIGGER refuse_repeat BEFORE UPDATE OF deleted_at ON personal_sync_ledger
            WHEN OLD.kind = 'highlight' AND OLD.deleted_at IS NOT NULL
            BEGIN SELECT RAISE(ABORT, 'repeat deletion'); END
            """, in: library)
        let manager = HighlightManager(database: database)
        await manager.loadHighlights(forChapters: [first], translation: "OTHER")
        let copies = try await library.verseHighlights(setIDs: ["blank"])
        XCTAssertEqual(copies.map(\.key), [key, key])
        XCTAssertEqual(manager.getHighlights(for: key.reference).count, 1)
        try manager.removeHighlight(HighlightEntry(original))
        await manager.writeTail?.value
        XCTAssertNil(manager.writeFailure)
        XCTAssertFalse(manager.hasHighlights(for: key.reference))
        let rows = try await library.verseHighlights(setIDs: ["blank"])
        XCTAssertTrue(rows.isEmpty)
        let ledger = try await library.personalDeletionLedger()
        let deleted = ledger.entries(of: .highlight).filter { $0.value.deletedAt != nil }
        XCTAssertEqual(deleted.keys.map { LampExactID($0) }, [LampExactID(key.ledgerKey)])
    }

    func testClaimedMoveMergesAndSearchRemovesEveryCopy() async throws {
        let database = try await Task.detached { try UserModulesFixture.personal(in: self).0 }.value
        await flip(database)
        let library = database.phone.library
        let source = try await library.saveVerseHighlight(inExistingSet: .init(
            setID: "blank", reference: 1001001, startOffset: 1, endOffset: 4
        ))
        try await library.saveVerseHighlight(inExistingSet: source.key)
        let destination = try await library.saveVerseHighlight(inExistingSet: .init(
            setID: "blank", reference: 1001001, startOffset: 2, endOffset: 6
        ))
        let copy = try await library.saveVerseHighlight(inExistingSet: destination.key)
        let manager = HighlightManager(database: database)
        await manager.loadHighlights(forChapters: [first], translation: "OTHER")
        try manager.updateHighlight(HighlightEntry(source), newSc: 2, newEc: 6)
        await manager.writeTail?.value
        XCTAssertNil(manager.writeFailure)
        let expected = Set([destination.id, copy.id])
        XCTAssertEqual(manager.getHighlights(for: source.reference).compactMap(\.id), [copy.id])
        let merged = try await library.verseHighlights(setIDs: ["blank"])
        XCTAssertEqual(Set(merged.map(\.id)), expected)

        var stale = HighlightEntry(destination)
        stale.style = 91
        let wrongStyle = try await manager.removeSearchHit(stale, setId: "blank")
        XCTAssertFalse(wrongStyle)
        let removed = try await manager.removeSearchHit(HighlightEntry(destination), setId: "blank")
        XCTAssertTrue(removed)
        XCTAssertFalse(manager.hasHighlights(for: source.reference))
        let remaining = try await library.verseHighlights(setIDs: ["blank"])
        XCTAssertTrue(remaining.isEmpty)
    }

    func testRefusedSaveReloadsAndReportsFailure() async throws {
        let (database, _) = try UserModulesFixture.personal(in: self)
        await flip(database)
        let manager = HighlightManager(database: database)
        await manager.loadHighlights(forChapters: [first], translation: "OTHER")
        try await database.phone.library.deleteHighlightSet(id: "blank")
        try manager.addHighlight(ref: 1001001, startChar: 0, endChar: 2, style: .highlight,
                                 color: .pink, to: manager.target)
        XCTAssertTrue(manager.hasHighlights(for: 1001001))
        await manager.writeTail?.value
        await manager.pendingReload?.value
        XCTAssertNotNil(manager.writeFailure)
        XCTAssertFalse(manager.hasHighlights(for: 1001001))
        let sets = try await database.phone.library.highlightSets(translationID: "OTHER")
        XCTAssertTrue(sets.isEmpty)
    }

    @concurrent nonisolated func testModuleListRenameAndDeleteUseLiveOwners() async throws {
        let (database, _) = try UserModulesFixture.personal(in: self)
        await flip(database)
        let store = HighlightStore(database: database)
        let registry = database.registry
        XCTAssertNil(try registry.getModule(id: "verbs"))
        XCTAssertFalse(try registry.getAllModules().contains { $0.type == .highlights })
        XCTAssertTrue(try registry.getAllModules(type: .highlights).isEmpty)
        XCTAssertTrue(try registry.allIDs().contains("verbs"))
        let rows = try await store.listing()
        let row = try XCTUnwrap(rows.first { $0.set.id == "blank" })
        XCTAssertEqual(rows.first { $0.set.id == "verbs" }?.count, 2)
        var module = row.module
        module.name = "Renamed"
        try await store.rename(module)
        let renamed = try await store.set(id: "blank")
        XCTAssertEqual(renamed?.name, "Renamed")
        // Conversion preserved a module name, but this phone never synced its file.
        XCTAssertTrue(try database.syncSources(recording: "Highlights/empty.lamp").isEmpty)
        try await ModuleDeletion(type: .highlights, moduleID: "empty", name: module.name).perform(in: database)
        XCTAssertTrue(LampSyncRemovedModules.load(fromLibraryAt: database.phone.library.rootURL).removedAt.isEmpty)
        XCTAssertTrue(try database.pendingManifestChanges(source: UserModulesFixture.source).isEmpty)
        let after = try await store.listing()
        XCTAssertFalse(after.contains { $0.set.id == "blank" })
        XCTAssertEqual(try database.getHighlightSet(id: "blank")?.name, "Empty")
    }

    func testPickedHighlightsBecomePersonalRowsWithoutInstallation() async throws {
        let (database, _) = try UserModulesFixture.personal(in: self)
        await flip(database)
        let manager = ModuleSyncManager.forPass(in: database)
        let url = database.documentsURL.appendingPathComponent("picked.lamp")
        let set = HighlightSet(id: "hand", moduleId: "picked", name: "Study", translationId: "HEB1")
        try ModuleSyncManager.highlightsArchive(set, moduleID: "picked", highlights: [
            HighlightEntry(setId: "hand", ref: 1001001, sc: 1, ec: 5)
        ], themes: []).write(to: url)
        let document = try await ModuleSyncManager.readDocument(at: url)
        try await manager.importDocument(document)
        let name = await manager.existingModuleName(of: document)
        XCTAssertEqual(name, "Study")
        let files = try await database.phone.library.installedModuleFiles()
        XCTAssertFalse(files.contains { $0.module.kind == .highlights })
        let held = try await HighlightStore(database: database).set(id: "hand")
        XCTAssertEqual(held?.moduleId, "picked")
        let marks = try await database.phone.library.verseHighlights(setIDs: ["hand"])
        XCTAssertEqual(marks.map(\.startOffset), [1])
        XCTAssertNil(try database.getHighlightSet(id: "hand"))
    }

    @concurrent nonisolated func testDeletingPickedHighlightsWithAnUnpublishableNameStaysLocal() async throws {
        let database = try UserModulesFixture.empty(in: self)
        await flip(database)
        // The archive's own ID can start with a dot even when the picked filename doesn't.
        let url = database.documentsURL.appendingPathComponent("study.lamp")
        let set = HighlightSet(id: "hand", moduleId: ".study", name: "Study", translationId: "HEB1")
        try ModuleSyncManager.highlightsArchive(set, moduleID: set.moduleId, highlights: [
            HighlightEntry(setId: set.id, ref: 1001001, sc: 1, ec: 5)
        ], themes: []).write(to: url)
        let manager = ModuleSyncManager.forPass(in: database)
        await manager.initialConflictLoad?.value
        try await manager.importModuleFromFile(url: url, moduleType: .highlights)
        let store = HighlightStore(database: database)
        let imported = try await store.set(id: set.id)
        XCTAssertEqual(imported?.moduleId, set.moduleId)
        let deletion = try await store.deleteSet(id: set.id)
        XCTAssertEqual(deletion?.moduleIDs, [])
        let after = try await store.set(id: set.id)
        XCTAssertNil(after)
        let ledger = try await database.phone.library.personalDeletionLedger()
        XCTAssertNil(ledger.entry(.highlightSet, set.id)?.deletedAt)
    }

    private final class Verses: TranslationDatabase {
        override func getVerseTexts(translationId: String, refs: Set<Int>) throws -> [Int: String] {
            Dictionary(uniqueKeysWithValues: refs.map { ($0, "In the beginning God created") })
        }
    }

    /// One of a style this app doesn't know moves as a plain highlight.
    func testSearchRemovesAMarkStoredWithAnUnknownStyle() async throws {
        let database = try await fixture { store in
            try store.write { db in try db.execute(sql: "UPDATE highlights SET style = 91 WHERE set_id = 'a'") }
        }
        let manager = HighlightManager(database: database)
        await manager.loadHighlights(forChapters: [first], translation: "DEMO")
        let search = ModuleSearch(database: database, translationDb: Verses(userDb: database, index: StrongsIndex(dbQueue: nil)))
        let source = try await HighlightStore(database: database).searchSource()
        let hit = try await Task.detached {
            var filter = ModuleSearchFilter()
            filter.types = [.highlights]
            filter.moduleIds = ["a"]
            filter.listsHighlights = true
            return try await search.searchByKind(query: "", filter: filter, highlights: source).results.first?.highlight
        }.value
        XCTAssertEqual(hit?.style, 0)
        let removed = try await manager.removeSearchHit(XCTUnwrap(hit), setId: "a")
        XCTAssertTrue(removed)
        XCTAssertFalse(manager.hasHighlights(for: 1001001))
        let count = try await HighlightStore(database: database).count(setID: "a")
        XCTAssertEqual(count, 0)
    }

    func testFilterOptionsSkipMarkReads() async throws {
        let database = try await Task.detached { try UserModulesFixture.personal(in: self).0 }.value
        await flip(database)
        let store = HighlightStore(database: database, willReadSearchMarks: { XCTFail("Read highlight rows") })
        let options = try await store.searchSource(includeMarks: false)
        XCTAssertFalse(options.failed)
        XCTAssertTrue(options.sets.contains { $0.id == "verbs" })
        XCTAssertFalse(options.colors.isEmpty)
        XCTAssertFalse(options.themes.isEmpty)
        XCTAssertTrue(options.marks.isEmpty)
    }

    func testModuleListRenamesAndDeletesUnnamedSetsSeparately() async throws {
        let database = try await Task.detached { try UserModulesFixture.personal(in: self).0 }.value
        await flip(database)
        let store = HighlightStore(database: database)
        let ids = ["Café", "Cafe\u{301}"]
        for (index, id) in ids.enumerated() {
            try await database.phone.library.saveHighlightSet(.init(id: id, name: "Set \(index)", translationID: "DEMO"))
        }
        let rows = try await store.listing().filter { $0.set.moduleId.isEmpty }
        XCTAssertEqual(rows.count, 2)
        let targets = ModuleDeletion.distinct(rows.flatMap { row in
            ModuleListRow.highlight(.init(id: row.set.id, set: row.set, module: row.module,
                                          translationName: "DEMO", highlightCount: row.count,
                                          librarySetID: row.librarySetID)).deletions(since: 0)
        })
        XCTAssertEqual(targets.count, 2)
        for (index, row) in rows.enumerated() {
            var module = row.module
            module.name = "New \(index)"
            do { try await store.rename(module, librarySetID: row.librarySetID) }
            catch { XCTFail("Rename failed: \(error)") }
        }
        for (index, target) in targets.enumerated() {
            let current = try await store.set(id: rows[index].set.id)
            XCTAssertEqual(current?.name, "New \(index)")
            try await target.perform(in: database) {}
            let deleted = try await store.set(id: rows[index].set.id)
            XCTAssertNil(deleted)
        }
    }

    func testSearchUsesLiveMarksAndRemovesByKey() async throws {
        let (database, _) = try UserModulesFixture.personal(in: self)
        await flip(database)
        let library = database.phone.library
        let ref = UserModulesFixture.verse
        try await library.deleteVerseHighlights(setID: "verbs", reference: ref)
        let added = try await library.saveVerseHighlight(translationID: "HEB1", reference: ref,
                                                         startOffset: 12, endOffset: 16, setID: "verbs")
        let search = ModuleSearch(database: database, translationDb: Verses(userDb: database, index: StrongsIndex(dbQueue: nil)))
        let source = try await HighlightStore(database: database).searchSource()
        let page = try await Task.detached {
            var filter = ModuleSearchFilter()
            filter.types = [.highlights]
            filter.moduleIds = ["verbs"]
            filter.listsHighlights = true
            let failed = try await search.searchByKind(query: "", filter: filter, highlights: .init(failed: true))
            XCTAssertEqual(failed.unsearched, [TranslationSearchPage.library])
            return try await search.searchByKind(query: "", filter: filter, highlights: source)
        }.value
        XCTAssertEqual(page.results.compactMap { $0.highlight?.sc }, [12])
        let hit = try XCTUnwrap(page.results.first?.highlight)
        try await library.deleteVerseHighlight(id: added.id)
        try await library.saveVerseHighlight(translationID: "HEB1", reference: ref,
                                              startOffset: 12, endOffset: 16, setID: "verbs")
        try await library.saveVerseHighlight(translationID: "HEB1", reference: ref,
                                              startOffset: 12, endOffset: 16, color: "123456", setID: "verbs")
        let manager = HighlightManager(database: database)
        let removed = try await manager.removeSearchHit(hit, setId: "verbs")
        XCTAssertTrue(removed)
        let remaining = try await library.verseHighlights(setIDs: ["verbs"], references: [ref])
        XCTAssertEqual(remaining.map(\.color), ["123456"])
        XCTAssertEqual(try database.getHighlightCount(setId: "verbs"), 2)
    }

    func testPickerRefusesToDeleteADisputedModulePath() async throws {
        let (database, _) = try UserModulesFixture.personal(in: self)
        await flip(database)
        let library = database.phone.library
        try await library.recordHighlightSetModuleID("verbs", forSet: "blank")
        do {
            try await HighlightManager(database: database).deleteHighlightSet(id: "verbs")
            XCTFail("A deletion would tombstone the other live set's path")
        } catch ModuleSyncError.moduleNotEditable("verbs") {}
        let sets = try await library.highlightSets()
        XCTAssertEqual(sets.filter { $0.moduleID == "verbs" }.count, 2)
    }

    func testLegacyHandImportUsesPickedNameOnlyWhenFree() async throws {
        let (database, _) = try UserModulesFixture.personal(in: self)
        await flip(database)
        let manager = ModuleSyncManager.forPass(in: database)
        let flattened = "personal-highlights-DEMO"
        // Taken by notes still to move, too.
        try await database.phone.library.createEditableModule(kind: .notes, name: "Group", id: "group")
        XCTAssertFalse(database.isClaimed(.notes))
        for id in ["legacy", "group", flattened] {
            let set = HighlightSet(id: id == flattened ? id : "set-" + id,
                                   moduleId: id, name: "Study", translationId: "DEMO")
            let body = try ModuleSyncManager.highlightsArchive(set, moduleID: id, highlights: [], themes: [])
            let file = database.documentsURL.appendingPathComponent(id + ".sqlite")
            try LampZlib.decompress(body).write(to: file)
            let queue = try DatabaseQueue(path: file.path)
            try await queue.write { try $0.execute(sql: "DROP TABLE module_format") }
            try queue.close()
            let url = database.documentsURL.appendingPathComponent(id + ".lamp")
            try (Data(contentsOf: file) as NSData).compressed(using: .zlib).write(to: url)
            try await manager.importModuleFromFile(url: url, moduleType: .highlights)
            let sets = try await database.phone.library.highlightSets()
            let expected = id == flattened ? "personal-highlights:DEMO" : set.id
            let imported = try XCTUnwrap(sets.first { LampExactID.same($0.id, expected) })
            XCTAssertEqual(imported.moduleID, id == "group" ? nil : id)
        }
        let notes = try await database.phone.library.editableModules()
        XCTAssertEqual(notes.map(\.id), ["group"])
    }

    func testExactSetIDsKeepSeparateNamesCountsAndSearchResults() async throws {
        let (database, _) = try UserModulesFixture.personal(in: self)
        await flip(database)
        let library = database.phone.library
        let store = HighlightStore(database: database)
        let composed = "Caf\u{e9}"
        let decomposed = "Cafe\u{301}"
        for (id, name) in [(composed, "apple"), (decomposed, "Zoo")] {
            try await library.saveHighlightSet(.init(id: id, name: name, translationID: "DEMO"))
        }
        try await library.saveVerseHighlight(translationID: "DEMO", reference: 1001000,
                                              startOffset: 1, endOffset: 3, setID: decomposed)
        let set = try await store.set(id: decomposed)
        XCTAssertEqual(set?.name, "Zoo")
        let snapshot = try await store.passage(translation: "DEMO", chapters: [first])
        XCTAssertEqual(snapshot.sets.map(\.exactID), [LampExactID(decomposed), LampExactID(composed)])
        let count = try await store.count(setID: composed)
        XCTAssertEqual(count, 0)
        let source = try await store.searchSource()
        XCTAssertNil(source.marks[LampExactID(composed)])
        XCTAssertEqual(source.marks[LampExactID(decomposed)]?.map(\.reference), [1001000])
    }

    // MARK: - The panel

    private func panel(
        _ manager: HighlightManager, sc: Int = 0, ec: Int = 10, target: HighlightManager.Target? = nil
    ) -> HighlightPanelModel {
        HighlightPanelModel(
            manager: manager, spans: [.init(ref: 1001001, sc: sc, ec: ec)], target: target ?? manager.target,
            text: "", citation: "", current: manager.getHighlights(for: 1001001)
        )
    }

    /// Words highlighted in one set, the panel opened on them, another set
    /// chosen under More, then Remove.
    func testRemoveTakesTheMarksShownOnceAnotherSetIsChosen() async throws {
        let store = try await fixture { store in
            try store.saveHighlight(HighlightEntry(setId: "b", ref: 1001001, sc: 6, ec: 14, style: .underlineSolid, color: .pink))
            try store.saveHighlight(HighlightEntry(setId: "b", ref: 1001001, sc: 20, ec: 24, color: .pink))
        }
        let manager = HighlightManager(database: store)
        await manager.loadHighlights(forChapters: [first], translation: "DEMO")
        let model = panel(manager)
        XCTAssertEqual(model.current.map(\.setId), ["a"])
        XCTAssertEqual(model.color, .yellow)
        var removed: [HighlightEntry]?
        model.onRemove = { shown in
            removed = shown
            do { for entry in shown { try manager.removeHighlight(entry) } } catch { XCTFail("\(error)") }
        }

        model.useSet("b")
        XCTAssertEqual(manager.activeSetId, "b")
        XCTAssertEqual(model.target.setId, "b")
        XCTAssertEqual(model.current.map(\.setId), ["b", "b"])
        XCTAssertEqual(model.current.map(\.sc), [2, 6], "Not the one past the words")
        XCTAssertEqual(model.color, .pink, "The mark on top")
        XCTAssertEqual(model.style, .underlineSolid)
        XCTAssertEqual(model.themes.map(\.name), ["b"])
        model.remove()

        XCTAssertEqual(removed?.map(\.setId), ["b", "b"])
        await manager.writeTail?.value
        let first = try await extents(in: store), second = try await extents(of: "b", in: store)
        XCTAssertEqual(first, [[2, 4]], "The first set keeps its own")
        XCTAssertEqual(second, [[20, 24]])
        XCTAssertEqual(manager.getHighlights(for: 1001001).map(\.sc), [20])
    }

    /// What was made here covers the words exactly. What another set has over
    /// them may run past, so it goes to be cut, not removed whole.
    func testAMarkMadeInOneSetIsNotWhatRemoveTakesInAnother() async throws {
        let store = try await fixture()
        let manager = HighlightManager(database: store)
        await manager.loadHighlights(forChapters: [first], translation: "DEMO")
        let model = panel(manager)
        var removed: [HighlightEntry]?
        model.onRemove = { removed = $0 }
        model.apply(color: .green, style: .highlight)
        XCTAssertEqual(model.current.map(\.setId), ["a"])
        model.useSet("b")
        model.remove()
        XCTAssertEqual(removed?.map(\.setId), ["b"])
        manager.selectSet("a")
        XCTAssertEqual(manager.getHighlights(for: 1001001).map(\.highlightColor), [.green])
        XCTAssertEqual(manager.getHighlights(for: 1001001).map(\.ec), [10])

        // Hidden highlights aren't shown as the panel opens, nor by a set.
        manager.highlightsHidden = true
        let hidden = panel(manager)
        hidden.useSet("b")
        XCTAssertTrue(hidden.current.isEmpty)
        await manager.writeTail?.value
        XCTAssertNil(manager.writeFailure)
        let first = try await extents(in: store), second = try await extents(of: "b", in: store)
        XCTAssertEqual(first, [[0, 10]])
        XCTAssertEqual(second, [[2, 4]])
    }

    /// The mark a panel made, shortened by another window while it is open.
    /// Remove leaves it. A colour goes on the panel's words, in place of what
    /// they have now, so none is left beneath another.
    func testAPanelsOwnMarkChangedElsewhereIsLeftByRemoveAndReplacedByAColour() async throws {
        for recolours in [false, true] {
            let label = "recolours=\(recolours)"
            let store = try await oneSet([(2, 4)])
            let (writes, reader, other) = twoReaders(store)
            for each in [reader, other] { await each.loadHighlights(forChapters: [first], translation: "DEMO") }
            let model = panel(reader)
            model.onRemove = { _ in XCTFail("It was made here") }
            model.apply(color: .green, style: .highlight)
            let made = try XCTUnwrap(other.getHighlights(for: 1001001).first)
            XCTAssertEqual([made.sc, made.ec], [0, 10], label)
            try other.updateHighlight(made, newSc: 5, newEc: 10, since: other.since)
            if recolours { model.apply(color: .pink, style: .highlight) } else { model.remove() }
            await writes.writeTail?.value
            let kept = try await extents(in: store)
            XCTAssertEqual(kept, [recolours ? [0, 10] : [5, 10]], label)
            XCTAssertNil(model.highlightError, label)
            XCTAssertNil(writes.writeFailure, label)
            for each in [reader, other] {
                XCTAssertEqual(each.getHighlights(for: 1001001).map(\.sc), [recolours ? 0 : 5], label)
            }
        }
    }

    func testAThemeIsEditedOnlyInASetItsReaderHasRead() async throws {
        let store = try await fixture { try Self.saveSet("o", translation: "OTHER", in: $0) }
        let gate = ReadGate(), writes = HighlightWrites(database: store, beforeRead: gate.beforeRead)
        let reader = HighlightManager(writes: writes), other = HighlightManager(writes: writes)
        await reader.loadHighlights(forChapters: [first], translation: "DEMO")
        await other.loadHighlights(forChapters: [first], translation: "OTHER")
        XCTAssertEqual(reader.themes(for: "b")?.map(\.name), ["b"])
        XCTAssertEqual(other.themes(for: "o"), [], "Read, with none")
        XCTAssertNil(other.themes(for: "b"), "Not read")
        XCTAssertNil(other.themeEdit(setId: "b", color: .yellow, style: .highlight))
        let there = try XCTUnwrap(reader.themeEdit(setId: "b", color: .yellow, style: .highlight))
        XCTAssertEqual(there.existing?.name, "b")
        XCTAssertNil(try XCTUnwrap(reader.themeEdit(setId: "b", color: .pink, style: .highlight)).existing)

        let unread = panel(other, target: HighlightManager.Target(setId: "b", translationId: "DEMO"))
        unread.onNameTheme = { _, _, _ in XCTFail("No editor") }
        XCTAssertFalse(unread.canNameTheme)
        unread.nameTheme(color: .yellow, style: .highlight)

        // The mark's own set, whichever the reader shows once the panel closes.
        reader.selectSet("b")
        let model = panel(reader)
        var named: HighlightManager.ThemeEdit?
        model.onNameTheme = { named = reader.themeEdit(setId: $0, color: $1, style: $2) }
        model.dismiss = { then in
            reader.selectSet("a")
            then?()
        }
        model.nameTheme(color: .yellow, style: .highlight)
        XCTAssertEqual(named?.setId, "b")
        XCTAssertEqual(named?.existing?.name, "b")

        // Themes are of the set, not the chapter that couldn't be read.
        gate.refuse = true
        await reader.loadHighlights(forChapters: [second], translation: "DEMO")
        XCTAssertTrue(reader.loadFailed)
        XCTAssertEqual(reader.themes(for: "b")?.map(\.name), ["b"])
    }

    func testThePanelClosesWhenItsWordsGoAndNotWhenTheyAreReadAgain() async throws {
        let writes = HighlightWrites(database: try await fixture())
        let reader = HighlightManager(writes: writes), other = HighlightManager(writes: writes)
        await reader.loadHighlights(forChapters: [first], translation: "DEMO")
        let model = panel(reader)
        var closed = 0
        model.dismiss = { _ in closed += 1 }
        await writes.externalChange()
        await reader.loadHighlights(forChapters: [first], translation: "DEMO")
        await other.loadHighlights(forChapters: [second], translation: "DEMO")
        XCTAssertEqual(closed, 0, "The same words, or another reader's")
        await reader.loadHighlights(forChapters: [second], translation: "DEMO")
        XCTAssertEqual(closed, 1, "Another chapter")

        let next = panel(reader)
        var nextClosed = 0
        next.dismiss = { _ in nextClosed += 1 }
        reader.beginTranslation("OTHER")
        XCTAssertEqual(nextClosed, 1, "Another translation, before it is read")
    }

    func testThePanelOffersTheSetsItsWordsHadAsItOpened() async throws {
        let manager = HighlightManager(database: try await fixture())
        await manager.loadHighlights(forChapters: [first], translation: "DEMO")
        let model = panel(manager), target = manager.target
        manager.beginTranslation("OTHER")
        XCTAssertEqual(model.sets.map(\.id), ["a", "b"])
        model.useSet("b")
        XCTAssertEqual(model.target.setId, "a", "Its reader no longer has these words")
        XCTAssertNil(manager.activeSetId)
        XCTAssertTrue(panel(manager, target: target).sets.isEmpty, "Another translation's are not offered")

        await manager.loadHighlights(forChapters: [first], translation: "DEMO")
        XCTAssertTrue(panel(manager, target: HighlightManager.Target(setId: "x", translationId: "OTHER")).sets.isEmpty)
        let open = panel(manager)
        open.useSet("x")
        XCTAssertEqual(open.target.setId, manager.activeSetId)
    }

    /// The set a first mark goes to can be one a sync has just brought, which
    /// no reader has read. Naming a mark there must find the theme it has.
    func testAFirstMarksSetComesWithItsThemes() async throws {
        let store = try UserModulesFixture.empty(in: self)
        await flip(store)
        let manager = HighlightManager(database: store)
        await manager.loadHighlights(forChapters: [first], translation: "DEMO")
        XCTAssertTrue(manager.availableSets.isEmpty)
        let library = store.phone.library
        let set = try await library.ensureDefaultHighlightSet(translationID: "DEMO")
        try await library.saveHighlightTheme(
            .init(setID: set.id, color: HighlightColor.yellow.hex, style: .highlight, name: "Promise")
        )
        let target = try await manager.resolved(manager.target)
        XCTAssertEqual(target.setId, set.id)
        let edit = try XCTUnwrap(manager.themeEdit(setId: set.id, color: .yellow, style: .highlight))
        XCTAssertEqual(edit.existing?.name, "Promise")
    }

    /// The marks in such a set are there to be replaced too, whether the
    /// reader has read its passage or is still reading it.
    func testAFirstMarkReplacesWhatItCoversInASetASyncBrought() async throws {
        for loading in [false, true] {
            let label = "loading=\(loading)"
            let store = try UserModulesFixture.empty(in: self)
            await flip(store)
            let pause = Pause()
            let (writes, reader, other) = twoReaders(store) { if loading { await pause.once() } }
            let reading = Task {
                defer { pause.started.continuation.finish() }
                await reader.loadHighlights(forChapters: [first], translation: "DEMO")
            }
            if loading { for await _ in pause.started.stream {} } else { await reading.value }
            await other.loadHighlights(forChapters: [first], translation: "DEMO")
            let library = store.phone.library
            let set = try await library.ensureDefaultHighlightSet(translationID: "DEMO")
            for (sc, ec) in [(3, 5), (8, 14)] {
                _ = try await library.saveVerseHighlight(inExistingSet: .init(
                    setID: set.id, reference: 1001001, startOffset: sc, endOffset: ec, style: .highlight,
                    color: HighlightColor.pink.hex
                ))
            }

            let target = try await reader.resolved(reader.target)
            XCTAssertEqual(target.setId, set.id, label)
            XCTAssertEqual(other.getHighlights(for: 1001001).map(\.sc), [3, 8], label)
            try await reader.mark([.init(ref: 1001001, sc: 0, ec: 10)], style: .highlight, color: .green, to: target)
            await pause.resume()
            await reading.value
            await writes.writeTail?.value
            let saved = try await library.verseHighlights(setIDs: [set.id], references: [1001001])
            XCTAssertEqual(saved.map(\.startOffset).sorted(), [0, 8], label)
            for each in [reader, other] {
                XCTAssertEqual(each.getHighlights(for: 1001001).map(\.sc).sorted(), [0, 8], label)
            }
        }
    }

    // MARK: Two readers on one line

    /// The fixture with a set of another translation, "o", whose mark covers
    /// more of the same verse.
    private func withAnotherTranslation(
        adding: @Sendable (ModuleDatabase) throws -> Void = { _ in }
    ) async throws -> ModuleDatabase {
        try await fixture { store in
            try Self.saveSet("o", translation: "OTHER", in: store)
            try store.saveHighlight(HighlightEntry(setId: "o", ref: 1001001, sc: 0, ec: 9, color: .blue))
            try adding(store)
        }
    }

    private func twoReaders(
        _ database: ModuleDatabase, preferences: UserDefaults? = nil,
        beforeRead: @escaping @Sendable () async throws -> Void = {}, afterRead: @escaping @Sendable () async -> Void = {}
    ) -> (HighlightWrites, HighlightManager, HighlightManager) {
        let writes = HighlightWrites(
            database: database, preferences: preferences, beforeRead: beforeRead, afterRead: afterRead
        )
        return (writes, HighlightManager(writes: writes), HighlightManager(writes: writes))
    }

    /// Once what waits in line is written.
    private func saved(_ set: String, by writes: HighlightWrites) async throws -> [Int] {
        await writes.writeTail?.value
        return try await writes.store.marks(setId: set, refs: [1001001])[1001001, default: []].map(\.ec)
    }

    func testAnotherReadersMovesLeaveTheSetThisOneShows() async throws {
        let database = try await withAnotherTranslation()
        let (writes, a, b) = twoReaders(database)
        XCTAssertNil(a.target(in: "DEMO", chapters: [first]), "Nothing is loaded")
        await a.loadHighlights(forChapters: [first], translation: "DEMO")
        a.selectSet("b")
        await b.loadHighlights(forChapters: [first], translation: "OTHER")
        await b.loadHighlights(forChapters: [second], translation: "OTHER")
        XCTAssertEqual(b.activeSetId, "o")

        XCTAssertNil(a.target(in: "OTHER", chapters: [first]))
        XCTAssertNil(a.target(in: "DEMO", chapters: [first, second]))
        let target = try XCTUnwrap(a.target(in: "DEMO", chapters: [first]))
        XCTAssertEqual(target.setId, "b")
        XCTAssertEqual(target.translationId, "DEMO")
        try await a.mark([HighlightSpan(ref: 1001001, sc: 0, ec: 10)], style: .highlight, color: .pink, to: target)
        XCTAssertEqual(a.getHighlights(for: 1001001).map(\.ec), [10])
        let rows = try await [saved("a", by: writes), saved("b", by: writes), saved("o", by: writes)]
        XCTAssertEqual(rows, [[4], [10], [9]])
        a.beginTranslation("OTHER")
        XCTAssertNil(a.target(in: "DEMO", chapters: [first]), "On its way elsewhere")
        XCTAssertNil(a.target(in: "OTHER", chapters: [first]), "Not there yet")
    }

    func testAReadersLoadIsNotEndedByAnothers() async throws {
        let pause = Pause()
        let (_, a, b) = twoReaders(try await withAnotherTranslation()) { await pause.once() }
        let reading = Task {
            defer { pause.started.continuation.finish() }
            await a.loadHighlights(forChapters: [first], translation: "DEMO")
        }
        for await _ in pause.started.stream {}
        await b.loadHighlights(forChapters: [first], translation: "OTHER")
        XCTAssertEqual(b.getHighlights(for: 1001001).map(\.ec), [9])
        await pause.resume()
        await reading.value
        XCTAssertEqual(a.currentTranslationId, "DEMO")
        XCTAssertEqual(a.getHighlights(for: 1001001).map(\.ec), [4])
        XCTAssertEqual(b.getHighlights(for: 1001001).map(\.ec), [9])
    }

    func testAMarkRemovedInSearchGoesFromEveryReader() async throws {
        let (writes, a, b) = twoReaders(try await fixture())
        await a.loadHighlights(forChapters: [first], translation: "DEMO")
        let entry = try XCTUnwrap(a.getHighlights(for: 1001001).first)
        await b.loadHighlights(forChapters: [second], translation: "DEMO")
        b.selectSet("b")
        let removed = try await writes.removeSearchHit(entry, setId: "a")
        XCTAssertTrue(removed)
        XCTAssertFalse(a.hasHighlights(for: 1001001))
        XCTAssertEqual(b.getHighlights(for: 1002001).map(\.ec), [2], "The other's are its own")
    }

    /// Search's results are its own. A highlight that couldn't be removed is
    /// still among them, and why is the error's own sentence.
    func testAHighlightSearchCantRemoveStaysInItsResults() async throws {
        struct Full: LocalizedError { var errorDescription: String? { "The disk is full." } }
        func shown(_ entry: HighlightEntry, id: String = "hit") -> ModuleSearchResult {
            ModuleSearchResult(id: id, moduleId: entry.setId, moduleName: entry.setId, moduleType: .highlights,
                               title: "Genesis 1:1", snippet: "", verseId: entry.ref, rank: 0, highlight: entry)
        }
        let unready = try unmoved()
        let mark = HighlightEntry(setId: "a", ref: 1001001, sc: 2, ec: 4, color: .yellow)
        for (what, sentence) in [
            ("not set up", Self.notReady), ("a failed write", "The disk is full."),
            ("a wipe left unfinished", "Lamp hasn’t finished clearing this device, so nothing new can be saved."),
            ("gone already", "Highlight not found."), ("no highlight", "Highlight not found."),
        ] {
            let database = what == "not set up" ? unready : try await oneSet([(2, 4)])
            let writes = HighlightWrites(database: database), search = SearchStateManager()
            var hit = shown(mark)
            switch what {
            case "a failed write": writes.beforeLibraryWrite = { throw Full() }
            case "a wipe left unfinished": database.personalWrites.leaveUnfinished()
            case "gone already": hit = shown(HighlightEntry(setId: "a", ref: 1001001, sc: 1, ec: 4, color: .yellow))
            case "no highlight": hit.highlight = nil
            default: break
            }
            search.moduleSearchResults = [hit]
            search.moduleTotalResultCount = 1
            do {
                try await search.removeHighlight(hit, through: writes)
                XCTFail("Removed with \(what)")
            } catch { XCTAssertEqual(error.localizedDescription, sentence, what) }
            XCTAssertEqual(search.moduleSearchResults.map(\.id), ["hit"], what)
            XCTAssertEqual(search.moduleTotalResultCount, 1, what)
            // The reader beneath has nothing to say of it.
            XCTAssertNil(writes.writeFailure, what)
        }

        let database = try await oneSet([(2, 4), (6, 8)])
        let writes = HighlightWrites(database: database), search = SearchStateManager()
        let found = try await writes.store.marks(setId: "a", refs: [1001001])[1001001] ?? []
        XCTAssertEqual(found.map(\.sc), [2, 6])
        // The first is there twice, as a set holding it twice shows it.
        search.moduleSearchResults = (found + found.prefix(1)).map { shown($0, id: "\($0.sc)") }
        search.moduleTotalResultCount = 3
        try await search.removeHighlight(search.moduleSearchResults[0], through: writes)
        XCTAssertEqual(search.moduleSearchResults.map(\.id), ["6"])
        XCTAssertEqual(search.moduleTotalResultCount, 1)
        let left = try await writes.store.marks(setId: "a", refs: [1001001])
        XCTAssertEqual(left[1001001]?.map(\.sc), [6])
        // "1+" stays so until the page is read again.
        search.moduleTotalResultCount = -1
        try await search.removeHighlight(search.moduleSearchResults[0], through: writes)
        XCTAssertEqual(search.moduleSearchResults.map(\.id), [])
        XCTAssertEqual(search.moduleTotalResultCount, -1)
    }

    /// A search given no highlights reads them itself, and says where it can't.
    func testASearchThatCantReadHighlightsSaysSo() async throws {
        let database = try UserModulesFixture.empty(in: self)
        try claimCollections(database)
        try FileManager.default.createDirectory(at: database.phone.library.rootURL.appendingPathComponent("UserData.sqlite"),
                                                withIntermediateDirectories: true)
        let page = try await ModuleSearch(database: database).searchByKind(
            query: "", filter: ModuleSearchFilter(types: [.highlights], listsHighlights: true)
        )
        XCTAssertEqual(page.results.count, 0)
        XCTAssertEqual(page.unsearched, [TranslationSearchPage.library])
    }

    func testAnEditDrawsInEveryReaderInTheSameTurn() async throws {
        let (database, _) = try UserModulesFixture.personal(in: self)
        await flip(database)
        let ref = 1001000
        let (writes, a, b) = twoReaders(database)
        for reader in [a, b] {
            await reader.loadHighlights(forChapters: [first], translation: "HEB1")
            reader.selectSet("verbs")
        }
        // Nothing below waits until the turn is over.
        let mark = try a.addHighlight(ref: ref, startChar: 0, endChar: 4, style: .highlight, color: .pink, to: a.target)
        XCTAssertEqual(b.getHighlights(for: ref).map(\.ec), [4])
        try b.updateHighlight(XCTUnwrap(b.getHighlights(for: ref).first), newSc: 1, newEc: 3)
        XCTAssertEqual(a.getHighlights(for: ref).map(\.ec), [3])
        try b.removeHighlight(XCTUnwrap(b.getHighlights(for: ref).first))
        XCTAssertFalse(a.hasHighlights(for: ref))
        XCTAssertNotNil(mark.id)
        let theme = HighlightTheme(setId: "verbs", color: .blue, style: .underlineDotted, name: "Blue")
        let revision = b.themesRevision
        a.changeTheme(theme)
        XCTAssertEqual(b.themes(for: "verbs")?.contains(theme), true)
        XCTAssertGreaterThan(b.themesRevision, revision)
        await writes.writeTail?.value
        XCTAssertNil(b.writeFailure)
        let held = try await HighlightStore(database: database).marks(setId: "verbs", refs: [ref])
        XCTAssertEqual(held[ref, default: []].count, 0)
    }

    /// Its snapshot is from before the mark, whoever made it.
    func testAMarkMadeDuringAnotherReadersLoadSurvivesIt() async throws {
        let pause = Pause()
        let (_, a, b) = twoReaders(try await fixture()) { await pause.once() }
        let reading = Task {
            defer { pause.started.continuation.finish() }
            await a.loadHighlights(forChapters: [first], translation: "DEMO")
        }
        for await _ in pause.started.stream {}
        await b.loadHighlights(forChapters: [first], translation: "DEMO")
        try b.addHighlight(ref: 1001001, startChar: 5, endChar: 8, style: .highlight, color: .pink, to: b.target)
        await pause.resume()
        await reading.value
        XCTAssertEqual(a.getHighlights(for: 1001001).map(\.ec), [4, 8])
    }

    func testEachReaderHasItsOwnTranslationsSetsAndChoice() async throws {
        let (_, a, b) = twoReaders(try await withAnotherTranslation())
        await a.loadHighlights(forChapters: [first], translation: "DEMO")
        await b.loadHighlights(forChapters: [first], translation: "DEMO")
        a.selectSet("b")
        XCTAssertEqual(b.activeSetId, "a", "Another reader's choice")
        XCTAssertEqual(b.getHighlights(for: 1001001).map(\.setId), ["a"])

        await b.loadHighlights(forChapters: [first], translation: "OTHER")
        XCTAssertEqual(a.availableSets.map(\.id), ["a", "b"])
        XCTAssertEqual(b.availableSets.map(\.id), ["o"])
        b.selectSet("a")
        XCTAssertEqual(b.activeSetId, "o", "Not one of the translation shown")
        b.selectSet(nil)
        XCTAssertEqual(a.activeSetId, "b")
    }

    /// A target can be put together by hand, or outlive its passage. A set
    /// of another translation must not take its characters.
    func testAMarkNeverGoesToASetOfAnotherTranslation() async throws {
        let database = try await withAnotherTranslation()
        let manager = HighlightManager(database: database)
        let span = [HighlightSpan(ref: 1001001, sc: 0, ec: 10)]
        for shown in ["DEMO", "OTHER"] {
            await manager.loadHighlights(forChapters: [first], translation: shown)
            let wrong = HighlightManager.Target(setId: "o", translationId: "DEMO", since: manager.since)
            XCTAssertNil(manager.cachedMarks(for: wrong, refs: [1001001]), shown)
            do {
                try await manager.mark(span, style: .highlight, color: .pink, to: wrong)
                XCTFail("Saved over the other translation's with \(shown) shown")
            } catch HighlightError.noActiveSet {}
            let others = try await saved("o", by: manager.writes)
            XCTAssertEqual(others, [9], shown)
        }
        // A set of its own still takes one, whatever is shown.
        try await manager.mark(span, style: .highlight, color: .pink,
                               to: .init(setId: "b", translationId: "DEMO", since: manager.since))
        let own = try await saved("b", by: manager.writes)
        XCTAssertEqual(own, [10])
    }

    func testAnExternalChangeIsReadByEveryReader() async throws {
        let database = try await withAnotherTranslation()
        let (writes, a, b) = twoReaders(database)
        await a.loadHighlights(forChapters: [first], translation: "DEMO")
        await b.loadHighlights(forChapters: [first], translation: "OTHER")
        try await bring(HighlightEntry(setId: "a", ref: 1001001, sc: 6, ec: 8), to: database)
        try await bring(HighlightEntry(setId: "o", ref: 1001001, sc: 10, ec: 12), to: database)
        await writes.externalChange()
        XCTAssertEqual(a.getHighlights(for: 1001001).map(\.ec), [4, 8])
        XCTAssertEqual(b.getHighlights(for: 1001001).map(\.ec), [9, 12])
        XCTAssertNil(a.pendingReload)
    }

    /// The notice a sync pass or an import gives, which the app's own readers
    /// hear. These are given a notification centre with nobody else in it.
    func testASyncsNoticeOfHighlightsIsReadByOpenReaders() async throws {
        let database = try await fixture()
        let notices = NotificationCenter()
        let writes = HighlightWrites(database: database, notices: notices)
        let reader = HighlightManager(writes: writes)
        await reader.loadHighlights(forChapters: [first], translation: "DEMO")
        try await bring(HighlightEntry(setId: "a", ref: 1001001, sc: 6, ec: 8), to: database)
        func post(_ type: ModuleType) {
            notices.post(name: .libraryModulesDidChange, object: nil,
                         userInfo: [LibraryModulesChange.typesKey: Set([type])])
        }
        post(.dictionary)
        try await Task.sleep(for: .milliseconds(100))
        XCTAssertEqual(writes.externalGeneration, 0, "Nothing of theirs")
        post(.highlights)
        try await settled { reader.getHighlights(for: 1001001).map(\.ec) == [4, 8] }
    }

    /// Marks made after a wipe can be removed from Search, without a relaunch.
    func testAMarkMadeAfterAWipeIsRemovedInSearch() async throws {
        let store = try await oneSet([])
        let (writes, reader, _) = twoReaders(store)
        await reader.loadHighlights(forChapters: [first], translation: "DEMO")
        store.personalWrites.commit()
        NotificationCenter.default.post(name: .personalDataWiped, object: store)
        await reader.pendingReload?.value
        try reader.addHighlight(ref: 1001001, startChar: 0, endChar: 3, style: .highlight, color: .pink, to: reader.target)
        await writes.writeTail?.value
        let found = try await HighlightStore(database: store).marks(setId: "a", refs: [1001001])
        let hit = try XCTUnwrap(found[1001001]?.first)
        let removed = try await writes.removeSearchHit(hit, setId: "a")
        XCTAssertTrue(removed)
        XCTAssertFalse(reader.hasHighlights(for: 1001001))
    }

    func testAWipeEmptiesEveryReader() async throws {
        let database = try await withAnotherTranslation()
        let (writes, a, b) = twoReaders(database)
        await a.loadHighlights(forChapters: [first], translation: "DEMO")
        a.selectSet("b")
        let before = a.target
        await b.loadHighlights(forChapters: [first], translation: "OTHER")
        database.personalWrites.commit()
        NotificationCenter.default.post(name: .personalDataWiped, object: database)
        for reader in [a, b] {
            XCTAssertTrue(reader.highlightsByVerse.isEmpty)
            XCTAssertTrue(reader.availableSets.isEmpty)
            XCTAssertNil(reader.activeSetId)
            XCTAssertEqual(reader.since, database.personalWrites.count)
        }
        XCTAssertNil(writes.rememberedSetId)
        XCTAssertThrowsError(try b.addHighlight(ref: 1001001, startChar: 0, endChar: 2, style: .highlight, color: .pink,
                                                to: before)) { XCTAssertEqual($0 as? PersonalWriteEnded, .wiped) }
        await a.pendingReload?.value
        await b.pendingReload?.value
    }

    func testTwoReadersFirstMarksGoToOneSetBothShow() async throws {
        let store = try UserModulesFixture.empty(in: self)
        try await moved(store)
        let (writes, a, b) = twoReaders(store)
        let away = HighlightManager(writes: writes), idle = HighlightManager(writes: writes)
        await away.loadHighlights(forChapters: [first], translation: "OTHER")
        for reader in [a, b, idle] { await reader.loadHighlights(forChapters: [first], translation: "DEMO") }
        // A set sync selects in the meantime would hide the mark b is making.
        writes.afterMakingSet = { [weak b] in b?.activeSetId = "from-sync" }
        let asked = [a, b].map { reader in Task { try await reader.resolved(reader.target) } }
        let forA = try await asked[0].value, forB = try await asked[1].value
        let id = try XCTUnwrap(forA.setId)
        XCTAssertEqual(forB.setId, id)
        let sets = try await store.phone.library.highlightSets()
        XCTAssertEqual(sets.map(\.id), [id])
        XCTAssertEqual([a, b, idle].map(\.activeSetId), [id, id, id])
        XCTAssertNil(away.activeSetId)
        XCTAssertTrue(away.availableSets.isEmpty)
        try a.addHighlight(ref: 1001001, startChar: 0, endChar: 3, style: .highlight, color: .green, to: forA)
        try b.addHighlight(ref: 1001002, startChar: 0, endChar: 4, style: .highlight, color: .pink, to: forB)
        for reader in [a, b, idle] {
            XCTAssertEqual(reader.highlightsByVerse.keys.sorted(), [1001001, 1001002])
        }
        await writes.writeTail?.value
        XCTAssertNil(writes.writeFailure)
        let kept = try await store.phone.library.verseHighlights()
        XCTAssertEqual(kept.map(\.setID), [id, id])
        XCTAssertEqual(kept.map(\.reference), [1001001, 1001002])
    }

    func testAClaimedMarkWaitingToSaveIsInAnotherReadersLoad() async throws {
        let (database, _) = try UserModulesFixture.personal(in: self)
        await flip(database)
        let pause = Pause()
        let (writes, a, b) = twoReaders(database)
        await a.loadHighlights(forChapters: [first], translation: "HEB1")
        a.selectSet("verbs")
        writes.beforeLibraryWrite = { await pause.once() }
        try a.addHighlight(ref: 1001000, startChar: 0, endChar: 2, style: .highlight, color: .pink, to: a.target)
        for await _ in pause.started.stream {}
        let reading = Task {
            await b.loadHighlights(forChapters: [first], translation: "HEB1")
            b.selectSet("verbs")
        }
        // Long enough for a load that didn't wait to finish without the mark.
        try await Task.sleep(for: .milliseconds(200))
        XCTAssertTrue(b.availableSets.isEmpty, "Read before the mark was saved")
        await pause.resume()
        await reading.value
        XCTAssertEqual(b.getHighlights(for: 1001000).map(\.ec), [2])
        XCTAssertGreaterThan(try XCTUnwrap(b.getHighlights(for: 1001000).first?.id), 0)
    }

    func testAFailedSaveIsTakenBackInEveryReader() async throws {
        let (database, _) = try UserModulesFixture.personal(in: self)
        await flip(database)
        let (writes, a, b) = twoReaders(database)
        for reader in [a, b] { await reader.loadHighlights(forChapters: [first], translation: "OTHER") }
        try await database.phone.library.deleteHighlightSet(id: "blank")
        try a.addHighlight(ref: 1001001, startChar: 0, endChar: 2, style: .highlight, color: .pink, to: a.target)
        XCTAssertTrue(b.hasHighlights(for: 1001001))
        await writes.writeTail?.value
        for reader in [a, b] {
            await reader.pendingReload?.value
            XCTAssertNotNil(reader.writeFailure)
            XCTAssertFalse(reader.hasHighlights(for: 1001001))
        }
    }

    /// Only a set chosen or made is remembered. Another translation's first
    /// set, shown for want of one, is not.
    func testOnlyAChosenSetIsRememberedAndComesBackWithItsTranslation() async throws {
        let kept = TemporaryDefaults(), key = "highlight_active_set_id"
        let database = try await withAnotherTranslation()
        let (writes, a, b) = twoReaders(database, preferences: kept.defaults)
        await a.loadHighlights(forChapters: [first], translation: "DEMO")
        a.selectColor(.green)
        XCTAssertNil(kept.defaults.string(forKey: key))
        a.selectSet("b")
        await a.loadHighlights(forChapters: [first], translation: "OTHER")
        XCTAssertEqual(a.activeSetId, "o")
        a.selectColor(.pink)
        a.selectStyle(.underlineSolid)
        XCTAssertEqual(kept.defaults.string(forKey: key), "b")
        XCTAssertEqual(b.selectedColor, .pink)

        await a.loadHighlights(forChapters: [first], translation: "DEMO")
        XCTAssertEqual(a.activeSetId, "b", "The set chosen, not the first")
        XCTAssertEqual(a.getHighlights(for: 1001001).map(\.setId), ["b"])

        let next = HighlightManager(database: database, preferences: kept.defaults)
        XCTAssertEqual(next.selectedColor, .pink)
        XCTAssertEqual(next.selectedStyle, .underlineSolid)
        await next.loadHighlights(forChapters: [first], translation: "DEMO")
        XCTAssertEqual(next.activeSetId, "b")

        // Deleted, it gives way in each reader to what's left.
        await b.loadHighlights(forChapters: [first], translation: "OTHER")
        try await writes.deleteSet(id: "b", since: writes.since)
        XCTAssertEqual(a.availableSets.map(\.id), ["a"])
        XCTAssertEqual(a.activeSetId, "a")
        XCTAssertEqual(b.activeSetId, "o")
        XCTAssertEqual(kept.defaults.string(forKey: key), "a")
    }

    /// Module Manager's, which has no reader.
    func testASetMadeOutsideTheReadersIsShownByThoseInItsTranslation() async throws {
        let database = try await withAnotherTranslation()
        let (writes, a, b) = twoReaders(database)
        let c = HighlightManager(writes: writes)
        await a.loadHighlights(forChapters: [first], translation: "DEMO")
        await b.loadHighlights(forChapters: [first], translation: "OTHER")
        await c.loadHighlights(forChapters: [first], translation: "DEMO")
        writes.afterMakingSet = { [weak c] in c?.selectSet("b") }
        let made = try await writes.makeSet(name: "New", translationId: "DEMO", since: writes.since)
        XCTAssertEqual(a.activeSetId, made.id)
        XCTAssertEqual(writes.rememberedSetId, made.id)
        XCTAssertEqual(b.activeSetId, "o")
        XCTAssertEqual(c.activeSetId, "b", "Chosen as it was being made")
        XCTAssertTrue(c.availableSets.contains { $0.id == made.id })

        // One reader's own leaves the others where they are.
        writes.afterMakingSet = nil
        let own = try await c.createHighlightSet(name: "Own")
        XCTAssertEqual(c.activeSetId, own.id)
        XCTAssertEqual(a.activeSetId, made.id)
        XCTAssertTrue(a.availableSets.contains { $0.id == own.id })
    }

    /// Made in Module Manager with the reader closed, a set is the one shown
    /// next in its translation. The one remembered for when the app opens
    /// again gives way to it only if it is of the same translation, or if
    /// that was the translation last read.
    func testASetMadeWithNoReaderOpenIsShownNextInItsTranslation() async throws {
        let key = "highlight_active_set_id"
        // What was read, if anything has been, and what is remembered.
        for (read, remembered, made, takesItsPlace) in [
            ("DEMO", "b", "DEMO", true), ("DEMO", "b", "OTHER", false), ("DEMO", "o", "DEMO", true),
            (nil, "b", "DEMO", true), (nil, "b", "OTHER", false), (nil, nil, "OTHER", true),
        ] as [(String?, String?, String, Bool)] {
            let label = "read=\(read ?? "-") remembered=\(remembered ?? "-") made=\(made)"
            // The first of its translation, shown where none was chosen.
            let kept = TemporaryDefaults(), database = try await withAnotherTranslation {
                try Self.saveSet("n", translation: "OTHER", in: $0)
            }
            kept.defaults.set(remembered, forKey: key)
            let writes = HighlightWrites(database: database, preferences: kept.defaults)
            func shown(in translation: String, _ writes: HighlightWrites) async -> String? {
                let reader = HighlightManager(writes: writes)
                await reader.loadHighlights(forChapters: [first], translation: translation)
                return reader.activeSetId
            }
            weak var closed: HighlightManager?
            if let read {
                let reader = HighlightManager(writes: writes)
                await reader.loadHighlights(forChapters: [first], translation: read)
                closed = reader
            }
            XCTAssertNil(closed, label)

            let set = try await writes.makeSet(name: "z", translationId: made, since: writes.since)
            XCTAssertEqual(kept.defaults.string(forKey: key), takesItsPlace ? set.id : remembered, label)
            let next = await shown(in: made, writes)
            XCTAssertEqual(next, set.id, label)
            // The other translation's is as it was, chosen in an earlier launch
            // or not.
            let other = await shown(in: made == "DEMO" ? "OTHER" : "DEMO", writes)
            XCTAssertEqual(other, made == "DEMO" ? (remembered == "o" ? "o" : "n") : remembered ?? "a", label)
            let relaunched = HighlightWrites(database: database, preferences: kept.defaults)
            let again = await shown(in: takesItsPlace ? made : "DEMO", relaunched)
            XCTAssertEqual(again, takesItsPlace ? set.id : "b", label)
        }
    }

    /// A set made in an open reader takes the remembered one's place too, and
    /// leaves it the choice in its own translation.
    func testASetMadeInAReaderLeavesAnotherTranslationsChoice() async throws {
        let kept = TemporaryDefaults(), database = try await withAnotherTranslation()
        kept.defaults.set("b", forKey: "highlight_active_set_id")
        let reader = HighlightManager(database: database, preferences: kept.defaults)
        await reader.loadHighlights(forChapters: [first], translation: "OTHER")
        let made = try await reader.createHighlightSet(name: "z")
        XCTAssertEqual(reader.activeSetId, made.id)
        await reader.loadHighlights(forChapters: [first], translation: "DEMO")
        XCTAssertEqual(reader.activeSetId, "b")
    }

    /// The set made for a translation nobody was reading, which a sync then
    /// merges into another. That one is shown, whether or not an older phone
    /// sends the merged set back in its own right.
    func testASetMadeWithNoReaderOpenIsFollowedIntoTheOneItMergesInto() async throws {
        for returns in [false, true] {
            let kept = TemporaryDefaults(), store = try await oneSet([])
            kept.defaults.set("a", forKey: "highlight_active_set_id")
            let library = store.phone.library
            for id in ["first", "survivor"] {
                try await library.saveHighlightSet(.init(id: id, name: id, translationID: "OTHER"))
            }
            let writes = HighlightWrites(database: store, preferences: kept.defaults)
            let made = try await writes.makeSet(name: "z", translationId: "OTHER", since: writes.since)
            XCTAssertEqual(writes.rememberedSetId, "a", "Another translation's, so it can't stand in for the choice")
            let merged = try await library.foldHighlightSet(made.id, into: "survivor")
            await writes.applyFolds([try XCTUnwrap(merged)], defaults: kept.defaults)
            if returns {
                // As the file's merge writes it. An edit here can't bring it back.
                try await execute("""
                    INSERT INTO highlight_sets (id, name, translation_id, created, last_modified)
                    VALUES ('\(made.id)', 'z', 'OTHER', 1, 1)
                    """, in: library)
                await writes.externalChange()
            }

            let reader = HighlightManager(writes: writes)
            await reader.loadHighlights(forChapters: [first], translation: "OTHER")
            XCTAssertEqual(reader.availableSets.count, returns ? 3 : 2)
            XCTAssertNotEqual(reader.availableSets.first?.id, "survivor")
            XCTAssertEqual(reader.activeSetId, "survivor", "returns=\(returns)")
        }
    }

    /// The set made is given up in turn for one chosen, or when it is deleted.
    func testASetMadeWithNoReaderOpenGivesWayToALaterChoice() async throws {
        let database = try await withAnotherTranslation()
        let writes = HighlightWrites(database: database)
        func open() async -> HighlightManager {
            let reader = HighlightManager(writes: writes)
            await reader.loadHighlights(forChapters: [first], translation: "DEMO")
            return reader
        }
        _ = try await writes.makeSet(name: "z", translationId: "DEMO", since: writes.since)
        var reader: HighlightManager! = await open()
        reader.selectSet("b")
        for translation in ["OTHER", "DEMO"] {
            await reader.loadHighlights(forChapters: [first], translation: translation)
        }
        XCTAssertEqual(reader.activeSetId, "b")
        reader = nil
        let chosen = await open().activeSetId
        XCTAssertEqual(chosen, "b")

        let deleted = try await writes.makeSet(name: "y", translationId: "DEMO", since: writes.since)
        try await writes.deleteSet(id: deleted.id, since: writes.since)
        let left = await open().activeSetId
        XCTAssertEqual(left, "a")
    }

    func testHidingIsKeptAndRedrawsEveryReaderAndShowingReadsAFailedLoadAgain() async throws {
        let kept = TemporaryDefaults()
        let database = try await fixture(), gate = ReadGate()
        let app = UserDefaults.standard.object(forKey: "highlightsHidden") as? Bool
        let (_, a, b) = twoReaders(database, preferences: kept.defaults, beforeRead: gate.beforeRead)
        var redraws = 0
        let observer = b.objectWillChange.sink { redraws += 1 }
        defer { observer.cancel() }
        a.highlightsHidden = true
        XCTAssertEqual(redraws, 1)
        XCTAssertTrue(b.highlightsHidden)
        XCTAssertTrue(kept.defaults.bool(forKey: "highlightsHidden"))
        XCTAssertEqual(UserDefaults.standard.object(forKey: "highlightsHidden") as? Bool, app)
        XCTAssertTrue(HighlightManager(database: database, preferences: kept.defaults).highlightsHidden)

        gate.refuse = true
        await b.loadHighlights(forChapters: [first], translation: "DEMO")
        XCTAssertTrue(b.loadFailed)
        gate.refuse = false
        a.highlightsHidden = false
        let limit = ContinuousClock.now + .seconds(10)
        while b.loadFailed, ContinuousClock.now < limit { try await Task.sleep(for: .milliseconds(5)) }
        XCTAssertTrue(b.hasHighlights(for: 1001001))
    }

    func testAPassagesChaptersAreInItsOrder() {
        func verse(_ ref: Int) -> TranslationVerse {
            TranslationVerse(translationId: "DEMO", ref: ref, book: ref / 1_000_000, chapter: ref / 1000 % 1000,
                             verse: ref % 1000, text: "")
        }
        XCTAssertEqual(HighlightManager.chapters(of: [1001001, 1001002, 1002001, 2001001].map(verse)),
                       [first, second, .init(book: 2, chapter: 1)])
        XCTAssertEqual(HighlightManager.chapters(of: []), [])
    }

    // MARK: Before highlights have moved

    private static let notReady = "Lamp hasn’t finished setting up your highlights. Close Lamp and open it again."

    /// A store whose highlights haven't moved, with the rows they'd come from.
    private func unmoved(claimed kinds: Set<ModuleType> = []) throws -> ModuleDatabase {
        let store = try UserModulesFixture.empty(in: self)
        try Self.saveSet("a", translation: "DEMO", in: store)
        try store.saveHighlight(HighlightEntry(setId: "a", ref: 1001001, sc: 2, ec: 4, color: .yellow))
        try store.saveHighlightTheme(HighlightTheme(setId: "a", color: .yellow, style: .highlight, name: "a"))
        try store.write { db in for kind in kinds { try store.recordClaim(kind, in: db) } }
        return store
    }

    /// What a try at moving them that didn't finish can leave in the library.
    private func leaveHalfAMove(in library: LampLibrary) async throws {
        try await library.saveHighlightSet(.init(id: "half", name: "half", translationID: "DEMO"))
        try await library.saveVerseHighlight(inExistingSet: .init(
            setID: "half", reference: 1001003, startOffset: 0, endOffset: 3, color: HighlightColor.yellow.hex
        ))
    }

    private func refused(_ what: String, _ body: () async throws -> Void) async {
        do {
            try await body()
            XCTFail("\(what) was let through")
        } catch {
            XCTAssertEqual(error as? ModuleDatabase.KindNotReady, .init(kind: .highlights), what)
            XCTAssertEqual(error.localizedDescription, Self.notReady, what)
        }
    }

    /// The reader, Search and the lists show nothing, which isn't a failure,
    /// until highlights have moved. Then the open reader has them.
    func testHighlightsYetToMoveAreNotShownUntilTheyHave() async throws {
        let database = try unmoved(claimed: [.notes]), library = database.phone.library
        // First by name, so the one a reader opens on unless it remembers another.
        try Self.saveSet("0", translation: "DEMO", in: database)
        let before = try Self.frozen(database)
        try await library.setPersonalVerseNote(reference: 1001002, content: "Garden")
        try await leaveHalfAMove(in: library)
        let gate = ReadGate(), notices = NotificationCenter(), kept = TemporaryDefaults()
        kept.defaults.set("a", forKey: "highlight_active_set_id")
        let writes = HighlightWrites(database: database, preferences: kept.defaults, notices: notices, beforeRead: gate.beforeRead)
        let reader = HighlightManager(writes: writes), store = writes.store
        await reader.loadHighlights(forChapters: [first], translation: "DEMO")
        XCTAssertFalse(reader.loadFailed)
        XCTAssertNil(reader.pendingReload)
        XCTAssertEqual(gate.reads, 1, "Not read again")
        XCTAssertTrue(reader.availableSets.isEmpty)
        XCTAssertNil(reader.activeSetId)
        XCTAssertTrue(reader.highlightsByVerse.isEmpty)
        XCTAssertNil(reader.writeFailure)

        for marks in [true, false] {
            let source = try await store.searchSource(includeMarks: marks)
            XCTAssertFalse(source.failed)
            XCTAssertTrue(source.sets.isEmpty && source.marks.isEmpty && source.themes.isEmpty && source.colors.isEmpty)
        }
        let search = ModuleSearch(database: database, translationDb: Verses(userDb: database, index: StrongsIndex(dbQueue: nil)))
        func found() async throws -> ([Int], [String]) {
            var filter = ModuleSearchFilter()
            filter.types = [.highlights]
            filter.listsHighlights = true
            let page = try await search.searchByKind(query: "", filter: filter)
            return (page.results.compactMap(\.verseId), page.unsearched)
        }
        let offered = await Task.detached { search.getSearchableModules().filter { $0.type == .highlights } }.value
        XCTAssertEqual(offered.map(\.id), [])
        let early = try await found()
        XCTAssertEqual(early.0, [])
        XCTAssertEqual(early.1, [])
        let rows = try await store.listing(), name = try await store.existingName(moduleID: "a")
        XCTAssertTrue(rows.isEmpty)
        XCTAssertNil(name)

        func listed(_ query: LampNotesAndHighlights = .init()) async throws -> [Int] {
            try await PhoneNotesAndHighlights.read(query, after: nil, limit: 5, in: database).items.map(\.reference)
        }
        var marksOnly = LampNotesAndHighlights()
        marksOnly.kind = .highlight
        var yellow = LampNotesAndHighlights()
        yellow.color = HighlightColor.yellow.hex
        var notesOnly = LampNotesAndHighlights()
        notesOnly.kind = .note
        for (query, expected) in [(LampNotesAndHighlights(), [1001002]), (marksOnly, []), (yellow, []), (notesOnly, [1001002])] {
            let references = try await listed(query)
            XCTAssertEqual(references, expected)
        }
        XCTAssertEqual(try Self.frozen(database), before)

        // The next try clears that away, then moves them.
        try await library.erasePersonalData(kinds: [.highlights], includingLedger: true, keepingModules: false)
        try await UserModulesFixture.move([.highlights], in: database)
        notices.post(name: .libraryModulesDidChange, object: nil,
                     userInfo: [LibraryModulesChange.typesKey: Set([ModuleType.highlights])])
        try await settled { reader.getHighlights(for: 1001001).map(\.sc) == [2] }
        XCTAssertEqual(reader.activeSetId, "a", "The set last chosen")
        XCTAssertEqual(reader.themes(for: "a")?.map(\.name), ["a"])
        for (query, expected) in [(LampNotesAndHighlights(), [1001001, 1001002]), (marksOnly, [1001001]), (yellow, [1001001]),
                                  (notesOnly, [1001002])] {
            let references = try await listed(query)
            XCTAssertEqual(references, expected)
        }
        let late = try await found()
        XCTAssertEqual(late.0, [1001001])
        XCTAssertEqual(late.1, [])
        let after = try await store.listing()
        XCTAssertEqual(after.map(\.count), [0, 1])
        XCTAssertEqual(try Self.frozen(database), before)
    }

    /// Every way to change a highlight says why it can't be, before a mark is
    /// drawn or anything is written.
    func testEverySaveOfHighlightsYetToMoveIsRefused() async throws {
        let database = try unmoved(), before = try Self.frozen(database), door = database.personalWrites
        let count = door.count, writes = HighlightWrites(database: database), store = writes.store
        let reader = HighlightManager(writes: writes), manager = ModuleSyncManager.forPass(in: database)
        var passes = 0
        writes.requestPass = { passes += 1 }
        await reader.loadHighlights(forChapters: [first], translation: "DEMO")
        // It goes through the door too, as it opens.
        await manager.initialConflictLoad?.value
        func untouched(_ what: String) throws {
            XCTAssertTrue(reader.highlightsByVerse.isEmpty, what)
            XCTAssertNil(writes.writeTail, what)
            XCTAssertEqual(passes, 0, what)
            XCTAssertEqual([door.count, door.insideCount, door.waitingCount], [count, 0, 0], what)
            XCTAssertEqual(try Self.frozen(database), before, what)
            let root = database.phone.library.rootURL.appendingPathComponent("UserData.sqlite")
            XCTAssertFalse(FileManager.default.fileExists(atPath: root.path), what)
        }
        let mark = HighlightEntry(id: 1, setId: "a", ref: 1001001, sc: 2, ec: 4, color: .yellow)
        let theme = HighlightTheme(setId: "a", color: .pink, style: .highlight, name: "Promise")
        let span = [HighlightSpan(ref: 1001001, sc: 0, ec: 5)], module = Module(id: "a", type: .highlights, name: "New", filePath: "a.lamp")
        let edits: [(String, () async throws -> Void)] = [
            ("A first mark", { _ = try await reader.resolved(reader.target) }),
            ("A set", { _ = try await reader.createHighlightSet(name: "New") }),
            ("A set made outside a reader", { _ = try await writes.makeSet(name: "New", translationId: "DEMO", since: count) }),
            ("A rename", { try await store.rename(module) }),
            ("A rename in the list", {
                try await ModuleMetadataEdit(module: module, librarySetID: "a", since: count)
                    .save(module, in: database, manager: manager)
            }),
            ("A set deleted", { try await reader.deleteHighlightSet(id: "a") }),
            ("A module deleted", { try await store.deleteModule(id: "a", source: nil) }),
            ("A removal in Search", { _ = try await reader.removeSearchHit(mark, setId: "a") }),
            ("Another in the store", { _ = try await store.removeSearchHit(mark) }),
            ("Marks read for a save", { _ = try await store.marks(setId: "a", refs: [1001001]) }),
            ("A set read for one", { _ = try await store.set(id: "a") }),
            ("Its count", { _ = try await store.count(setID: "a") }),
            ("Its themes", { _ = try await store.themes(setID: "a") }),
        ] + [HighlightStore.Edit.add(mark), .remove(mark), .move(mark, 1, 3), .clear("a", 1001001), .theme(theme, removing: false),
             .theme(theme, removing: true)].map { edit in ("\(edit) in line", { try await store.writeLibrary(edit) }) }
        for (what, edit) in edits {
            await refused(what, edit)
            try untouched(what)
        }

        // As when the kind's claim goes with a set on screen.
        reader.activeSetId = "a"
        let target = HighlightManager.Target(setId: "a", translationId: "DEMO", since: reader.since)
        let taps: [(String, () async throws -> Void)] = [
            ("A colour", { try reader.addHighlight(ref: 1001001, startChar: 0, endChar: 5, style: .highlight, color: .pink, to: target) }),
            ("A colour over others", { try await reader.mark(span, style: .highlight, color: .pink, to: target) }),
            ("The eraser", { try reader.removeHighlight(mark) }),
            ("A mark cut short", { try reader.updateHighlight(mark, newSc: 3, newEc: 4) }),
            ("A verse cleared", { try reader.removeHighlightsForVerse(ref: 1001001) }),
        ]
        for (what, tap) in taps {
            await refused(what, tap)
            try untouched(what)
        }
        var said: [String] = []
        reader.highlightEntireVerse(1001001, textLength: 5, to: target) { said.append($0.localizedDescription) }
        try await settled { said == [Self.notReady] }
        try untouched("A whole verse")
        XCTAssertNil(writes.writeFailure)
        let revision = reader.themesRevision
        reader.changeTheme(theme)
        XCTAssertEqual(writes.writeFailure, Self.notReady)
        XCTAssertEqual(reader.themesRevision, revision)
        try untouched("A theme")
    }

    /// While a wipe is under way a save waits for how it ends. One that would
    /// be refused in any case is refused then, not made to wait.
    func testASaveOfHighlightsYetToMoveDoesNotWaitForAWipe() async throws {
        let database = try unmoved(), door = database.personalWrites, writes = HighlightWrites(database: database)
        let mark = HighlightEntry(id: 1, setId: "a", ref: 1001001, sc: 2, ec: 4, color: .yellow)
        try await door.close()
        let saves: [(String, @MainActor () async throws -> Void)] = [
            ("A set", { _ = try await writes.makeSet(name: "New", translationId: "DEMO", since: 0) }),
            ("A rename", { try await writes.store.rename(Module(id: "a", type: .highlights, name: "New", filePath: "a.lamp")) }),
            ("A set deleted", { try await writes.deleteSet(id: "a", since: 0) }),
            ("A module deleted", { try await writes.store.deleteModule(id: "a", source: nil) }),
            ("A removal in Search", { _ = try await writes.removeSearchHit(mark, setId: "a") }),
            ("A mark", { try writes.persist(.add(mark), since: 0) }),
        ]
        for (what, save) in saves {
            var over = false
            let asked = Task { await refused(what, save); over = true }
            await until("\(what) is over", within: .seconds(5)) { over || door.waitingCount > 0 }
            XCTAssertEqual(door.waitingCount, 0, what)
            XCTAssertNil(writes.writeTail, what)
            if !over { break }
            await asked.value
        }
        door.reopen()
    }

    /// The colour tapped in the panel: it says so, and nothing is drawn.
    func testThePanelSaysAFirstMarkWasRefused() async throws {
        let database = try unmoved(), reader = HighlightManager(database: database)
        await reader.loadHighlights(forChapters: [first], translation: "DEMO")
        let model = panel(reader)
        model.apply(color: .pink, style: .highlight)
        try await settled { model.highlightError != nil }
        XCTAssertEqual(model.highlightError, "Couldn’t save the highlight. \(Self.notReady)")
        XCTAssertTrue(model.current.isEmpty)
        XCTAssertTrue(reader.highlightsByVerse.isEmpty)
        XCTAssertNil(reader.writeTail)
    }

    /// Marks on screen as the store is started over, which takes the claims.
    /// A tap changes none of them, and the eraser says why.
    func testATapOnMarksOfAKindNoLongerReadyChangesNothing() async throws {
        let database = try unmoved()
        try await UserModulesFixture.move([.highlights], in: database)
        let reader = HighlightManager(database: database), door = database.personalWrites
        await reader.loadHighlights(forChapters: [first], translation: "DEMO")
        let mark = try XCTUnwrap(reader.getHighlights(for: 1001001).first), target = reader.target
        let model = panel(reader)
        try database.forceResetDatabase()

        await refused("The eraser") {
            do { try reader.removeHighlight(mark) } catch { reader.report(error); throw error }
        }
        XCTAssertEqual(reader.writeFailure, Self.notReady)
        await refused("A mark cut short") { try reader.updateHighlight(mark, newSc: 3, newEc: 4) }
        await refused("A verse cleared") { try reader.removeHighlightsForVerse(ref: 1001001) }
        await refused("A colour") {
            try reader.addHighlight(ref: 1001001, startChar: 6, endChar: 9, style: .highlight, color: .pink, to: target)
        }
        model.apply(color: .pink, style: .underlineSolid)
        XCTAssertEqual(model.highlightError, "Couldn’t save the highlight. \(Self.notReady)")
        XCTAssertEqual(model.current.map(\.sc), [2])
        let theme = try XCTUnwrap(reader.themes(for: "a")?.first)
        reader.changeTheme(theme, removing: true)
        XCTAssertEqual(reader.themes(for: "a"), [theme])
        XCTAssertEqual(reader.getHighlights(for: 1001001).map { [$0.sc, $0.ec] }, [[2, 4]])
        XCTAssertNil(reader.writeTail)
        XCTAssertEqual([door.count, door.insideCount, door.waitingCount], [0, 0, 0])
        let kept = try await database.phone.library.verseHighlights(setIDs: ["a"])
        XCTAssertEqual(kept.map(\.startOffset), [2])
    }

    /// A save in line as the claims go.
    func testAMarkInLineAsItsKindIsNoLongerReadyIsTakenBack() async throws {
        let database = try unmoved()
        try await UserModulesFixture.move([.highlights], in: database)
        let (writes, reader, other) = twoReaders(database), library = database.phone.library
        for each in [reader, other] { await each.loadHighlights(forChapters: [first], translation: "DEMO") }
        writes.beforeLibraryWrite = { [weak writes] in
            writes?.beforeLibraryWrite = nil
            try database.forceResetDatabase()
        }
        try reader.addHighlight(ref: 1001001, startChar: 6, endChar: 9, style: .highlight, color: .pink, to: reader.target)
        XCTAssertEqual(other.getHighlights(for: 1001001).map(\.sc), [2, 6])
        await writes.writeTail?.value
        XCTAssertEqual(writes.writeFailure, "Couldn’t save the highlight. \(Self.notReady)")
        for each in [reader, other] {
            await each.pendingReload?.value
            XCTAssertTrue(each.highlightsByVerse.isEmpty)
            XCTAssertFalse(each.loadFailed)
        }
        let kept = try await library.verseHighlights(setIDs: ["a"])
        XCTAssertEqual(kept.map(\.startOffset), [2])
        XCTAssertEqual(database.personalWrites.insideCount, 0)
    }
}

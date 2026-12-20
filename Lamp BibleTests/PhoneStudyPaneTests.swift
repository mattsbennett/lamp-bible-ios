import LampCore
import LampModuleKit
import XCTest
@testable import Lamp_Bible

/// LampTestSupport's package-scoped suite has the same cleanup on iOS.
final class TemporaryDefaults {
    let name = "study-tests-\(UUID().uuidString)"
    lazy var defaults = UserDefaults(suiteName: name)!

    deinit {
        defaults.removePersistentDomain(forName: name)
        defaults.synchronize()
    }
}

@MainActor
final class PhoneStudyPaneTests: XCTestCase {
    private let suite = TemporaryDefaults()
    private var defaults: UserDefaults { suite.defaults }
    private let village = LampPinnedItem(kind: .bibleDictionaryEntry, moduleID: "places", key: "v", title: "Bethany")
    private let person = LampPinnedItem(kind: .bibleDictionaryEntry, moduleID: "names", key: "l", title: "Lazarus")
    private let greek = LampPinnedItem(kind: .lexiconEntry, moduleID: "strongs_greek", key: "G26", title: "ἀγάπη")

    func testPinMenuShowsOnlyTitleUntilSourceIsKnown() {
        let source = LampDictionarySource(moduleID: greek.moduleID, name: "Strong's Greek", isHeadword: false)
        XCTAssertEqual(greek.menuTitle(in: []), "ἀγάπη")
        XCTAssertEqual(village.menuTitle(in: [source]), "Bethany")
        XCTAssertEqual(greek.menuTitle(in: [source]), "ἀγάπη — Strong's Greek")
    }

    func testPeekExitsBeforeLocalDictionariesPresents() async {
        let pane = PhoneStudyPane(defaults: defaults, aiEnabled: false)
        let local = AppNavigator()
        var exited = false
        let peek = StudyArticleActions(navigator: local) { exited = true }
        peek.perform(.open, item: village, place: village.articlePlace, pane: pane)
        XCTAssertTrue(exited)
        XCTAssertTrue(local.path.isEmpty)
        await withCheckedContinuation { continuation in
            DispatchQueue.main.async { continuation.resume() }
        }
        XCTAssertEqual(local.path, [.dictionaryEntry(village.articlePlace)])
    }

    func testMigrationOfEveryStoredModeWithAndWithoutAI() {
        let modes: [(String?, LampStudyPane.Tool)] = [
            (nil, .commentary), ("Unknown", .commentary), ("Commentary", .commentary),
            ("Devotionals", .commentary), ("Notes", .notes), ("Chat", .commentary)
        ]
        for enabled in [false, true] {
            for (value, tool) in modes {
                defaults.removeObject(forKey: PhoneStudyPane.key)
                defaults.set(value, forKey: "toolPanelMode")
                let pane = PhoneStudyPane(defaults: defaults, aiEnabled: enabled)
                let chat = value == "Chat" && enabled
                XCTAssertEqual(pane.study, LampStudyPane(tool: tool, isChatOpen: chat), "\(value ?? "nil"), AI \(enabled)")
                XCTAssertEqual(pane.mode, chat ? .chat : tool == .notes ? .notes : .commentary)
                XCTAssertNil(defaults.object(forKey: "toolPanelMode"))
            }
        }
    }

    func testRelaunchRestoresOnePaneIncludingChatAndBack() throws {
        let pane = PhoneStudyPane(defaults: defaults, aiEnabled: true)
        pane.mode = .notes
        pane.apply(.pin(village))
        pane.apply(.pin(person))
        pane.mode = .chat
        XCTAssertEqual(Set(defaults.persistentDomain(forName: suite.name)?.keys.map { $0 } ?? []),
                       [PhoneStudyPane.key, LampRecentPins.key])
        let data = try XCTUnwrap(defaults.data(forKey: PhoneStudyPane.key))
        XCTAssertEqual(try JSONDecoder().decode(LampStudyPane.self, from: data), pane.study)
        let restored = PhoneStudyPane(defaults: try XCTUnwrap(UserDefaults(suiteName: suite.name)), aiEnabled: true)
        XCTAssertEqual(restored.mode, .chat)
        XCTAssertEqual(restored.study.showing, .pinned(person))
        XCTAssertEqual(restored.study.backSteps, [village])
        XCTAssertEqual(restored.study.tool, .notes)
        let disabled = PhoneStudyPane(defaults: defaults, aiEnabled: false)
        XCTAssertEqual(disabled.mode, .pinned)
        XCTAssertEqual(disabled.study.pinned, person)
        disabled.mode = .chat
        XCTAssertEqual(disabled.mode, .pinned)
        restored.setAIEnabled(false)
        XCTAssertEqual(restored.mode, .pinned)
        restored.mode = .notes
        let notes = PhoneStudyPane(defaults: defaults, aiEnabled: true)
        XCTAssertEqual(notes.mode, .notes)
        XCTAssertEqual(notes.study.pinned, person)
    }

    func testPeekPinReturnsToTheSameReaderAndRevealsReplacement() {
        let pane = PhoneStudyPane(defaults: defaults, aiEnabled: true)
        let nav = AppNavigator()
        let reader = AppNavigator.Screen.passage(.init(verseID: 43_011_001, planMode: true))
        nav.open(reader)
        pane.apply(.pin(village))
        pane.mode = .notes
        nav.present(.article(person.articlePlace))
        XCTAssertEqual(pane.replacementLine(for: person), "Replaces Bethany, which stays in Recent.")
        pane.perform(.pin, item: person, place: person.articlePlace, in: nav)
        XCTAssertNil(nav.presented)
        XCTAssertEqual(nav.path, [reader])
        XCTAssertEqual(pane.study.showing, .pinned(person))
        XCTAssertTrue(defaults.bool(forKey: "notesPanelVisible"))
        XCTAssertNil(pane.replacementLine(for: person))
        nav.open(.dictionaryEntry(greek.articlePlace))
        pane.perform(.pin, item: greek, place: greek.articlePlace, in: nav)
        XCTAssertEqual(nav.path, [reader])
        XCTAssertEqual(pane.study.showing, .pinned(greek))
        nav.pop(to: .today)
        nav.open(.dictionaryEntry(village.articlePlace))
        pane.perform(.pin, item: village, place: village.articlePlace, in: nav)
        XCTAssertEqual(nav.currentPlace, .reader)
        XCTAssertEqual(nav.backList, [.today])
    }

    func testPeekOpenPreservesThePaneAndTheArticleAnchor() throws {
        let pane = PhoneStudyPane(defaults: defaults, aiEnabled: true)
        pane.apply(.pin(person))
        let before = pane.study
        let nav = AppNavigator()
        let reader = AppNavigator.Screen.passage(.init())
        nav.open(reader)
        let link = try XCTUnwrap(DictionaryArticlePlace(.dictionaryEntry(moduleID: "places", key: "v", anchor: "map")))
        nav.present(.article(link))
        pane.perform(.open, item: village, place: link, in: nav)
        XCTAssertNil(nav.presented)
        XCTAssertEqual(nav.path, [reader, .dictionaryEntry(link)])
        XCTAssertEqual(pane.study, before)
        XCTAssertEqual(pane.recent.entries, [person])
        XCTAssertFalse(defaults.bool(forKey: "notesPanelVisible"))
    }

    func testFollowInPlaceBackAndLexiconSheet() {
        let pane = PhoneStudyPane(defaults: defaults, aiEnabled: false)
        pane.apply(.pin(village))
        var sheet: DictionaryArticlePlace?
        pane.follow(person, at: person.articlePlace, from: village.id) { sheet = $0 }
        XCTAssertEqual(pane.study.showing, .pinned(person))
        XCTAssertEqual(pane.study.backSteps, [village])
        XCTAssertNil(sheet)
        pane.follow(greek, at: greek.articlePlace, from: person.id) { sheet = $0 }
        XCTAssertEqual(sheet, greek.articlePlace)
        XCTAssertEqual(pane.study.showing, .pinned(person))
        pane.apply(.back)
        XCTAssertEqual(pane.study.showing, .pinned(village))
        XCTAssertNil(pane.landing)
        XCTAssertTrue(pane.study.backSteps.isEmpty)
        pane.follow(person, at: person.articlePlace, from: person.id) { _ in XCTFail("Stale link") }
        XCTAssertEqual(pane.study.showing, .pinned(village))
    }

    func testUnpinKeepsTheActiveChatOrWriting() {
        let pane = PhoneStudyPane(defaults: defaults, aiEnabled: true)
        for mode in [ToolPanelMode.chat, .devotionals] {
            pane.apply(.pin(village))
            pane.mode = mode
            pane.apply(.unpin)
            XCTAssertNil(pane.study.pinned)
            XCTAssertEqual(pane.mode, mode)
        }
    }

    func testPinUsesStoredSpellingAndKeepsAnchor() throws {
        let pane = PhoneStudyPane(defaults: defaults, aiEnabled: false)
        let target = try XCTUnwrap(DictionaryArticlePlace(.dictionaryEntry(moduleID: "places", key: "V", anchor: "map")))
        pane.apply(.pin(village), landing: target)
        XCTAssertEqual(pane.landing?.key, village.id.key)
        XCTAssertEqual(pane.landing?.anchor, LampExactID("map"))
    }

    func testRecentUsesCoreStoreForChoosingAndUnpinning() {
        let pane = PhoneStudyPane(defaults: defaults, aiEnabled: false)
        let recent = LampRecentPins(defaults: defaults)
        recent.record([greek])
        pane.apply(.pin(village))
        XCTAssertEqual(recent.entries, [village, greek])
        pane.apply(.chooseRecent(greek.id, from: pane.recent.entries))
        XCTAssertEqual(pane.study.showing, .pinned(greek))
        XCTAssertEqual(recent.entries, [greek, village])
        pane.apply(.unpin)
        XCTAssertEqual(pane.study.showing, .tool(.commentary))
        XCTAssertNil(pane.study.pinned)
        XCTAssertEqual(recent.entries, [greek, village])
    }

    func testOnlyBibleDictionaryLinksPeekButBothKindsCanBePinnedFromDictionaries() {
        let nav = AppNavigator()
        let peek = StudyArticleActions(navigator: nav, exit: {})
        let screen = StudyArticleActions(navigator: nav, exit: nil)
        XCTAssertTrue(peek.offers(village))
        XCTAssertFalse(peek.offers(greek))
        XCTAssertTrue(screen.offers(village))
        XCTAssertTrue(screen.offers(greek))
    }

    func testNoteDictionaryLinkTakesPrecedenceOverAVerseLabel() throws {
        let url = try XCTUnwrap(village.articlePlace.link.placeURL)
        let rendered = NoteContentRenderer.render("[John 11:1](\(url.absoluteString))", fontSize: 16)
        XCTAssertTrue(rendered.previewItems.isEmpty)
        XCTAssertEqual(rendered.attributedString.attribute(NoteContentRenderer.dictionaryKey, at: 0,
                                                           effectiveRange: nil) as? DictionaryArticlePlace, village.articlePlace)
    }
}

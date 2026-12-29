import LampCore
import LampModuleKit
import SwiftUI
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

    func testNotesSyncStateSaysEachStateAndMarksOnlyTrouble() {
        let device = UIDevice.current.kindName
        let table: [(ModuleSyncStatus, SyncBackend, Int, String, Bool)] = [
            (.synced, .icloudDrive, 0, "Synced to iCloud Drive", false),
            (.synced, .webdav, 0, "Synced to WebDAV", false),
            (.syncing, .webdav, 0, "Syncing…", false),
            (.notSynced, .webdav, 0, "Waiting to sync", false),
            (.notAvailable, .webdav, 0, "Sync unavailable", true),
            (.notAvailable, .none, 0, "Saved on this \(device). Sync is off.", false),
            (.synced, .webdav, 1, "1 sync conflict", true),
            (.syncing, .webdav, 2, "2 sync conflicts", true)
        ]
        let failed = NotesSyncState(.notAvailable, backend: .none, conflicts: 0, failed: true)
        XCTAssertFalse(failed.needsAttention, "Sync that is off has no failure to mend")
        for (status, backend, conflicts, text, trouble) in table {
            let state = NotesSyncState(status, backend: backend, conflicts: conflicts)
            XCTAssertEqual(state.text, text)
            XCTAssertEqual(state.needsAttention, trouble, text)
        }
    }

    private struct Server: ModuleStorage {
        let answer: @Sendable (String) async -> ModuleSyncStatus
        func isAvailable() async -> Bool { true }
        func directoryURL(for type: ModuleType) -> URL? { nil }
        func getSyncStatus(type: ModuleType, fileName: String) async -> ModuleSyncStatus { await answer(fileName) }
        func readFile(path: String) async throws -> Data { throw ModuleStorageError.fileNotFound(path) }
    }

    /// The server still holds the file from before, so it alone would say synced.
    func testAFailedUploadIsSaidOverTheServersOwnAnswer() async {
        let notes = NotesSyncStatus()
        notes.show("notes")
        notes.use(.webdav)
        XCTAssertEqual(notes.state.text, "Checking sync…")
        XCTAssertFalse(notes.state.needsAttention)
        await notes.check(storage: { Server { _ in .synced } }, source: { _ in "nas" }, unsent: { _, _ in false })
        XCTAssertEqual(notes.state.text, "Synced to WebDAV")
        notes.follow(.error(.incomplete))
        XCTAssertEqual(notes.state.text, "The last sync failed")
        XCTAssertTrue(notes.state.needsAttention)
        // Another pass running hasn't succeeded yet, and one turned away
        // because it is running says nothing.
        notes.follow(.syncing(progress: nil))
        notes.follow(.error(.alreadyRunning))
        XCTAssertTrue(notes.state.needsAttention)
        notes.count(2)
        XCTAssertEqual(notes.state.text, "2 sync conflicts")
        notes.count(0)
        notes.follow(.idle)
        XCTAssertEqual(notes.state.text, "Synced to WebDAV")
        notes.follow(.error(.alreadyRunning))
        XCTAssertFalse(notes.state.needsAttention)
    }

    func testAnAnswerForAnotherModuleOrServerIsNotTaken() async {
        let gate = AsyncStream<Void>.makeStream()
        let asked = AsyncStream<Void>.makeStream()
        let notes = NotesSyncStatus()
        notes.use(.webdav)
        notes.show("first")
        let slow = Server { _ in
            asked.continuation.finish()
            for await _ in gate.stream {}
            return .notAvailable
        }
        let late = Task { await notes.check(storage: { slow }, source: { _ in "nas" }, unsent: { _, _ in false }) }
        for await _ in asked.stream {}
        notes.show("second")
        XCTAssertEqual(notes.state.text, "Checking sync…", "The first module's status is not the second's")
        await notes.check(storage: { Server { $0 == "second.lamp" ? .synced : .notAvailable } }, source: { _ in "nas" }, unsent: { _, _ in false })
        gate.continuation.finish()
        await late.value
        XCTAssertEqual(notes.state.text, "Synced to WebDAV")

        // Asked of one server, answered once another is in use.
        var server = "nas"
        let moved = AsyncStream<Void>.makeStream(), reached = AsyncStream<Void>.makeStream()
        let old = Server { _ in
            reached.continuation.finish()
            for await _ in moved.stream {}
            return .notAvailable
        }
        let earlier = Task { await notes.check(storage: { old }, source: { _ in server }, unsent: { _, _ in false }) }
        for await _ in reached.stream {}
        server = "office"
        moved.continuation.finish()
        await earlier.value
        XCTAssertEqual(notes.state.text, "Synced to WebDAV")
        XCTAssertFalse(notes.state.needsAttention)
    }

    func testReaderToolsIsNeverCutShort() {
        func size(_ tool: String?, width: CGFloat, type: DynamicTypeSize = .large) -> CGSize {
            let label = StudyToolsLabel(tool: tool).font(.subheadline).lineLimit(1).dynamicTypeSize(type)
            return UIHostingController(rootView: label).sizeThatFits(in: CGSize(width: width, height: 200))
        }
        let whole = size("Notes", width: 600)
        XCTAssertEqual(size("Notes", width: whole.width + 1), whole)
        // A long commentary's name gives way. "Reader Tools" keeps its line.
        let long = size("The Pulpit Commentary on the Whole Bible", width: whole.width + 1)
        XCTAssertLessThanOrEqual(long.width, whole.width + 1)
        XCTAssertEqual(long.height, whole.height, accuracy: 0.5)
        // In the largest text only the tool's name is left.
        let largest = size("Notes", width: whole.width + 1, type: .accessibility5)
        XCTAssertLessThan(largest.height, size("Notes", width: 900, type: .accessibility5).height)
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
            ("Devotionals", .commentary), ("Writing", .commentary), ("Notes", .notes), ("Chat", .commentary)
        ]
        for enabled in [false, true] {
            for (value, tool) in modes {
                defaults.removeObject(forKey: PhoneStudyPane.key)
                defaults.removeObject(forKey: "notesPanelVisible")
                defaults.set(value, forKey: "toolPanelMode")
                let pane = PhoneStudyPane(defaults: defaults, aiEnabled: enabled)
                let chat = value == "Chat" && enabled
                XCTAssertEqual(pane.study, LampStudyPane(tool: tool, isChatOpen: chat), "\(value ?? "nil"), AI \(enabled)")
                XCTAssertEqual(pane.mode, tool == .notes ? .notes : .commentary)
                XCTAssertNil(pane.study.pinned)
                XCTAssertEqual(defaults.bool(forKey: "notesPanelVisible"), chat)
                if chat {
                    XCTAssertEqual(pane.chatBackLabel, "Back to Commentary")
                    pane.apply(.closeChat)
                    XCTAssertEqual(pane.study, LampStudyPane())
                }
                XCTAssertNil(defaults.object(forKey: "toolPanelMode"))
            }
        }
    }

    func testVersePersistsAfterMigrationAndReturnsFromChatWithAIOff() throws {
        defaults.set("Notes", forKey: "toolPanelMode")
        let pane = PhoneStudyPane(defaults: defaults, aiEnabled: false)
        XCTAssertEqual(pane.mode, .notes)
        XCTAssertNil(defaults.object(forKey: "toolPanelMode"))
        pane.apply(.pin(village))
        pane.mode = .verse
        XCTAssertEqual(pane.study.showing, .tool(.verse))
        XCTAssertFalse(pane.mode.linksScroll)
        pane.showChat()
        XCTAssertFalse(pane.study.isChatOpen)
        let data = try XCTUnwrap(defaults.data(forKey: PhoneStudyPane.key))
        XCTAssertEqual(try JSONDecoder().decode(LampStudyPane.self, from: data).tool, .verse)
        let enabled = PhoneStudyPane(defaults: defaults, aiEnabled: true)
        enabled.showChat()
        XCTAssertTrue(enabled.study.isChatOpen)
        XCTAssertEqual(enabled.chatBackLabel, "Back to Verse")
        defaults.set("Commentary", forKey: "toolPanelMode")
        let restored = PhoneStudyPane(defaults: defaults, aiEnabled: false)
        XCTAssertFalse(restored.study.isChatOpen)
        XCTAssertEqual(restored.mode, .verse)
        XCTAssertEqual(restored.study.pinned, village)
        restored.mode = .pinned
        restored.apply(.unpin)
        XCTAssertEqual(restored.mode, .verse)
    }

    func testLexiconPersistsAfterMigrationAndReturnsFromChat() throws {
        defaults.set("Notes", forKey: "toolPanelMode")
        let pane = PhoneStudyPane(defaults: defaults, aiEnabled: true)
        XCTAssertEqual(pane.mode, .notes)
        XCTAssertNil(defaults.object(forKey: "toolPanelMode"))
        pane.mode = .lexicon
        pane.showChat()
        XCTAssertEqual(pane.chatBackLabel, "Back to Lexicon")
        let data = try XCTUnwrap(defaults.data(forKey: PhoneStudyPane.key))
        let saved = try JSONDecoder().decode(LampStudyPane.self, from: data)
        XCTAssertEqual(saved.tool.rawValue, "dictionary")
        XCTAssertTrue(saved.isChatOpen)
        defaults.set("Commentary", forKey: "toolPanelMode")
        let restored = PhoneStudyPane(defaults: defaults, aiEnabled: false)
        XCTAssertFalse(restored.study.isChatOpen)
        XCTAssertEqual(restored.mode, .lexicon)
        XCTAssertFalse(restored.mode.linksScroll)
        XCTAssertNil(defaults.object(forKey: "toolPanelMode"))
    }

    func testLookupClosesChatAndSavesLexicon() throws {
        let pane = PhoneStudyPane(defaults: defaults, aiEnabled: true)
        pane.mode = .notes
        pane.showChat()
        XCTAssertTrue(pane.study.isChatOpen)
        pane.lookUp(.strongs("H430"))
        XCTAssertFalse(pane.study.isChatOpen)
        XCTAssertEqual(pane.study.showing, .tool(.lexicon))
        let data = try XCTUnwrap(defaults.data(forKey: PhoneStudyPane.key))
        XCTAssertEqual(try JSONDecoder().decode(LampStudyPane.self, from: data), pane.study)
    }

    func testSheetStrongsLinkDismissesBeforeShowingWord() {
        let pane = PhoneStudyPane(defaults: defaults, aiEnabled: false)
        pane.mode = .lexicon
        let route = PhoneLexiconRoute(pane: pane, visible: true)
        var dismissed = false
        let exit = StudySheetExit {
            XCTAssertEqual(pane.mode, .lexicon)
            dismissed = true
        }
        route.open(.strongs("G26", translationID: "KJV"), leaving: exit) { XCTFail("Unexpected sheet") }
        XCTAssertTrue(dismissed)
        XCTAssertEqual(pane.mode, .lexicon)
        guard case .word(let shown) = pane.lexicon else { return XCTFail("Missing word") }
        XCTAssertEqual(shown.word.strongs, ["G26"])
        XCTAssertEqual(shown.sourceTranslationID, "KJV")
    }

    private struct SheetProbe: View {
        @Environment(\.readerLexicon) var lexicon
        @Environment(\.leaveStudySheet) var exit
        let capture: (PhoneLexiconRoute, StudySheetExit?) -> Void

        var body: some View {
            let _ = capture(lexicon, exit)
            Color.clear.frame(width: 1, height: 1)
        }
    }

    func testLocalDictionaryExitLeavesBookOpen() throws {
        let pane = PhoneStudyPane(defaults: defaults, aiEnabled: false)
        pane.mode = .lexicon
        let local = AppNavigator()
        local.open(.dictionaryEntry(village.articlePlace))
        var bookOpen = true
        var route: PhoneLexiconRoute?
        var exit: StudySheetExit?
        let sheet = SheetProbe { lexicon, leave in
            route = lexicon
            exit = leave
        }
            .localStudySheet(local, lexicon: PhoneLexiconRoute(pane: pane, visible: true))
            .environment(\.readerLexicon, PhoneLexiconRoute())
            .environment(\.leaveStudySheet, StudySheetExit { bookOpen = false })
        XCTAssertNotNil(ImageRenderer(content: sheet).cgImage)
        XCTAssertFalse(local.path.isEmpty)
        try XCTUnwrap(exit).dismiss()
        try XCTUnwrap(route).open(.strongs("G26")) { XCTFail("Unexpected sheet") }
        XCTAssertTrue(local.path.isEmpty)
        XCTAssertTrue(bookOpen)
        XCTAssertEqual(pane.mode, .lexicon)
    }

    func testPaneLexiconExitReleasesSearchAndAnalysis() {
        let view = PhoneWordLookup.strongs("G26").view(translationID: "BSB", inPane: true)
        var search: StrongsSearchItem? = StrongsSearchItem(strongsNum: "G26")
        var analysis: StrongsAnalysisItem? = StrongsAnalysisItem(key: "G26")
        view.sheetExit(for: Binding(get: { search }, set: { search = $0 }))?.dismiss()
        XCTAssertNil(search)
        XCTAssertNotNil(analysis)
        view.sheetExit(for: Binding(get: { analysis }, set: { analysis = $0 }))?.dismiss()
        XCTAssertNil(analysis)
    }

    func testLexiconLemmaUsesReaderTextOutsideGreekAndHebrew() {
        XCTAssertEqual(LexiconEntryView.lemmaColor("agape"), LampTheme.readerText)
        XCTAssertEqual(LexiconEntryView.lemmaColor("ἀγάπη"), .lampOriginalLanguage)
        XCTAssertEqual(LexiconEntryView.lemmaColor("אֵל"), .lampOriginalLanguage)
        XCTAssertEqual(PhoneVerseTool.wordColor("love"), .primary)
    }

    func testHeadwordSensesStayOnTheirSheetEvenBesideLexicon() {
        let pane = PhoneStudyPane(defaults: defaults, aiEnabled: false)
        pane.mode = .lexicon
        let route = PhoneLexiconRoute(pane: pane, visible: true)
        var senses = PhoneWordLookup.strongs("light")
        senses.isHeadword = true
        var presented = false
        route.open(senses) { presented = true }
        XCTAssertTrue(presented)
        XCTAssertFalse(route.canOpenInPane(senses))
        XCTAssertNil(pane.lexicon)
    }

    func testTapsLeaveOtherToolsPinsAndCoveringChatAlone() {
        let pane = PhoneStudyPane(defaults: defaults, aiEnabled: true)
        pane.apply(.pin(greek))
        let route = PhoneLexiconRoute(pane: pane, visible: true)
        for mode in [ToolPanelMode.pinned, .commentary, .notes, .verse, .lexicon] {
            pane.mode = mode
            if mode == .lexicon { pane.showChat() }
            let before = pane.study
            var sheets = 0
            route.open(.strongs("G26"), leaving: StudySheetExit { XCTFail("Left host") }) { sheets += 1 }
            XCTAssertEqual(sheets, 1)
            XCTAssertEqual(pane.study, before)
            XCTAssertNil(pane.lexicon)
        }
    }

    func testPaneOpensTheDisplayedLexiconAndFollowsTheReadersTranslation() {
        let lookup = PhoneWordLookup.strongs("G26")
        let target = lookup.forPane(page: 1, in: ["first", "strongs"])
        XCTAssertNil(target.sourceTranslationID)
        XCTAssertEqual(target.selectedPage(in: ["other", "first", "strongs"]), 2)
        XCTAssertNil(target.selectedPage(in: ["first"]))
        XCTAssertEqual(target.view(translationID: "BSB", inPane: true).translationId, "BSB")
        XCTAssertEqual(target.view(translationID: "KJV", inPane: true).translationId, "KJV")
        let exact = lookup.forPane(page: 0, in: ["user-é"])
        XCTAssertEqual(exact.selectedPage(in: ["user-e\u{301}", "user-é"]), 1)
    }

    func testOpeningPageOnlyAppliesOncePerRequest() {
        let pane = PhoneStudyPane(defaults: defaults, aiEnabled: false)
        let keys = ["first", "strongs"]
        let word = PhoneWordLookup.strongs("G26")
        pane.lookUp(word.forPane(page: 1, in: keys))
        guard case .word(let lookup) = pane.lexicon else { return XCTFail("Missing lookup") }
        XCTAssertEqual(lookup.selectedPage(in: keys), 1)
        lookup.selectPage(0, in: keys)
        XCTAssertEqual(lookup.selectedPage(in: keys), 0)
        pane.mode = .verse
        pane.mode = .lexicon
        guard case .word(let reopened) = pane.lexicon else { return XCTFail("Missing lookup") }
        XCTAssertEqual(reopened.selectedPage(in: ["strongs", "first"]), 1)
        XCTAssertEqual(word.forPane(page: 1, in: keys).selectedPage(in: keys), 1)
    }

    func testOpenInToolPaneRevealsTheReaderAndKeepsTheWholeLookup() {
        let pane = PhoneStudyPane(defaults: defaults, aiEnabled: true)
        pane.apply(.pin(greek))
        pane.showChat()
        defaults.set(false, forKey: "notesPanelVisible")
        let route = PhoneLexiconRoute(pane: pane, visible: false)
        var lookup = PhoneWordLookup.strongs("H430", translationID: "KJV")
        XCTAssertFalse(PhoneLexiconRoute().canOpenInPane(lookup))
        XCTAssertTrue(route.canOpenInPane(lookup))
        lookup.lexicon = "strongs"
        lookup.query = "god*"
        lookup = lookup.forPane(page: 0, in: ["strongs"])
        var dismissed = false
        route.openInPane(lookup, leaving: StudySheetExit {
            XCTAssertTrue(pane.study.isChatOpen)
            dismissed = true
        })
        XCTAssertTrue(dismissed)
        XCTAssertTrue(defaults.bool(forKey: "notesPanelVisible"))
        XCTAssertFalse(pane.study.isChatOpen)
        XCTAssertEqual(pane.mode, .lexicon)
        XCTAssertEqual(pane.study.pinned, greek)
        guard case .word(let shown) = pane.lexicon else { return XCTFail("Missing word") }
        XCTAssertEqual(shown.id, lookup.id)
        XCTAssertEqual(route.paneWordID, lookup.id)
        pane.lookUp(.strongs("H430"))
        XCTAssertNotEqual(route.paneWordID, lookup.id, "Even the same key can be a different word")
        pane.mode = .commentary
        XCTAssertNil(route.paneWordID)
        XCTAssertEqual(shown.panePage.key, "strongs")
        let view = shown.view(translationID: "BSB", inPane: true)
        XCTAssertEqual(view.translationId, "KJV")
        XCTAssertEqual(view.readerTranslationId, "BSB")
        XCTAssertEqual(view.restrictToLexicon, "strongs")
        XCTAssertEqual(view.searchQuery, "god*")
    }

    func testReaderWordUpdatesVisibleLexiconWithoutReplacingPin() {
        let pane = PhoneStudyPane(defaults: defaults, aiEnabled: false)
        pane.apply(.pin(greek))
        pane.mode = .lexicon
        let route = PhoneLexiconRoute(pane: pane, visible: true)
        let lookup = PhoneWordLookup.strongs("H430")
        route.open(lookup) { XCTFail("Unexpected sheet") }
        XCTAssertEqual(pane.mode, .lexicon)
        guard case .word(let shown) = pane.lexicon else { return XCTFail("Missing word") }
        XCTAssertEqual(shown.id, lookup.id)
        XCTAssertEqual(pane.study.pinned, greek)
        XCTAssertTrue(pane.study.backSteps.isEmpty)
        pane.mode = .pinned
        XCTAssertEqual(pane.study.showing, .pinned(greek))
    }

    func testSearchCommentaryLexiconOpensTheVerseInTheReader() {
        var left = false
        var opened: Int?
        let reader = ReaderDestination(translationID: "BSB") { verse in
            XCTAssertTrue(left)
            opened = verse
        }
        var sheet = CommentaryEntrySheet(moduleId: "test", entryId: "note", verseId: nil,
                                         translationId: "KJV", reader: reader)
        var deferred: (() -> Void)?
        sheet.schedule = { delay, open in
            XCTAssertTrue(left)
            XCTAssertEqual(delay, 0.3)
            deferred = open
        }
        let lookup = sheet.lexicon(for: "G26", leaving: StudySheetExit { left = true })
        XCTAssertEqual(lookup.translationId, "KJV")
        XCTAssertEqual(lookup.readerTranslationId, "BSB")
        lookup.onNavigateToVerse?(1_001_001)
        XCTAssertTrue(left)
        XCTAssertNil(opened)
        deferred?()
        XCTAssertEqual(opened, 1_001_001)
    }

    func testCommentaryLookupKeepsBothTranslationsForAnalysis() {
        let pane = PhoneStudyPane(defaults: defaults, aiEnabled: false)
        pane.lookUp(.strongs("G26", translationID: "KJV"))
        guard case .word(let lookup) = pane.lexicon else { return XCTFail("Missing commentary lookup") }
        let view = lookup.view(translationID: "BSB", inPane: true)
        XCTAssertEqual(view.translationId, "KJV")
        XCTAssertEqual(view.readerTranslationId, "BSB")
    }

    func testHiddenPaneLeavesWordToSheet() {
        let pane = PhoneStudyPane(defaults: defaults, aiEnabled: true)
        pane.mode = .lexicon
        let route = PhoneLexiconRoute(pane: pane, visible: false)
        var presented = false
        var left = false
        route.open(.strongs("G26"), leaving: StudySheetExit { left = true }) { presented = true }
        XCTAssertTrue(presented)
        XCTAssertFalse(left)
        XCTAssertEqual(pane.mode, .lexicon)
        XCTAssertNil(pane.lexicon)
    }

    func testVerseWordReplacesPreviousLookupWithItsSenseAndGloss() throws {
        let pane = PhoneStudyPane(defaults: defaults, aiEnabled: false)
        pane.lookUp(.strongs("G26"))
        pane.mode = .verse
        let tag = LampVerseAnnotation(kind: "strongs", startOffset: 0, endOffset: 7, text: "created",
                                      strongs: "H853,H01254", morphology: "V", gloss: "create", subKey: "H853,H1254a")
        pane.lookUp(try XCTUnwrap(PhoneVerseRequest.lookup(tag)))
        XCTAssertEqual(pane.study.showing, .tool(.lexicon))
        guard case .word(let lookup) = pane.lexicon else { return XCTFail("Missing Verse lookup") }
        let view = lookup.view(translationID: "BSB", inPane: true)
        XCTAssertTrue(view.inPane)
        XCTAssertNil(lookup.sourceTranslationID)
        XCTAssertEqual(lookup.view(translationID: "KJV", inPane: true).translationId, "KJV")
        XCTAssertEqual(view.strongs, ["H1254"])
        XCTAssertEqual(view.subKeys, ["H1254a"])
        XCTAssertEqual(view.morphology, "V")
        XCTAssertEqual(view.gloss, "create")
    }

    func testReaderSearchReleasesSheetAndKeepsLexiconAndQuery() throws {
        let pane = PhoneStudyPane(defaults: defaults, aiEnabled: false)
        pane.mode = .lexicon
        let result = ModuleSearchResult(id: "1", moduleId: "strongs_hebrew", moduleName: "Hebrew",
                                        moduleType: .dictionary, title: "אֱלֹהִים\u{200E} (H430)", snippet: "",
                                        verseId: nil, rank: 0, strongsKey: "H430", bundledLexiconKey: "strongs")
        let lookup = try XCTUnwrap(result.lexiconLookup(query: "god*"))
        var left = false
        PhoneLexiconRoute(pane: pane, visible: true).open(lookup, leaving: StudySheetExit { left = true }) {
            XCTFail("Unexpected sheet")
        }
        XCTAssertTrue(left)
        guard case .word(let shown) = pane.lexicon else { return XCTFail("Missing search result") }
        let view = shown.view(translationID: "BSB", inPane: true)
        XCTAssertEqual(view.word, "אֱלֹהִים")
        XCTAssertEqual(view.restrictToLexicon, "strongs")
        XCTAssertEqual(view.searchQuery, "god*")
    }

    func testNoteStrongsLinkKeepsItsKeyAndOriginalLanguageColour() {
        let rendered = NoteContentRenderer.render("[John 1:1](lampbible://strongs/G3056)", fontSize: 16)
        XCTAssertTrue(rendered.previewItems.isEmpty)
        let attributes = rendered.attributedString.attributes(at: 0, effectiveRange: nil)
        XCTAssertEqual(attributes[NoteContentRenderer.strongsKey] as? String, "G3056")
        XCTAssertEqual(attributes[.foregroundColor] as? UIColor, .lampOriginalLanguage)
    }

    func testRelaunchRestoresOnePaneIncludingChatAndBack() throws {
        let pane = PhoneStudyPane(defaults: defaults, aiEnabled: true)
        pane.mode = .notes
        pane.apply(.pin(village))
        pane.apply(.pin(person))
        pane.apply(.openChat)
        XCTAssertEqual(Set(defaults.persistentDomain(forName: suite.name)?.keys.map { $0 } ?? []),
                       [PhoneStudyPane.key, LampRecentPins.key])
        let data = try XCTUnwrap(defaults.data(forKey: PhoneStudyPane.key))
        XCTAssertEqual(try JSONDecoder().decode(LampStudyPane.self, from: data), pane.study)
        let restored = PhoneStudyPane(defaults: try XCTUnwrap(UserDefaults(suiteName: suite.name)), aiEnabled: true)
        XCTAssertTrue(restored.study.isChatOpen)
        XCTAssertEqual(restored.mode, .pinned)
        XCTAssertEqual(restored.study.showing, .pinned(person))
        XCTAssertEqual(restored.study.backSteps, [village])
        XCTAssertEqual(restored.study.tool, .notes)
        let disabled = PhoneStudyPane(defaults: defaults, aiEnabled: false)
        XCTAssertEqual(disabled.mode, .pinned)
        XCTAssertEqual(disabled.study.pinned, person)
        disabled.showChat()
        XCTAssertFalse(disabled.study.isChatOpen)
        XCTAssertEqual(disabled.mode, .pinned)
        restored.setAIEnabled(false)
        XCTAssertFalse(restored.study.isChatOpen)
        XCTAssertEqual(restored.mode, .pinned)
        restored.mode = .notes
        let notes = PhoneStudyPane(defaults: defaults, aiEnabled: true)
        XCTAssertEqual(notes.mode, .notes)
        XCTAssertEqual(notes.study.pinned, person)
    }

    func testPeekPinReturnsToTheSameReaderAndRevealsReplacement() {
        let pane = PhoneStudyPane(defaults: defaults, aiEnabled: true)
        let nav = AppNavigator.seeing()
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
        nav.popToRoot()
        nav.open(.dictionaryEntry(village.articlePlace))
        pane.perform(.pin, item: village, place: village.articlePlace, in: nav)
        XCTAssertEqual(nav.currentPlace, .reader)
        XCTAssertEqual(nav.backList.map(\.displayName), ["Today"])
    }

    func testPeekOpenPreservesThePaneAndTheArticleAnchor() throws {
        let pane = PhoneStudyPane(defaults: defaults, aiEnabled: true)
        pane.apply(.pin(person))
        let before = pane.study
        let nav = AppNavigator.seeing()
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

    func testFollowInPlaceBackAndLexiconTool() {
        let pane = PhoneStudyPane(defaults: defaults, aiEnabled: false)
        pane.apply(.pin(village))
        pane.follow(person, at: person.articlePlace, from: village.id)
        XCTAssertEqual(pane.study.showing, .pinned(person))
        XCTAssertEqual(pane.study.backSteps, [village])
        pane.follow(greek, at: greek.articlePlace, from: person.id)
        XCTAssertEqual(pane.mode, .lexicon)
        guard case .entry(let id, let place) = pane.lexicon else { return XCTFail("Missing named entry") }
        XCTAssertEqual(id, greek.id)
        XCTAssertEqual(place, greek.articlePlace)
        XCTAssertEqual(pane.study.pinned, person)
        pane.mode = .pinned
        pane.apply(.back)
        XCTAssertEqual(pane.study.showing, .pinned(village))
        XCTAssertNil(pane.landing)
        XCTAssertTrue(pane.study.backSteps.isEmpty)
        pane.follow(person, at: person.articlePlace, from: person.id)
        XCTAssertEqual(pane.study.showing, .pinned(village))
    }

    func testUnpinKeepsChatOverTheFollowingTool() {
        let pane = PhoneStudyPane(defaults: defaults, aiEnabled: true)
        pane.apply(.pin(village))
        pane.showChat()
        pane.apply(.unpin)
        XCTAssertNil(pane.study.pinned)
        XCTAssertTrue(pane.study.isChatOpen)
        XCTAssertEqual(pane.chatBackLabel, "Back to Commentary")
    }

    func testAIOffBlocksChatAndTurningItOffGivesBackThePane() {
        let pane = PhoneStudyPane(defaults: defaults, aiEnabled: false)
        pane.mode = .notes
        pane.showChat()
        XCTAssertFalse(pane.study.isChatOpen)
        XCTAssertFalse(defaults.bool(forKey: "notesPanelVisible"))
        pane.setAIEnabled(true)
        pane.showChat()
        XCTAssertTrue(defaults.bool(forKey: "notesPanelVisible"))
        XCTAssertTrue(pane.study.isChatOpen)
        XCTAssertEqual(pane.mode, .notes)
        XCTAssertEqual(pane.chatBackLabel, "Back to Notes")
        pane.setAIEnabled(false)
        XCTAssertEqual(pane.study, LampStudyPane(tool: .notes))
        XCTAssertEqual(PhoneStudyPane(defaults: defaults, aiEnabled: true).study, pane.study)
    }

    func testChatKeepsThePinAnchorAndHistoryUntilBack() throws {
        let pane = PhoneStudyPane(defaults: defaults, aiEnabled: true)
        let place = try XCTUnwrap(DictionaryArticlePlace(.dictionaryEntry(moduleID: "places", key: "v", anchor: "map")))
        pane.apply(.pin(person))
        pane.apply(.pin(village), landing: place)
        let before = pane.study
        pane.showChat()
        XCTAssertTrue(pane.study.isChatOpen)
        XCTAssertEqual(pane.mode, .pinned)
        XCTAssertEqual(pane.chatBackLabel, "Back to Bethany")
        pane.apply(.closeChat)
        XCTAssertEqual(pane.study, before)
        XCTAssertEqual(pane.landing, place)
        XCTAssertEqual(pane.recent.entries, [village, person])
    }

    func testWritingPinFromListOrEditorReturnsToReaderWithOnePin() {
        let pane = PhoneStudyPane(defaults: defaults, aiEnabled: true)
        let linked = LinkedWriting(devotional: Devotional(meta: .init(id: "a", title: "  Dawn  ")), moduleId: "journal")
        let item = LampPinnedItem(kind: .writing, moduleID: "journal", key: "a", title: "Dawn")
        XCTAssertEqual(linked.pin, item)
        XCTAssertEqual(item.menuTitle(in: []), "Dawn — Writing")
        let nav = AppNavigator()
        let reader = AppNavigator.Screen.passage(.init(verseID: 1_001_001))
        nav.open(reader)
        for screen in [AppNavigator.Screen.writings, .writing(.init(linked: linked))] {
            pane.apply(.pin(village), landing: village.articlePlace)
            pane.apply(.openChat)
            nav.open(screen)
            XCTAssertEqual(pane.replacementLine(for: item), "Replaces Bethany, which stays in Recent.")
            pane.pinBesideReader(linked.pin, in: nav)
            XCTAssertEqual(nav.path, [reader])
            XCTAssertEqual(pane.study.showing, .pinned(item))
            XCTAssertFalse(pane.study.isChatOpen)
            XCTAssertNil(pane.landing)
            XCTAssertEqual(pane.study.backSteps.first, village)
            XCTAssertEqual(pane.recent.entries, [item, village])
            XCTAssertTrue(defaults.bool(forKey: "notesPanelVisible"))
            pane.apply(.back)
            XCTAssertEqual(pane.study.showing, .pinned(village))
        }
    }

    func testRenamingACoveredWritingKeepsChatAndBack() {
        let pane = PhoneStudyPane(defaults: defaults, aiEnabled: true)
        let original = LampPinnedItem(kind: .writing, moduleID: "writing", key: "id", title: "Morning")
        let renamed = LampPinnedItem(kind: .writing, moduleID: "writing", key: "id", title: "Dawn")
        pane.apply(.pin(village))
        pane.apply(.pin(original))
        pane.showChat()
        pane.refreshWritingTitle(renamed)
        XCTAssertTrue(pane.study.isChatOpen)
        XCTAssertEqual(pane.chatBackLabel, "Back to Dawn")
        XCTAssertEqual(pane.study.backSteps, [village])
        XCTAssertEqual(pane.recent.entries, [renamed, village])
        XCTAssertEqual(PhoneStudyPane(defaults: defaults, aiEnabled: true).study, pane.study)
        pane.mode = .notes
        pane.refreshWritingTitle(original)
        XCTAssertEqual(pane.mode, .notes)
        XCTAssertEqual(pane.study.pinned, renamed)
    }

    func testWritingPinIsReadOnlyAlongsideTheEditor() {
        let linked = LinkedWriting(devotional: Devotional(meta: .init(title: " "), markdownContent: "Saved"),
                                   moduleId: "journal")
        let nav = AppNavigator()
        nav.open(.writing(.init(linked: linked)))
        let pane = PhoneStudyPane(defaults: defaults, aiEnabled: true)
        pane.apply(.pin(linked.pin))
        let page = linked.readingPage(size: 16, image: { _ in }, audio: { _ in }) { _ in }
        XCTAssertEqual(page.viewMode, .read)
        XCTAssertEqual(page.devotionalId, linked.id)
        XCTAssertEqual(page.moduleId, linked.moduleId)
        page.markdownContent = "Attempted change"
        XCTAssertEqual(page.markdownContent, "Saved")
        pane.showChat()
        XCTAssertEqual(pane.chatBackLabel, "Back to Untitled")
        XCTAssertEqual(nav.currentPlace, .writing)
    }

    func testPinnedWritingPreviewsPassagesAndLeavesStrongsToLexicon() throws {
        let url = try XCTUnwrap(URL(string: "lampbible://strongs/G26"))
        XCTAssertNil(PhonePinnedWriting.previewItem(for: ModuleTextLink(url)))
        let passage = ModuleTextLink.passage(reference: 43_011_001, endReference: 43_011_003, translationID: "BSB")
        let entry = try XCTUnwrap(PhonePinnedWriting.previewItem(for: passage))
        XCTAssertEqual(entry.translationId, "BSB")
        XCTAssertNil(PhonePinnedWriting.previewItem(for: .writing(id: "second")))
    }

    func testOpenInWritingLoadsTheExactModuleAndCompleteSavedPage() async throws {
        let db = try UserModulesFixture.empty(in: self)
        let module = "café"
        try db.saveModule(Module(id: module, type: .devotional, name: "Journal", filePath: "journal.lamp", isEditable: true))
        try await UserModulesFixture.move([.devotional], in: db)
        let manager = ModuleSyncManager(database: db)
        addTeardownBlock { [load = manager.initialConflictLoad] in await load?.value }
        let store = WritingStore(database: db, manager: manager)
        let writing = Devotional(meta: .init(title: "Dawn"), markdownContent: "Saved text")
        try await store.saveNew(writing, moduleId: module, publishing: false)
        let pane = PhoneStudyPane(defaults: defaults, aiEnabled: false)
        let nav = AppNavigator()
        nav.open(.passage(.init()))
        let wrong = writing.writingPin(moduleID: "cafe\u{301}")
        pane.apply(.pin(wrong))
        await pane.openWriting(wrong, in: nav, store: store).value
        XCTAssertEqual(nav.currentPlace, .reader)
        let item = writing.writingPin(moduleID: module)
        pane.apply(.pin(item))
        await pane.openWriting(item, in: nav, store: store).value
        guard case .writing(let screen) = nav.path.last else { return XCTFail("Missing editor") }
        XCTAssertEqual(screen.linked.pin.id, item.id)
        XCTAssertEqual(screen.linked.devotional.markdownContent, "Saved text")
        XCTAssertEqual(pane.study.showing, .pinned(item))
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

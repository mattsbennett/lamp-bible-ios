import Foundation
import GRDB
import SwiftUI
import LampModuleKit
import XCTest
@testable import Lamp_Bible

@MainActor
final class HighlightStoreTests: XCTestCase {
    private let first = HighlightManager.Chapter(book: 1, chapter: 1)
    private let second = HighlightManager.Chapter(book: 1, chapter: 2)

    private class Probe: ModuleDatabase {
        var refuse = false
        var failOnRead: Int?
        override func getHighlight(id: Int64) throws -> HighlightEntry? {
            XCTAssertFalse(Thread.isMainThread)
            return try super.getHighlight(id: id)
        }

        var reads = 0
        override func read<T>(_ block: (Database) throws -> T) throws -> T {
            XCTAssertFalse(Thread.isMainThread)
            reads += 1
            if refuse || reads == failOnRead { throw HighlightError.noActiveSet }
            return try super.read { db in
                XCTAssertTrue(db.isInsideTransaction)
                return try block(db)
            }
        }

        override func getHighlights(setId: String, ref: Int) throws -> [HighlightEntry] {
            XCTAssertFalse(Thread.isMainThread)
            return try super.getHighlights(setId: setId, ref: ref)
        }
    }

    private func fixture() throws -> Probe {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
        addTeardownBlock { try FileManager.default.removeItem(at: folder) }
        let store = try Probe(at: folder.appendingPathComponent("usermodules.db"))
        for id in ["a", "b"] {
            try store.saveModule(Module(id: id, type: .highlights, name: id, filePath: "\(id).lamp", isEditable: true))
            try store.saveHighlightSet(HighlightSet(id: id, moduleId: id, name: id, translationId: "DEMO"))
            try store.saveHighlight(HighlightEntry(setId: id, ref: 1001001, sc: 2, ec: 4, color: .yellow))
            try store.saveHighlightTheme(HighlightTheme(setId: id, color: .yellow, style: .highlight, name: id))
        }
        try store.saveHighlight(HighlightEntry(setId: "b", ref: 1002001, sc: 1, ec: 2, color: .pink))
        return store
    }

    func testPassageUsesOneSnapshotForAllSetsMarksAndThemes() async throws {
        let database = try fixture()
        let passage = try await HighlightStore(database: database).passage(
            translation: "DEMO", chapters: [first, second]
        )
        XCTAssertEqual(database.reads, 1)
        XCTAssertEqual(passage.sets.map(\.id), ["a", "b"])
        XCTAssertEqual(passage.marks[LampExactID("a")]?[1001001]?.map(\.sc), [2])
        XCTAssertEqual(passage.marks[LampExactID("b")]?[1002001]?.map(\.sc), [1])
        XCTAssertEqual(passage.themes[LampExactID("a")]?.map(\.name), ["a"])
    }

    func testProbeCountsBothThemeAccessors() async throws {
        let database = try fixture()
        try await Task.detached {
            _ = try database.getHighlightThemes(setId: "a")
            XCTAssertEqual(database.reads, 1)
            _ = try database.getAllHighlightThemes()
            XCTAssertEqual(database.reads, 2)
        }.value
    }

    func testClaimMessageAlreadyExplainsTheFailedSave() {
        let claim = ModuleDatabase.PersonalWriteError.claimed(.highlights)
        XCTAssertEqual(HighlightPanelModel.saveErrorMessage(claim), claim.localizedDescription)
        let other = HighlightError.noActiveSet
        XCTAssertEqual(HighlightPanelModel.saveErrorMessage(other), "Couldn’t save the highlight. \(other.localizedDescription)")
    }

    func testFirstPublishedPassageAlreadyHasItsMarks() async throws {
        let row = TranslationVerse(translationId: "DEMO", ref: 1001001, book: 1, chapter: 1, verse: 1, text: "In the beginning")
        let next = TranslationVerse(translationId: "DEMO", ref: 1002001, book: 1, chapter: 2, verse: 1, text: "Thus")
        for navigation in [ReaderView.Navigation.chapterOrRange("current", nil), .plan(scrollToEnd: false)] {
            let manager = HighlightManager(database: try fixture())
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
        let store = try fixture()
        let reads = Reads()
        let manager = HighlightManager(database: store) { await reads.afterRead() }
        reads.manager = manager
        reads.action = { count, manager in
            if count == 3 {
                try store.saveHighlight(HighlightEntry(setId: "a", ref: 1001001, sc: 6, ec: 8))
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
        let manager = HighlightManager(database: try fixture()) { await reads.afterRead() }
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
        let manager = HighlightManager(database: try fixture()) { await reads.afterRead() }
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
        let manager = HighlightManager(database: try fixture()) { await reads.afterRead() }
        reads.manager = manager
        await manager.loadHighlights(forChapters: [first], translation: "DEMO")
        reads.count = 0
        reads.action = { count, manager in
            switch count {
            case 1: manager.selectSet("b")
            case 2: manager.changeTheme(try XCTUnwrap(manager.themes(for: "b").first), removing: true)
            case 3, 4: await manager.reloadAfterExternalChange()
            case 5: try manager.removeHighlight(XCTUnwrap(manager.getHighlights(for: 1001001).first))
            default: break
            }
        }
        await manager.loadSetsForTranslation("DEMO", chapters: [first])
        XCTAssertEqual(reads.count, 6)
        XCTAssertEqual(manager.activeSetId, "b")
        XCTAssertTrue(manager.themes(for: "b").isEmpty)
        XCTAssertFalse(manager.hasHighlights(for: 1001001))
        XCTAssertNil(manager.pendingReload)
    }

    func testRetiredLoadRefreshesTheChaptersStillShown() async throws {
        let store = try fixture()
        let reads = Reads()
        let manager = HighlightManager(database: store) { await reads.afterRead() }
        reads.manager = manager
        await manager.loadHighlights(forChapters: [first], translation: "DEMO")
        reads.action = { count, manager in
            guard count == 2 else { return }
            try store.saveHighlight(HighlightEntry(setId: "a", ref: 1001001, sc: 6, ec: 8))
            await manager.reloadAfterExternalChange()
        }
        await manager.loadHighlights(forChapters: [second], translation: "DEMO") { reads.count < 2 }
        await manager.pendingReload?.value
        XCTAssertEqual(manager.getHighlights(for: 1001001).map(\.sc), [2, 6])
    }

    func testFailedReadAfterTwoImportsSchedulesARefresh() async throws {
        let store = try fixture()
        store.failOnRead = 3
        let reads = Reads()
        let manager = HighlightManager(database: store) { await reads.afterRead() }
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
        let store = try fixture()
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
        let saved = try await Task.detached { try store.getHighlights(setId: "a", ref: 1001001) }.value
        XCTAssertEqual(saved.map(\.sc), [0])
    }

    func testSwitchingSetsShowsMarksAndEditsImmediately() async throws {
        let store = try fixture()
        let manager = HighlightManager(database: store)
        await manager.loadHighlights(forChapters: [first, second], translation: "DEMO")
        XCTAssertEqual(manager.getHighlights(for: 1001001).map(\.setId), ["a"])
        XCTAssertFalse(manager.hasHighlights(for: 1002001))
        manager.selectSet("b")
        XCTAssertEqual(manager.getHighlights(for: 1001001).map(\.setId), ["b"])
        XCTAssertEqual(manager.getHighlights(for: 1002001).map(\.sc), [1])
        XCTAssertEqual(manager.themes(for: "b").map(\.name), ["b"])
        let added = try manager.addHighlight(ref: 1002001, startChar: 5, endChar: 9,
                                             style: .highlight, color: .yellow, to: manager.target)
        XCTAssertEqual(manager.getHighlights(for: 1002001).last?.id, try XCTUnwrap(added.id))
        try manager.updateHighlight(added, newSc: 6, newEc: 8)
        manager.selectSet("a")
        XCTAssertFalse(manager.hasHighlights(for: 1002001))
        manager.selectSet("b")
        XCTAssertEqual(manager.getHighlights(for: 1002001).map(\.sc), [1, 6])
        XCTAssertNil(manager.pendingReload)
        XCTAssertEqual(store.reads, 1)
        try manager.removeHighlight(added)
        XCTAssertEqual(manager.getHighlights(for: 1002001).map(\.sc), [1])
        manager.changeTheme(try XCTUnwrap(manager.themes(for: "b").first), removing: true)
        XCTAssertTrue(manager.themes(for: "b").isEmpty)
        await manager.reloadAfterExternalChange()
        XCTAssertTrue(manager.themes(for: "b").isEmpty)
    }

    func testCapturedTargetAfterPageTurnReadsOldVerseWithoutChangingNewPage() async throws {
        let store = try fixture()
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
        let manager = HighlightManager(database: try fixture())
        await manager.loadHighlights(forChapters: [first], translation: "DEMO")
        manager.beginTranslation("OTHER")
        XCTAssertTrue(manager.availableSets.isEmpty)
        XCTAssertNil(manager.activeSetId)
        XCTAssertFalse(manager.hasHighlights(for: 1001001))
    }

    func testFailedPageLoadStillShowsNewMarksAcrossSetSwitches() async throws {
        let store = try fixture()
        let manager = HighlightManager(database: store)
        await manager.loadHighlights(forChapters: [first], translation: "DEMO")
        store.refuse = true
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
    }

    func testDeletingActiveSetSurvivesFailedReload() async throws {
        let store = try fixture()
        let manager = HighlightManager(database: store)
        await manager.loadHighlights(forChapters: [first], translation: "DEMO")
        let deleted = manager.target
        store.refuse = true
        try await manager.deleteHighlightSet(id: "a")
        XCTAssertTrue(manager.loadFailed)
        XCTAssertEqual(manager.availableSets.map(\.id), ["b"])
        XCTAssertEqual(manager.activeSetId, "b")
        XCTAssertEqual(manager.getHighlights(for: 1001001).map(\.setId), ["b"])
        XCTAssertNil(manager.cachedMarks(for: deleted, refs: [1001001]))
        XCTAssertTrue(manager.themes(for: "a").isEmpty)
    }

    func testFailedLoadRetriesBeforeMakingAFirstSet() async throws {
        let store = try fixture()
        let manager = HighlightManager(database: store)
        store.refuse = true
        await manager.loadHighlights(forChapters: [first], translation: "DEMO")
        XCTAssertTrue(manager.loadFailed)
        XCTAssertNil(manager.pendingReload)
        XCTAssertEqual(store.reads, 2)
        store.refuse = false
        let target = try await manager.resolved(manager.target)
        XCTAssertEqual(target.setId, "a")
        XCTAssertTrue(manager.hasHighlights(for: 1001001))
        XCTAssertFalse(manager.loadFailed)
    }

    func testSearchRemovalChecksTheSetAndUpdatesTheShownMarks() async throws {
        let store = try fixture()
        let manager = HighlightManager(database: store)
        await manager.loadHighlights(forChapters: [first], translation: "DEMO")
        let id = try XCTUnwrap(manager.getHighlights(for: 1001001).first?.id)
        let other = try await manager.removeSearchHit(id: id, setId: "b")
        XCTAssertFalse(other)
        XCTAssertTrue(manager.hasHighlights(for: 1001001))
        let removed = try await manager.removeSearchHit(id: id, setId: "a")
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
        let manager = HighlightManager(database: try fixture()) { await pause.once() }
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
        let manager = HighlightManager(database: try fixture()) { await pause.once() }
        let reading = Task {
            defer { pause.started.continuation.finish() }
            await manager.loadHighlights(forChapters: [first], translation: "DEMO")
        }
        for await _ in pause.started.stream {}
        let mark = try manager.addHighlight(ref: 1001001, startChar: 5, endChar: 8, style: .highlight,
                                            color: .pink, to: .init(setId: "a", translationId: "DEMO"))
        await pause.resume()
        await reading.value
        XCTAssertEqual(manager.getHighlights(for: 1001001).last?.id, try XCTUnwrap(mark.id))
    }
}

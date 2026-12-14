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
        override func getHighlight(id: Int64) throws -> HighlightEntry? {
            XCTAssertFalse(Thread.isMainThread)
            return try super.getHighlight(id: id)
        }

        var reads = 0
        override func read<T>(_ block: (Database) throws -> T) throws -> T {
            XCTAssertFalse(Thread.isMainThread)
            reads += 1
            if refuse { throw HighlightError.noActiveSet }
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

    func testPassageUsesOneSnapshotAndOnlyReadsTheSelectedMarks() async throws {
        let database = try fixture()
        let passage = try await HighlightStore(database: database).passage(
            translation: "DEMO", chapters: [first, second], activeSetId: "b"
        )
        XCTAssertEqual(database.reads, 1)
        XCTAssertEqual(passage.sets.map(\.id), ["a", "b"])
        XCTAssertNil(passage.marks[LampExactID("a")])
        XCTAssertEqual(passage.marks[LampExactID("b")]?[1002001]?.map(\.sc), [1])
        XCTAssertEqual(passage.themes[LampExactID("a")]?.map(\.name), ["a"])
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

    @MainActor private final class Imports {
        weak var manager: HighlightManager?
        var reads = 0

        func afterRead() async {
            reads += 1
            // Finite even if the reader loses its bound.
            guard reads <= 4, let manager else { return }
            if reads == 3 {
                do {
                    try manager.addHighlight(ref: 1001001, startChar: 6, endChar: 8, style: .highlight,
                                             color: .pink, to: .init(setId: "a", translationId: "DEMO"))
                } catch { XCTFail("\(error)") }
            }
            await manager.reloadAfterExternalChange()
        }
    }

    func testContinuousImportsLetTheReaderPublishThenCatchUp() async throws {
        let imports = Imports()
        let manager = HighlightManager(database: try fixture()) { await imports.afterRead() }
        imports.manager = manager
        await manager.loadHighlights(forChapters: [first], translation: "DEMO")
        XCTAssertEqual(imports.reads, 3)
        XCTAssertEqual(manager.getHighlights(for: 1001001).map(\.sc), [2])
        await manager.pendingReload?.value
        XCTAssertEqual(manager.getHighlights(for: 1001001).map(\.sc), [2, 6])
    }

    func testSwitchingSetsLoadsMarksOnDemandAndKeepsThemesAvailable() async throws {
        let store = try fixture()
        let manager = HighlightManager(database: store)
        await manager.loadHighlights(forChapters: [first, second], translation: "DEMO")
        XCTAssertEqual(manager.getHighlights(for: 1001001).map(\.setId), ["a"])
        XCTAssertFalse(manager.hasHighlights(for: 1002001))
        manager.selectSet("b")
        XCTAssertFalse(manager.hasHighlights(for: 1001001))
        XCTAssertEqual(manager.themes(for: "b").map(\.name), ["b"])
        await manager.pendingReload?.value
        XCTAssertEqual(manager.getHighlights(for: 1001001).map(\.setId), ["b"])
        XCTAssertEqual(manager.getHighlights(for: 1002001).map(\.sc), [1])
        XCTAssertEqual(manager.themes(for: "b").map(\.name), ["b"])
        let added = try manager.addHighlight(ref: 1002001, startChar: 5, endChar: 9,
                                             style: .highlight, color: .yellow, to: manager.target)
        XCTAssertEqual(manager.getHighlights(for: 1002001).last?.id, try XCTUnwrap(added.id))
        try manager.updateHighlight(added, newSc: 6, newEc: 8)
        manager.selectSet("a")
        await manager.pendingReload?.value
        XCTAssertFalse(manager.hasHighlights(for: 1002001))
        manager.selectSet("b")
        await manager.pendingReload?.value
        XCTAssertEqual(manager.getHighlights(for: 1002001).map(\.sc), [1, 6])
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

    func testFailedLoadRetriesBeforeMakingAFirstSet() async throws {
        let store = try fixture()
        let manager = HighlightManager(database: store)
        store.refuse = true
        await manager.loadHighlights(forChapters: [first], translation: "DEMO")
        XCTAssertTrue(manager.loadFailed)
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

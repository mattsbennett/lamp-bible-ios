import XCTest
import LampCore
import SwiftUI
import UIKit
@testable import Lamp_Bible

/// The row of the commentary panel the note sheet's arrow lands on: the one
/// drawing the note's unit, found by its id among rows made as the panel
/// makes them (`CommentaryPanelPages.rows`).
final class CommentaryLandingTests: XCTestCase {
    private static let module = "landing"

    /// A unit of John 1 at `verse`; with no `note` it is a title-only
    /// section.
    private static func unit(
        _ id: String, verse: Int = 1, parent: String? = nil, title: String? = nil, note: String? = nil, order: Int
    ) -> LampCommentaryUnit {
        LampCommentaryUnit(
            unitID: "\(module):\(id)",
            moduleID: module,
            moduleName: "Notes",
            bookNumber: 43,
            chapterNumber: 1,
            startReference: 43_001_000 + verse,
            endReference: nil,
            unitType: note == nil ? "section" : "verse",
            level: 1,
            parentID: parent.map { "\(module):\($0)" },
            title: title,
            commentary: note,
            orderIndex: order,
            hasChildren: note == nil
        )
    }

    private static func rows(_ units: [LampCommentaryUnit]) throws -> [CommentaryPanelRow] {
        try CommentaryPanelPages.rows(pages: [LampCommentaryPage(units: units)], abbreviations: nil, fontSize: 17)
    }

    /// Two notes at one verse are two rows: a landing on the second is the
    /// second, not the first row at its verse.
    func testTheSecondOfTwoRowsAtOneVerse() throws {
        let rows = try Self.rows([
            Self.unit("first", verse: 5, note: "The first note on 1:5.", order: 0),
            Self.unit("second", verse: 5, note: "The second note on 1:5.", order: 1),
        ])
        XCTAssertEqual(rows.map(\.unit.startReference), [43_001_005, 43_001_005])
        XCTAssertEqual(CommentaryPanelPages.rowIndex(holding: "\(Self.module):second", in: rows), 1)
        XCTAssertEqual(CommentaryPanelPages.rowIndex(holding: "\(Self.module):first", in: rows), 0)
        XCTAssertNil(CommentaryPanelPages.rowIndex(holding: "\(Self.module):elsewhere", in: rows))
    }

    /// A title-only section folded into the trail of the row under it has
    /// no row of its own: a link to it lands on the row whose trail holds it.
    func testATitleOnlyUnitLandsOnTheRowWhoseTrailHoldsIt() throws {
        let rows = try Self.rows([
            Self.unit("opening", title: "Opening", order: 0),
            Self.unit("prologue", parent: "opening", title: "The Prologue", order: 1),
            Self.unit("note", verse: 2, parent: "prologue", note: "The Word was with God.", order: 2),
            Self.unit("later", verse: 6, note: "A man sent from God.", order: 3),
        ])
        XCTAssertEqual(rows.map(\.unit.unitID), ["\(Self.module):prologue", "\(Self.module):note", "\(Self.module):later"])
        XCTAssertEqual(rows[0].foldedUnitIDs, ["\(Self.module):opening"])
        XCTAssertEqual(rows[0].outlineTrail, ["Opening"])
        XCTAssertEqual(CommentaryPanelPages.rowIndex(holding: "\(Self.module):opening", in: rows), 0)
        XCTAssertEqual(CommentaryPanelPages.rowIndex(holding: "\(Self.module):prologue", in: rows), 0)
        XCTAssertEqual(CommentaryPanelPages.rowIndex(holding: "\(Self.module):later", in: rows), 2)
    }

    /// Ids are compared by their bytes, as core compares them: two units
    /// whose ids differ only in Unicode form are two rows, and a landing on
    /// the second finds the second.
    func testIDsAreComparedByBytes() throws {
        let composed = "caf\u{E9}"
        let decomposed = "cafe\u{301}"
        XCTAssertEqual(composed, decomposed, "Swift's == takes them for one")
        let rows = try Self.rows([
            Self.unit(composed, verse: 3, note: "Composed.", order: 0),
            Self.unit(decomposed, verse: 3, note: "Decomposed.", order: 1),
        ])
        XCTAssertEqual(rows.count, 2)
        XCTAssertEqual(CommentaryPanelPages.rowIndex(holding: "\(Self.module):\(decomposed)", in: rows), 1)
        XCTAssertEqual(CommentaryPanelPages.rowIndex(holding: "\(Self.module):\(composed)", in: rows), 0)
    }

    /// A landing is for the panel's rows of its series and book, made once
    /// and given up when the panel doesn't make it in time.
    @MainActor
    func testALandingIsForItsSeriesAndBookAndGoesStale() {
        let landings = CommentaryLandings()
        let asked = Date(timeIntervalSince1970: 1_000)
        landings.land(series: "Notes", bookNumber: 43, unitID: "\(Self.module):note", now: asked)
        let landing = try? XCTUnwrap(landings.pending)
        XCTAssertEqual(landing?.isFor(series: "Notes", book: 43), true)
        XCTAssertEqual(landing?.isFor(series: "Other", book: 43), false)
        XCTAssertEqual(landing?.isFor(series: "Notes", book: 44), false)
        XCTAssertEqual(landing?.isStale(at: asked.addingTimeInterval(1)), false)
        XCTAssertEqual(landing?.isStale(at: asked.addingTimeInterval(CommentaryLanding.patience + 1)), true)

        // A later arrow replaces it: the earlier one, once made, clears nothing.
        landings.land(series: "Notes", bookNumber: 43, unitID: "\(Self.module):later", now: asked)
        landings.done(landing?.serial ?? 0)
        XCTAssertEqual(landings.pending?.unitID, "\(Self.module):later")
        landings.done(landings.pending?.serial ?? 0)
        XCTAssertNil(landings.pending)
    }
}

/// The panel's list itself, hosted in a window: it lands on the row asked
/// for, the second of two at one verse, and the reader settling on that
/// verse leaves it there, where it used to pull back to the first.
final class CommentaryLandingListTests: XCTestCase {
    @MainActor
    func testTheListLandsOnTheRowAndTheReadersVerseLeavesItThere() throws {
        let verses = [43_001_001, 43_001_005, 43_001_005, 43_001_009, 43_001_012, 43_001_014, 43_001_018]
        let controller = UIKitVerseListController<Int, AnyView>()
        controller.cellContent = { index in
            AnyView(
                Text("Row \(index), verse \(verses[index] % 1_000)")
                    .font(.title2)
                    .frame(maxWidth: .infinity, minHeight: 240, alignment: .topLeading)
                    .padding()
                    .background(index == 2 ? Color.yellow.opacity(0.4) : Color.gray.opacity(0.15))
            )
        }
        let window = UIWindow(frame: CGRect(x: 0, y: 0, width: 390, height: 700))
        // On the host's screen, so the rows are drawn.
        window.windowScene = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first
        window.windowLevel = .alert + 1
        window.rootViewController = controller
        window.makeKeyAndVisible()
        defer { window.isHidden = true }
        controller.view.layoutIfNeeded()
        controller.updateItems(
            verses.enumerated().map { VerseItem(verse: $1, id: "landing_\($0)_\($1)") },
            rawData: Array(verses.indices)
        )
        func settle() { RunLoop.main.run(until: Date().addingTimeInterval(0.6)) }
        settle()
        XCTAssertEqual(controller.indexAtReadingLine(), 0)

        // A short hold, over by the time the checks below run.
        controller.landingHold = 0.3
        controller.land(at: 2)
        settle()
        XCTAssertEqual(controller.indexAtReadingLine(), 2, "landed on the second row at 1:5")
        Self.keep(window, as: "landed")

        // The reader, moved to 1:5, tells the panel its verse: the landed row
        // already starts there, so it stays.
        controller.scrollToVerse(43_001_005)
        settle()
        XCTAssertEqual(controller.indexAtReadingLine(), 2, "verse sync pulled the panel back to the first row at 1:5")

        // Another verse still moves it, and coming back to 1:5 from there
        // finds its first row, as before.
        controller.scrollToVerse(43_001_009)
        settle()
        XCTAssertEqual(controller.indexAtReadingLine(), 3)
        controller.scrollToVerse(43_001_005)
        settle()
        XCTAssertEqual(controller.indexAtReadingLine(), 1)

        // Just landed, the reader's jump reports its verse in its own
        // numbering, which may name another row: the landed row stands
        // through it (found by Codex).
        controller.landingHold = 5
        controller.land(at: 2)
        settle()
        XCTAssertEqual(controller.indexAtReadingLine(), 2)
        controller.scrollToVerse(43_001_012)
        settle()
        XCTAssertEqual(controller.indexAtReadingLine(), 2, "the reader's jump undid the landing")

        // A drag of the reader ends the hold: where it settles is followed
        // (found by Codex).
        controller.readerBeganDragging()
        controller.scrollToVerse(43_001_012)
        settle()
        XCTAssertEqual(controller.indexAtReadingLine(), 4, "the reader's own drag was held off")
    }

    /// The window drawn, kept as an attachment and, where the host allows,
    /// as a file under `/tmp/p4y-landing`.
    @MainActor
    private static func keep(_ window: UIWindow, as name: String) {
        let image = UIGraphicsImageRenderer(bounds: window.bounds).image { context in
            window.layer.render(in: context.cgContext)
        }
        guard let data = image.pngData() else { return }
        let folder = URL(fileURLWithPath: "/tmp/p4y-landing", isDirectory: true)
        try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        try? data.write(to: folder.appendingPathComponent("\(name).png"))
    }
}

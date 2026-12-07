import XCTest
import CoreGraphics
import LampModuleKit
@testable import Lamp_Bible

/// A book table's cells reaching down rows as well as across columns: rows
/// built as a book gives them, through core's grid, to the frames the reader
/// draws each cell at.
final class BookTableFramesTests: XCTestCase {
    private func cell(
        _ text: String, _ column: Int, rowSpan: Int = 1, columnSpan: Int = 1
    ) -> LampBookTableCell {
        LampBookTableCell(
            content: LampBookAnnotatedText(text: text),
            column: column, columnSpan: columnSpan, rowSpan: rowSpan
        )
    }

    private func row(_ cells: LampBookTableCell...) -> LampBookTableRow {
        LampBookTableRow(cells: cells)
    }

    private struct Solved {
        let drawn: [BookTableFrames.Drawn]
        let rowHeights: [CGFloat]
        let frames: [CGRect]
        let size: CGSize

        func frame(of text: String) -> CGRect {
            frames[drawn.firstIndex { $0.cell?.content.text == text }!]
        }
    }

    /// The table laid out as the reader lays it out, each drawn slot as tall
    /// as `heights` says by the text in it (0 for a gap, or one not named).
    private func solve(
        _ rows: [LampBookTableRow],
        columnWidths: [CGFloat],
        heights: [String: CGFloat],
        spacing: CGFloat = 1
    ) -> Solved {
        let drawn = BookTableFrames.drawn(rows: rows, columnCount: columnWidths.count)
        let slots = drawn.map(\.slot)
        let rowHeights = BookTableFrames.rowHeights(
            slots: slots,
            heights: drawn.map { $0.cell.flatMap { heights[$0.content.text] } ?? 0 },
            spacing: spacing
        )
        return Solved(
            drawn: drawn,
            rowHeights: rowHeights,
            frames: BookTableFrames.frames(
                slots: slots, columnWidths: columnWidths, rowHeights: rowHeights, spacing: spacing
            ),
            size: BookTableFrames.size(columnWidths: columnWidths, rowHeights: rowHeights, spacing: spacing)
        )
    }

    func testASpanningCellReachesDownItsRows() {
        let solved = solve(
            [row(cell("A", 0, rowSpan: 3), cell("B", 1)), row(cell("C", 1)), row(cell("D", 1))],
            columnWidths: [100, 100],
            heights: ["A": 20, "B": 20, "C": 20, "D": 20]
        )
        let a = solved.frame(of: "A")
        XCTAssertEqual(a.minY, solved.frame(of: "B").minY)
        XCTAssertEqual(a.maxY, solved.frame(of: "D").maxY)
        XCTAssertEqual(a.height, 62)
        XCTAssertEqual(solved.drawn.first { $0.cell?.content.text == "A" }?.slot.rowSpan, 3)
        XCTAssertEqual(solved.drawn.count, 4, "the slots A covers get no view")
    }

    func testATallSpanningCellSharesItsShortfallAmongItsRows() {
        let solved = solve(
            [row(cell("A", 0, rowSpan: 2), cell("B", 1)), row(cell("C", 1))],
            columnWidths: [100, 100],
            heights: ["A": 100, "B": 20, "C": 20]
        )
        XCTAssertEqual(solved.rowHeights, [49.5, 49.5])
        XCTAssertEqual(solved.frame(of: "A").height, 100)
        XCTAssertEqual(solved.frame(of: "B").height, 49.5)
        XCTAssertEqual(solved.frame(of: "C").minY, 50.5)
        XCTAssertEqual(solved.size.height, 100)
    }

    func testAShortSpanningCellAddsNothing() {
        let solved = solve(
            [row(cell("A", 0, rowSpan: 2), cell("B", 1)), row(cell("C", 1))],
            columnWidths: [100, 100],
            heights: ["A": 10, "B": 30, "C": 30]
        )
        XCTAssertEqual(solved.rowHeights, [30, 30])
        XCTAssertEqual(solved.frame(of: "A").height, 61)
    }

    /// Y, inside X's rows, settles first: had X gone first its share would
    /// have made every row 66, already tall enough for Y.
    func testNestedSpansSettleSmallestFirst() {
        let solved = solve(
            [
                row(cell("X", 0, rowSpan: 3), cell("Y", 1, rowSpan: 2), cell("Z0", 2)),
                row(cell("Z1", 2)),
                row(cell("Z2", 2)),
            ],
            columnWidths: [100, 100, 100],
            heights: ["X": 200, "Y": 100, "Z0": 10, "Z1": 10, "Z2": 10]
        )
        // Y: 10 + 10 + 1 short of 100 by 79, 39.5 to each of its rows; then
        // X: 49.5 + 49.5 + 10 + 2 short of 200 by 89, a third to each.
        let third: CGFloat = 89.0 / 3
        XCTAssertEqual(solved.rowHeights.count, 3)
        for (height, expected) in zip(solved.rowHeights, [49.5 + third, 49.5 + third, 10 + third]) {
            XCTAssertEqual(height, expected, accuracy: 0.0001)
        }
        XCTAssertEqual(solved.frame(of: "X").height, 200, accuracy: 0.0001)
        XCTAssertGreaterThanOrEqual(solved.frame(of: "Y").height, 100)
    }

    func testAGapIsDrawnAndACoveredSlotIsNot() {
        let drawn = BookTableFrames.drawn(
            rows: [row(cell("A", 0, rowSpan: 2), cell("B", 1), cell("C", 2)), row(cell("D", 1))],
            columnCount: 3
        )
        let slots = drawn.map { "\($0.slot.row),\($0.slot.column):\($0.cell?.content.text ?? "gap")" }
        XCTAssertEqual(slots, ["0,0:A", "0,1:B", "0,2:C", "1,1:D", "1,2:gap"])
        XCTAssertEqual(Set(drawn.map(\.id)).count, drawn.count, "ids are unique")
        let again = BookTableFrames.drawn(
            rows: [row(cell("A", 0, rowSpan: 2), cell("B", 1), cell("C", 2)), row(cell("D", 1))],
            columnCount: 3
        )
        XCTAssertEqual(again.map(\.id), drawn.map(\.id), "ids are stable")
    }

    func testAColumnSpanTakesItsColumnsAndTheLineBetween() {
        let widths: [CGFloat] = [100, 50, 30]
        let wide = BookTableFrames.Slot(row: 0, column: 0, columnSpan: 2, rowSpan: 1)
        XCTAssertEqual(BookTableFrames.width(of: wide, columnWidths: widths, spacing: 1), 151)
        let solved = solve(
            [row(cell("AB", 0, columnSpan: 2), cell("C", 2)), row(cell("D", 0), cell("E", 1), cell("F", 2))],
            columnWidths: widths,
            heights: ["AB": 10, "C": 10, "D": 10, "E": 10, "F": 10]
        )
        XCTAssertEqual(solved.frame(of: "AB"), CGRect(x: 0, y: 0, width: 151, height: 10))
        XCTAssertEqual(solved.frame(of: "C").minX, 152)
        XCTAssertEqual(solved.frame(of: "AB").maxX, solved.frame(of: "E").maxX)
        XCTAssertEqual(solved.size.width, 182)
    }

    /// Every slot of the table is under exactly one frame, so a merged cell
    /// leaves no gap below it and nothing is drawn twice.
    func testFramesNeverOverlapAndStayInsideTheTable() {
        let widths: [CGFloat] = [80, 60, 120, 40]
        let solved = solve(
            [
                row(cell("A", 0, rowSpan: 3), cell("B", 1, columnSpan: 2), cell("C", 3)),
                row(cell("D", 1, rowSpan: 2, columnSpan: 2)),
                row(cell("E", 3, rowSpan: 2)),
                row(cell("F", 0), cell("G", 2)),
                row(cell("H", 0, columnSpan: 4)),
            ],
            columnWidths: widths,
            heights: ["A": 140, "B": 30, "C": 12, "D": 75, "E": 90, "F": 22, "G": 18, "H": 16]
        )
        let table = CGRect(origin: .zero, size: solved.size)
        for (index, frame) in solved.frames.enumerated() {
            XCTAssertTrue(table.contains(frame), "\(solved.drawn[index].slot) lies outside")
            for other in solved.frames[(index + 1)...] {
                XCTAssertFalse(frame.intersects(other), "\(frame) overlaps \(other)")
            }
        }
        var y: CGFloat = 0
        for height in solved.rowHeights {
            var x: CGFloat = 0
            for width in widths {
                let middle = CGPoint(x: x + width / 2, y: y + height / 2)
                XCTAssertEqual(solved.frames.filter { $0.contains(middle) }.count, 1, "at \(middle)")
                x += width + 1
            }
            y += height + 1
        }
        XCTAssertEqual(solved.frame(of: "A").height, 140, accuracy: 0.0001)
        XCTAssertGreaterThanOrEqual(solved.frame(of: "E").height, 90 - 0.0001)
    }

    func testANarrowColumnIsWidenedAtTheOthersExpense() {
        let widths = BookTableFrames.columnWidths(
            available: 300, shares: [0.1, 0.45, 0.45], minimums: [60, 20, 20]
        )
        XCTAssertEqual(widths, [60, 120, 120])
        // Never past most of the table.
        let capped = BookTableFrames.columnWidths(
            available: 100, shares: [0.5, 0.5], minimums: [90, 10]
        )
        XCTAssertEqual(capped, [60, 40])
    }

    /// A column there only inside spanning cells has almost no share. Its
    /// floor comes out of the others, so the table still fits the width it
    /// was given rather than running past the reader's edge.
    func testTheNarrowestColumnStillFitsTheTableInItsWidth() {
        let widths = BookTableFrames.columnWidths(
            available: 321, shares: [0.5, 0.003, 0.497], minimums: [40, 1, 40], narrowest: 44
        )
        XCTAssertLessThanOrEqual(widths.reduce(0, +), 321 + 0.001)
        XCTAssertGreaterThanOrEqual(widths[1], 44)
        XCTAssertTrue(widths.allSatisfy { $0 >= 44 })
    }

    /// Widening the first two for their long words left the third 16 pt,
    /// less than a cell's padding, when its own minimum was 44 (Codex).
    func testWideningTwoColumnsNeverSqueezesTheThirdBelowItsMinimum() {
        let widths = BookTableFrames.columnWidths(
            available: 300, shares: [0.2, 0.2, 0.6], minimums: [146, 138, 44], narrowest: 44
        )
        XCTAssertGreaterThanOrEqual(widths[2], 44)
        XCTAssertTrue(widths.allSatisfy { $0 >= 44 })
        XCTAssertEqual(widths.reduce(0, +), 300, accuracy: 0.001)
        XCTAssertGreaterThan(widths[0], widths[1], "the longer word keeps the wider column")
    }

    /// Every minimum past an equal split: the columns share the width, the
    /// wider word keeping the wider column, rather than asking for 370 pt
    /// of 300 in a table that doesn't scroll (Codex).
    func testMinimumsPastAnEqualSplitStillFitTheWidth() {
        let widths = BookTableFrames.columnWidths(
            available: 300, shares: [0.2, 0.4, 0.4], minimums: [150, 110, 110], narrowest: 44
        )
        XCTAssertEqual(widths.reduce(0, +), 300, accuracy: 0.001)
        XCTAssertGreaterThanOrEqual(widths[0], widths[1])
        XCTAssertTrue(widths.allSatisfy { $0 >= 44 })
    }

    /// Room for every minimum: each is kept, and a column the first
    /// widening squeezed below its own is held there too. Widening the
    /// first alone left the third 133 pt against its 150.
    func testEveryMinimumIsKeptWhenTheyFit() {
        let widths = BookTableFrames.columnWidths(
            available: 400, shares: [0.1, 0.3, 0.6], minimums: [200, 40, 150]
        )
        XCTAssertEqual(widths[0], 200, accuracy: 0.001)
        XCTAssertEqual(widths[1], 50, accuracy: 0.001)
        XCTAssertEqual(widths[2], 150, accuracy: 0.001)
    }

    /// A long table is drawn a band of rows at a time, and a band runs on
    /// past its size rather than end inside a cell reaching down rows.
    func testALongTableIsBandedBetweenSpanningCells() {
        var rows = (0..<50).map { row(cell("r\($0)", 0), cell("s\($0)", 1)) }
        // Rows 18 to 22: one cell down all five, so 20 is no place to cut.
        rows[18] = row(cell("tall", 0, rowSpan: 5), cell("s18", 1))
        for index in 19...22 { rows[index] = row(cell("s\(index)", 1)) }
        let slots = BookTableFrames.drawn(rows: rows, columnCount: 2).map(\.slot)

        let bands = BookTableFrames.bands(of: slots, rowCount: rows.count, size: 20)

        XCTAssertEqual(bands, [0..<23, 23..<43, 43..<50])
        XCTAssertEqual(BookTableFrames.bands(of: slots, rowCount: 12, size: 20), [0..<12])
        XCTAssertEqual(BookTableFrames.bands(of: [], rowCount: 0, size: 20), [])
    }

    /// A wide table draws the bands its reader's view falls on, a band
    /// touching the view's edge included and one only reaching up to it not.
    func testTheBandsAViewFallsOn() {
        let heights: [CGFloat] = [100, 100, 100, 100]
        // Bands at 0, 101, 202 and 303, a line between.
        XCTAssertEqual(BookTableFrames.bands(reaching: 150, to: 250, heights: heights, spacing: 1), 1..<3)
        XCTAssertEqual(BookTableFrames.bands(reaching: -500, to: 0, heights: heights, spacing: 1), 0..<0)
        XCTAssertEqual(BookTableFrames.bands(reaching: -500, to: 1, heights: heights, spacing: 1), 0..<1)
        XCTAssertEqual(BookTableFrames.bands(reaching: 403, to: 900, heights: heights, spacing: 1), 0..<0)
        XCTAssertEqual(BookTableFrames.bands(reaching: -10, to: 1000, heights: heights, spacing: 1), 0..<4)
    }

    /// A long table's cells are split among its bands in one pass, each
    /// band holding its own rows' cells and no other's.
    func testALongTablesCellsAreSplitAmongItsBands() {
        let rows = (0..<10_000).map { index in
            LampBookTableRow(cells: (0..<5).map { cell("\(index).\($0)", $0) })
        }
        let drawn = BookTableFrames.drawn(rows: rows, columnCount: 5)
        let bands = BookTableFrames.bands(of: drawn.map(\.slot), rowCount: rows.count, size: 20)

        let slices = BookTableFrames.split(drawn, into: bands)

        XCTAssertEqual(slices.count, 500)
        XCTAssertEqual(slices.map(\.count).reduce(0, +), drawn.count)
        for (band, slice) in zip(bands, slices) {
            XCTAssertEqual(slice.count, band.count * 5)
            XCTAssertTrue(slice.allSatisfy { band.contains($0.slot.row) })
        }
    }

    /// A row's likely height is its longest cell's, in lines its columns'
    /// room holds, a cell across two columns having the room of both, and
    /// a span past the table's edge only the table's.
    func testARowsLikelyHeightIsItsLongestCells() {
        let rows = [
            row(cell("short", 0), cell(String(repeating: "x", count: 50), 1)),
            row(cell(String(repeating: "y", count: 50), 0, columnSpan: 2)),
            row(cell(String(repeating: "z", count: 50), 0, columnSpan: .max)),
        ]
        let drawn = BookTableFrames.drawn(rows: rows, columnCount: 2)
        // 100 pt columns, 20 pt of padding, 10 pt characters: 8 a line in
        // one column, 18 across two.
        let heights = BookTableFrames.likelyRowHeights(
            drawn, rowCount: rows.count, columnWidth: 100, padding: 20, characterWidth: 10, lineHeight: 15
        )
        // 7 lines, then 3 and 3, each 15 pt, and 20 pt of padding.
        XCTAssertEqual(heights, [125, 65, 65] as [CGFloat])
    }

    /// A table is worked out once while its view lives, however often it
    /// is redrawn, and again for another document.
    func testATablePlanIsMadeOnce() {
        let rows = (0..<100).map { index in row(cell("\(index)", 0), cell("b", 1)) }
        let plan = BookTablePlan()
        let document = NSObject()
        for _ in 0..<50 {
            _ = plan.made(rows: rows, columnCount: 2, document: document, bandRows: 20)
            _ = plan.likelyRowHeights(columnWidth: 200, padding: 17, characterWidth: 7, lineHeight: 18)
        }
        XCTAssertEqual(plan.preparations, 1)
        XCTAssertEqual(plan.made(rows: rows, columnCount: 2, document: document, bandRows: 20).bands.count, 5)
        _ = plan.made(rows: rows, columnCount: 2, document: NSObject(), bandRows: 20)
        XCTAssertEqual(plan.preparations, 2)
    }
}

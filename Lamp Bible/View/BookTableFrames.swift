import CoreGraphics
import LampModuleKit

/// Where a book table's cells are drawn: which slots of core's grid get a
/// view, how wide its columns are, how tall its rows, and each cell's frame.
///
/// Apart from the views, so that a cell reaching down several rows can be
/// checked without drawing one. SwiftUI's `Grid` spans columns but not rows,
/// so a merged cell left a gap under itself; `BookTableGrid` places cells at
/// the frames worked out here instead.
enum BookTableFrames {
    /// A drawn cell's place: its first row and column, and how many of each
    /// it covers.
    struct Slot: Hashable, Sendable {
        let row, column, columnSpan, rowSpan: Int
    }

    struct Drawn: Identifiable {
        let slot: Slot
        /// Nil for a gap no cell fills, drawn as an empty cell.
        let cell: LampBookTableCell?
        var id: Int
    }

    /// Every slot of core's grid that gets a view: each cell, reaching down
    /// as many rows as the grid lets it, and each gap. A slot a cell above
    /// covers is left out, the cell above being drawn over it.
    static func drawn(rows: [LampBookTableRow], columnCount: Int) -> [Drawn] {
        let stride = max(columnCount, 0) + 1
        var drawn: [Drawn] = []
        for (row, line) in LampBookTableLayout.grid(of: rows, columnCount: columnCount).enumerated() {
            for placement in line where placement.coveringRow == nil {
                drawn.append(Drawn(
                    slot: Slot(
                        row: row, column: placement.column,
                        columnSpan: placement.span, rowSpan: placement.rowSpan
                    ),
                    cell: placement.cell,
                    id: row * stride + placement.column
                ))
            }
        }
        return drawn
    }

    /// Widths by share within `available`, each column at least `narrowest`
    /// (a letter or two) as well as its longest word, the floor taken from
    /// the others' share like any minimum. Floored after sharing, a column
    /// with no cell of its own, there only inside spanning cells, pushed a
    /// table that fitted past the reader's edge, where nothing scrolls.
    /// Found by Codex.
    static func columnWidths(
        available: CGFloat,
        shares: [Double],
        minimums: [CGFloat],
        narrowest: CGFloat
    ) -> [CGFloat] {
        columnWidths(available: available, shares: shares, minimums: minimums.map { max($0, narrowest) })
    }

    /// Widths by share, with any column too narrow for its longest word
    /// widened, up to most of the table, at the others' expense.
    ///
    /// Each column's minimum is kept before the rest is shared out, and a
    /// column the widening squeezed below its own is held there in turn.
    /// Sharing what was left after the first widening, once, gave the third
    /// of 146/138/44 at 300 pt 16 pt, narrower than a cell's padding, and
    /// its text was clipped. Found by Codex. When the minimums together
    /// don't fit, each gives up the same part of what it has above a common
    /// base, the narrowest of them or an equal split of the width if less,
    /// so the table still fits and a long word breaks rather than being cut
    /// off. Kept at the narrowest alone, three wide columns asked for more
    /// than the reader had, and a table of three doesn't scroll (Codex).
    static func columnWidths(
        available: CGFloat,
        shares: [Double],
        minimums: [CGFloat]
    ) -> [CGFloat] {
        guard !shares.isEmpty else { return [] }
        let floors = shares.indices.map { index in
            let minimum = minimums.indices.contains(index) ? minimums[index] : 0
            return max(min(minimum, available * 0.6), 0)
        }
        let reserved = floors.reduce(0, +)
        if reserved >= available {
            let base = min(floors.min() ?? 0, max(available, 0) / CGFloat(floors.count))
            let above = reserved - base * CGFloat(floors.count)
            let room = max(available - base * CGFloat(floors.count), 0)
            guard above > 0 else { return floors.map { _ in base } }
            return floors.map { base + ($0 - base) * room / above }
        }
        var held = Set<Int>()
        while true {
            let rest = available - held.reduce(CGFloat(0)) { $0 + floors[$1] }
            let free = shares.indices.filter { !held.contains($0) }
            let freeShare = free.reduce(0.0) { $0 + max(shares[$1], 0) }
            let widths = shares.indices.map { index -> CGFloat in
                if held.contains(index) { return floors[index] }
                guard freeShare > 0 else { return rest / CGFloat(free.count) }
                return rest * CGFloat(max(shares[index], 0) / freeShare)
            }
            let squeezed = free.filter { widths[$0] < floors[$0] }
            if squeezed.isEmpty { return widths }
            held.formUnion(squeezed)
        }
    }

    /// A slot's width: its columns' and the lines between them.
    static func width(of slot: Slot, columnWidths: [CGFloat], spacing: CGFloat) -> CGFloat {
        let lower = min(max(slot.column, 0), columnWidths.count)
        let upper = min(max(slot.column + slot.columnSpan, lower), columnWidths.count)
        let lines = CGFloat(max(upper - lower - 1, 0))
        return columnWidths[lower..<upper].reduce(0, +) + spacing * lines
    }

    /// Each row's height, given each slot's height (`heights[i]` for
    /// `slots[i]`).
    ///
    /// A row is first as tall as its tallest cell that stays in it. Then each
    /// cell reaching down several rows, the fewest rows first, so that one
    /// inside another's rows settles before the wider: when its rows and the
    /// lines between them come short of it, they share the shortfall equally.
    static func rowHeights(slots: [Slot], heights: [CGFloat], spacing: CGFloat) -> [CGFloat] {
        let rowCount = slots.map { $0.row + max($0.rowSpan, 1) }.max() ?? 0
        var rows = Array(repeating: CGFloat(0), count: rowCount)
        var spanning: [(slot: Slot, height: CGFloat)] = []
        for (slot, height) in zip(slots, heights) {
            if slot.rowSpan <= 1 {
                rows[slot.row] = max(rows[slot.row], height)
            } else {
                spanning.append((slot, height))
            }
        }
        spanning.sort {
            ($0.slot.rowSpan, $0.slot.row, $0.slot.column) < ($1.slot.rowSpan, $1.slot.row, $1.slot.column)
        }
        for (slot, height) in spanning {
            let spanned = slot.row..<(slot.row + slot.rowSpan)
            let given = rows[spanned].reduce(0, +) + spacing * CGFloat(slot.rowSpan - 1)
            let shortfall = height - given
            guard shortfall > 0 else { continue }
            let share = shortfall / CGFloat(slot.rowSpan)
            for row in spanned { rows[row] += share }
        }
        return rows
    }

    /// Each slot's frame in the table, its origin the table's top leading
    /// corner.
    static func frames(
        slots: [Slot],
        columnWidths: [CGFloat],
        rowHeights: [CGFloat],
        spacing: CGFloat
    ) -> [CGRect] {
        let xs = starts(columnWidths, spacing: spacing)
        let ys = starts(rowHeights, spacing: spacing)
        return slots.map { slot in
            let column = min(max(slot.column, 0), columnWidths.count)
            let row = min(max(slot.row, 0), rowHeights.count)
            let lastRow = min(max(row + slot.rowSpan, row), rowHeights.count)
            let lines = CGFloat(max(lastRow - row - 1, 0))
            return CGRect(
                x: xs[column],
                y: ys[row],
                width: width(of: slot, columnWidths: columnWidths, spacing: spacing),
                height: rowHeights[row..<lastRow].reduce(0, +) + spacing * lines
            )
        }
    }

    /// The whole table's size: its columns, its rows and the lines between.
    static func size(columnWidths: [CGFloat], rowHeights: [CGFloat], spacing: CGFloat) -> CGSize {
        CGSize(
            width: columnWidths.reduce(0, +) + spacing * CGFloat(max(columnWidths.count - 1, 0)),
            height: rowHeights.reduce(0, +) + spacing * CGFloat(max(rowHeights.count - 1, 0))
        )
    }

    /// Where each column or row begins, with one past the last: each length
    /// and a line after it.
    private static func starts(_ lengths: [CGFloat], spacing: CGFloat) -> [CGFloat] {
        var starts: [CGFloat] = [0]
        for length in lengths { starts.append(starts[starts.count - 1] + length + spacing) }
        return starts
    }
}

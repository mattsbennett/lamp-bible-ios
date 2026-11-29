//
//  CommentaryPanelPages.swift
//  Lamp Bible
//
//  The commentary panel's rows, from core's pages (P2 of core's
//  RichModulesPlan step 6; Documentation/CommentaryPanelCorePagesPlan.md).
//

import Foundation
import LampCore

/// A unit as the commentary panel draws it: core's unit, which says where it
/// sits, and the phone's stored row, which the cell draws because core's unit
/// carries plain text until 6.2 and the cell draws links.
struct CommentaryPanelRow {
    /// Its place in the panel's rows, which a tapped reference is keyed by.
    let index: Int
    let unit: LampCommentaryUnit
    /// The stored row for `unit`. Goes with core 6.2, whose unit carries the
    /// stored columns.
    let body: CommentaryUnit
    let abbreviations: [CommentaryAbbreviation]?
    /// The outline titles drawn as one line above the unit, outermost first.
    var outlineTrail: [String] = []
}

/// Which units a chapter range shows, in what order, how they fold and what
/// stands above them: all core's, by `LampCommentaryReader.page` and
/// `LampCommentaryOutline`. The phone only draws them.
enum CommentaryPanelPages {
    /// The rows of `pages`, a chapter range in order.
    ///
    /// The range is folded at once, so a heading ending one chapter folds into
    /// the next chapter's first row where it is that row's parent. A row's
    /// trail is its folded headings, except on each chapter's first row,
    /// which also names the sections above it not drawn anywhere else in the
    /// list (`openingTitles`).
    ///
    /// A unit with no stored row in `bodies` (keyed by `unitID`, the phone's
    /// own id) has nothing to draw, so it takes no row; the chapter's next
    /// row then opens it.
    static func rows(
        pages: [LampCommentaryPage],
        bodies: [String: CommentaryUnit],
        abbreviations: [CommentaryAbbreviation]?
    ) -> [CommentaryPanelRow] {
        var outline = LampCommentaryOutline()
        for page in pages { outline.add(page) }

        var chapterOf: [String: Int] = [:]
        for (number, page) in pages.enumerated() {
            for unit in page.units where chapterOf[unit.id] == nil {
                chapterOf[unit.id] = number
            }
        }
        let folded = outline.rows(of: pages.flatMap(\.units)).filter { bodies[$0.unit.unitID] != nil }

        var drawn = Set(folded.compactMap { title($0.unit.title) })
        var opened = Set<Int>()
        var rows: [CommentaryPanelRow] = []
        for row in folded {
            guard let body = bodies[row.unit.unitID] else { continue }
            var trail = row.titles
            if let chapter = chapterOf[row.unit.id], opened.insert(chapter).inserted {
                trail = openingTitles(above: row, in: outline, drawn: drawn)
            }
            drawn.formUnion(trail)
            rows.append(CommentaryPanelRow(
                index: rows.count,
                unit: row.unit,
                body: body,
                abbreviations: abbreviations,
                outlineTrail: trail
            ))
        }
        return rows
    }

    /// What stands above a chapter's first row: the sections it sits in,
    /// less any title `drawn` already (a row's own, or one in an earlier
    /// trail) and the row's own trail, then its trail, outermost first.
    /// Asked only of a chapter's first row: above every row is the agent's
    /// form, for a note served alone.
    ///
    /// Interim: core 6.2b gives this rule itself as `Row.opening`, matched by
    /// unit id rather than by title and naming each ancestor once where it
    /// first applies; this goes when that lands.
    static func openingTitles(
        above row: LampCommentaryOutline.Row,
        in outline: LampCommentaryOutline,
        drawn: Set<String>
    ) -> [String] {
        let own = row.titles
        let shown = drawn.union(own)
        return outline.sections(above: row.unit).filter { !shown.contains($0) } + own
    }

    /// A title as core's outline reads one: trimmed, and none if empty.
    private static func title(_ title: String?) -> String? {
        guard let title = title?.trimmingCharacters(in: .whitespacesAndNewlines), !title.isEmpty else { return nil }
        return title
    }
}

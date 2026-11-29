//
//  CommentaryPanelPages.swift
//  Lamp Bible
//
//  The commentary panel's rows, from core's pages (P2 of core's
//  RichModulesPlan step 6; Documentation/CommentaryPanelCorePagesPlan.md).
//

import Foundation
import GRDB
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

/// What the panel reads for one series, book and chapter range: the pages
/// core gives, and the stored rows the cell draws.
struct CommentaryPanelContent {
    /// The series' volume for the book, for its abbreviations.
    let book: CommentaryBook
    /// One per chapter of the range, in order.
    let pages: [LampCommentaryPage]
    /// The stored rows of the pages' units, by `unitID`.
    let bodies: [String: CommentaryUnit]
}

extension CommentaryPanelPages {
    /// Stored rows are asked for this many ids at a time, under SQLite's
    /// limit on a statement's arguments.
    static let batch = 500

    /// The stored rows of `count` ids, by the primary key alone. The ids are
    /// unique in the table and core's page has already scoped them to the
    /// module; asked by module as well, an unanalyzed database could take
    /// the module's index and scan the whole series for each batch, 865,000
    /// instructions for a chapter of NIC against 4,800 (found by Codex).
    static func bodiesSQL(count: Int) -> String {
        let marks = Array(repeating: "?", count: max(count, 1)).joined(separator: ", ")
        return "SELECT * FROM commentary_units WHERE id IN (\(marks))"
    }

    /// The pages of `chapters` in `book`'s module, read in `db` as core reads
    /// them, and the stored row of each of their units.
    ///
    /// Each chapter is its own page, without the passages an earlier chapter
    /// starts: over a range those would list a unit twice. The stored rows
    /// are matched by `unitID`, the id as stored: core's `id` adds its
    /// module again, and the phone already names a series' units
    /// `<module>:<id>`. They are fetched here only to be drawn, until core
    /// 6.2's unit carries its stored columns; that deletes this fetch.
    ///
    /// Opens no read of its own, so it runs inside the caller's.
    static func load(
        in db: Database,
        book: CommentaryBook,
        series: String,
        chapters: ClosedRange<Int>
    ) throws -> CommentaryPanelContent {
        let module = LampCommentaryReader.Module(
            id: book.moduleId,
            name: book.seriesFull ?? series,
            abbreviation: book.seriesAbbrev
        )
        // Checked between chapters and batches: a load the reader has moved
        // on from stops holding the database's queue rather than reading the
        // rest of its range (found by Codex).
        let pages = try chapters.map { chapter in
            try Task.checkCancellation()
            return try LampCommentaryReader.page(
                in: db, module: module, bookNumber: book.bookNumber, chapterNumber: chapter,
                reference: nil, includingEarlierPassages: false
            )
        }
        let ids = Array(Set(pages.flatMap { $0.units.map(\.unitID) })).sorted()
        var bodies: [String: CommentaryUnit] = [:]
        for start in stride(from: 0, to: ids.count, by: batch) {
            try Task.checkCancellation()
            let chunk = Array(ids[start..<min(start + batch, ids.count)])
            let stored = try CommentaryUnit.fetchAll(
                db, sql: bodiesSQL(count: chunk.count), arguments: StatementArguments(chunk)
            )
            for unit in stored { bodies[unit.id] = unit }
        }
        return CommentaryPanelContent(book: book, pages: pages, bodies: bodies)
    }
}

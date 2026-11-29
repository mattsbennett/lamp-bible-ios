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
/// sits and carries its row's stored columns, and what the cell draws of
/// them, decoded with the rows.
struct CommentaryPanelRow {
    /// Its place in the panel's rows, which a tapped reference is keyed by.
    let index: Int
    let unit: LampCommentaryUnit
    /// What the cell draws of `unit`, decoded off the main thread.
    let drawn: CommentaryDrawnUnit
    let abbreviations: [CommentaryAbbreviation]?
    /// The outline titles drawn as one line above the unit, outermost first.
    var outlineTrail: [String] = []
}

extension CommentaryDrawnUnit {
    /// What the panel draws of one of core's units: its introduction,
    /// translation and commentary as stored, in that order, and its notes.
    init(_ unit: LampCommentaryUnit) {
        self.init(
            title: unit.title,
            type: CommentaryUnitType(rawValue: unit.unitType) ?? .verse,
            level: unit.level,
            sv: unit.startReference,
            ev: unit.endReference,
            suffix: unit.suffix,
            parts: Self.parts(
                introduction: unit.introductionJSON,
                translation: unit.translationJSON,
                commentary: unit.commentaryJSON
            ),
            footnotesJSON: unit.footnotesJSON
        )
    }
}

/// Which units a chapter range shows, in what order, how they fold and what
/// stands above them: all core's, by `LampCommentaryReader.page` and
/// `LampCommentaryOutline`. The phone only draws them.
enum CommentaryPanelPages {
    /// The rows of `pages`, a chapter range in order, each with what its cell
    /// draws.
    ///
    /// The range is folded at once, so a heading ending one chapter folds into
    /// the next chapter's first row where it is that row's parent. A row's
    /// trail is its folded headings, except on each chapter's first row,
    /// which also names the sections above it not drawn anywhere else in the
    /// list (`openingTitles`).
    static func rows(
        pages: [LampCommentaryPage],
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
        let folded = outline.rows(of: pages.flatMap(\.units))

        var drawn = Set(folded.compactMap { title($0.unit.title) })
        var opened = Set<Int>()
        var rows: [CommentaryPanelRow] = []
        for row in folded {
            var trail = row.titles
            if let chapter = chapterOf[row.unit.id], opened.insert(chapter).inserted {
                trail = openingTitles(above: row, in: outline, drawn: drawn)
            }
            drawn.formUnion(trail)
            rows.append(CommentaryPanelRow(
                index: rows.count,
                unit: row.unit,
                drawn: CommentaryDrawnUnit(row.unit),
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
    /// first applies; this goes when the phone takes it.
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
/// core gives, whose units carry the stored columns the cell draws.
struct CommentaryPanelContent {
    /// The series' volume for the book, for its abbreviations.
    let book: CommentaryBook
    /// One per chapter of the range, in order.
    let pages: [LampCommentaryPage]
}

extension CommentaryPanelPages {
    /// The pages of `chapters` in `book`'s module, read in `db` as core reads
    /// them: core's statements and no others.
    ///
    /// Each chapter is its own page, without the passages an earlier chapter
    /// starts: over a range those would list a unit twice.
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
        // Checked between chapters: a load the reader has moved on from
        // stops holding the database's queue rather than reading the rest of
        // its range (found by Codex).
        let pages = try chapters.map { chapter in
            try Task.checkCancellation()
            return try LampCommentaryReader.page(
                in: db, module: module, bookNumber: book.bookNumber, chapterNumber: chapter,
                reference: nil, includingEarlierPassages: false
            )
        }
        return CommentaryPanelContent(book: book, pages: pages)
    }
}

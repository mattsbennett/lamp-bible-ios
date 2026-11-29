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
    /// trail is core's: the sections the range starts inside that it is the
    /// first row under (`Row.opening`, each named once and told apart by unit
    /// id, not title), then its folded headings.
    ///
    /// Throws `CancellationError` once its task is cancelled: decoding each
    /// row's columns is the pass's cost, and a load the reader has moved on
    /// from stops rather than decode the rest of its range (found by Codex).
    static func rows(
        pages: [LampCommentaryPage],
        abbreviations: [CommentaryAbbreviation]?
    ) throws -> [CommentaryPanelRow] {
        var outline = LampCommentaryOutline()
        for page in pages { outline.add(page) }
        return try outline.rows(of: pages.flatMap(\.units)).enumerated().map { index, row in
            try Task.checkCancellation()
            return CommentaryPanelRow(
                index: index,
                unit: row.unit,
                drawn: CommentaryDrawnUnit(row.unit),
                abbreviations: abbreviations,
                outlineTrail: row.opening + row.titles
            )
        }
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

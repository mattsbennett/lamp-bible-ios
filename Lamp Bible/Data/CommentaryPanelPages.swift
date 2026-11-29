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
    /// What the panel draws of one of core's units: what its row stores, in
    /// the order a reader draws it (`storedParts`), its blocks where they
    /// draw anything and standing where their copy is stored, and its notes.
    ///
    /// A unit's blocks are set at `fontSize`, resolved as a commentary's (a
    /// bare passage is a note, a bare section names nowhere), with their
    /// markers numbered as core numbers the unit's notes, and the passages
    /// they cite gathered here, off the main thread.
    init(_ unit: LampCommentaryUnit, fontSize: Double) {
        self.init(
            title: unit.title,
            type: CommentaryUnitType(rawValue: unit.unitType) ?? .verse,
            level: unit.level,
            sv: unit.startReference,
            ev: unit.endReference,
            suffix: unit.suffix,
            parts: unit.storedParts.compactMap { part -> Part? in
                switch part {
                case .text(let column, let json):
                    return Self.parts(
                        introduction: column == .introduction ? json : nil,
                        translation: column == .translation ? json : nil,
                        commentary: column == .commentary ? json : nil
                    ).first
                case .blocks(let blocks):
                    let document = BookSectionDocument(
                        sectionID: unit.unitID,
                        blocks: blocks,
                        footnoteNumbers: unit.footnoteNumbers,
                        fontSize: fontSize,
                        moduleID: unit.moduleID,
                        containingKind: "commentary"
                    )
                    return .blocks(document, citations: CommentaryBlockCitation.citations(in: document))
                }
            },
            footnotesJSON: unit.footnotesJSON
        )
    }
}

/// Which units a chapter range shows, in what order, how they fold and what
/// stands above them: all core's, by `LampCommentaryReader.page` and
/// `LampCommentaryOutline`. The phone only draws them.
enum CommentaryPanelPages {
    /// The rows of `pages`, a chapter range in order, each with what its cell
    /// draws, its blocks set at `fontSize`.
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
        abbreviations: [CommentaryAbbreviation]?,
        fontSize: Double
    ) throws -> [CommentaryPanelRow] {
        var outline = LampCommentaryOutline()
        for page in pages { outline.add(page) }
        return try outline.rows(of: pages.flatMap(\.units)).enumerated().map { index, row in
            try Task.checkCancellation()
            return CommentaryPanelRow(
                index: index,
                unit: row.unit,
                drawn: CommentaryDrawnUnit(row.unit, fontSize: fontSize),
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

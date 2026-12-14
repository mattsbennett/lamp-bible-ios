//
//  CommentaryLinkRead.swift
//  Lamp Bible
//
//  The read a tap on a commentary link makes (P4 of core's RichModulesPlan
//  step 6.7): which database holds the module, where core's resolver says
//  the link goes there, and the unit drawn as the panel draws it.
//

import Foundation
import GRDB
import LampCore
import LampModuleKit

/// A commentary unit a link opens, ready to draw on its own.
struct CommentaryLinkedNote {
    /// Core's unit, as its chapter's page gives it.
    let unit: LampCommentaryUnit
    /// What is drawn of it, its blocks set at the size the read was asked
    /// for, with its book's pictures (`CommentaryDrawnUnit(_:fontSize:media:)`).
    let drawn: CommentaryDrawnUnit
    /// The titles above it, outermost first: the units it sits in and the
    /// heading before it (`LampCommentaryOutline.sections(above:)`).
    let trail: [String]
    /// The volume it's in, for its abbreviations and its series' name.
    let book: CommentaryBook
    /// Where the link's anchor lands among the unit's blocks: the block's
    /// index in its `.blocks` part, and a figure's child. Nil for the unit's
    /// top: the link names no anchor, or no block it draws has it.
    let anchor: LampBlockAnchor?
}

/// What a tap on a commentary link opens.
enum CommentaryLinkOpening {
    /// A unit the commentary holds.
    case note(CommentaryLinkedNote)
    /// The passage, shown as a verse link's is: no unit the link names, or
    /// the commentary isn't installed.
    case passage(reference: Int, endReference: Int?)
    /// A section of a volume's front matter, with the block its anchor
    /// names, as core's resolver found it.
    case frontMatter(CommentaryFrontMatterPlace)
    /// A front-matter section the installed volume doesn't have, in the
    /// commentary named: said to be missing, as a book's section is.
    case missingSection(in: String)
    /// Nothing: a front-matter place in a commentary not installed, or no
    /// commentary place.
    case nothing
}

enum CommentaryLinkRead {
    /// A database's volume of a module for a Bible book, the module compared
    /// by its bytes, one statement: `BundledModuleDatabase.commentaryBook(moduleID:bookNumber:in:)`
    /// or the projection supplied by CommentaryReads.
    typealias BookLookup = (_ moduleID: String, _ bookNumber: Int, _ db: Database) throws -> CommentaryBook?

    /// Where `link` opens in `db`, or nil where `db` holds no volume of its
    /// module for the link's book, so the caller asks the next database:
    /// core's resolver answers a database without the module with the
    /// link's passage, so it is asked only of the one that holds it.
    ///
    /// Opens no read of its own, so it runs inside the caller's: the
    /// bundled database's queue isn't reentrant. Throws `CancellationError`
    /// between its steps once its task is cancelled.
    static func read(
        _ link: LampApplicationLink, fontSize: Double, in db: Database, books: BookLookup,
        folders: LampBookMediaFiles.Folders? = nil
    ) throws -> CommentaryLinkOpening? {
        guard let named = place(of: link) else { return .nothing }
        let moduleID = named.moduleID
        try Task.checkCancellation()
        guard let volume = try books(moduleID, named.bookNumber, db) else { return nil }
        try Task.checkCancellation()
        // Nil for a front-matter section the volume doesn't have, and for a
        // link core refuses (a NUL in a key).
        guard let destination = try LampCommentaryReader.resolve(link, in: db) else {
            guard case .commentaryFrontMatter = link else { return .nothing }
            return .missingSection(in: volume.seriesFull ?? volume.title ?? volume.moduleId)
        }
        switch destination {
        case .frontMatter(let row, let block):
            // An anchor in a section below lands on that section.
            let landing = block?.row ?? row
            guard let sectionID = landing.sectionID else { return .nothing }
            return .frontMatter(CommentaryFrontMatterPlace(
                moduleID: volume.moduleId, bookNumber: landing.bookNumber, sectionID: sectionID, anchor: block?.anchor
            ))
        case .passage(let reference, let endReference):
            return .passage(reference: reference, endReference: endReference)
        case .unit(let row, let block):
            // An anchor in a row below lands on that row.
            let landing = block?.row ?? row
            try Task.checkCancellation()
            let book = landing.bookNumber == volume.bookNumber
                ? volume : try books(moduleID, landing.bookNumber, db) ?? volume
            guard let found = try pagedUnit(landing, of: book, in: db) else { return passage(of: link) }
            try Task.checkCancellation()
            // Its book's pictures, read with it, as the panel's rows read theirs.
            let media = try CommentaryMedia.read(in: db, module: module(of: book), bookNumber: book.bookNumber, folders: folders)
            try Task.checkCancellation()
            return .note(CommentaryLinkedNote(
                unit: found.unit,
                drawn: CommentaryDrawnUnit(found.unit, fontSize: fontSize, media: media),
                trail: LampCommentaryOutline(found.page).sections(above: found.unit),
                book: book,
                anchor: block?.anchor
            ))
        }
    }

    /// What a link opens where no database holds its module: its passage,
    /// as a commentary link always opened; front matter, nothing, as the
    /// module isn't there to say a section of it is missing.
    static func notInstalled(_ link: LampApplicationLink) -> CommentaryLinkOpening {
        passage(of: link)
    }

    private static func passage(of link: LampApplicationLink) -> CommentaryLinkOpening {
        guard case .commentaryPassage(_, let reference, let endReference, _, _, _) = link else { return .nothing }
        return .passage(reference: reference, endReference: endReference)
    }

    /// The module a commentary place is in, and the Bible book whose volume
    /// holds it; nil for any other link.
    static func place(of link: LampApplicationLink) -> (moduleID: String, bookNumber: Int)? {
        switch link {
        case .commentaryPassage(let moduleID, let reference, _, _, _, _):
            return (moduleID, reference / 1_000_000)
        case .commentaryFrontMatter(let moduleID, let book, _, _):
            return (moduleID, book)
        default:
            return nil
        }
    }

    /// The unit `row` is, and the page it was read from: core's page of the
    /// row's chapter, the unit picked by its `unitID` (the stored id, which a
    /// row's id is), never its `id`, which adds the module again.
    ///
    /// The whole chapter, not only the units at the row's verse
    /// (`LinkedRow.startReference`): the trail names the heading before the
    /// unit by its siblings' order, not by the verses they cover, so a page
    /// narrowed to the verse named an earlier heading spanning it in place
    /// of a later one that doesn't (found by Codex). A row filed under no
    /// whole chapter has none (`chapterNumber` nil), and core's page with no
    /// chapter is the book's units filed so, with their missing parents
    /// (core 5a20973): the row is always on the page its chapter names.
    /// The module core reads `book`'s volume as.
    private static func module(of book: CommentaryBook) -> LampCommentaryReader.Module {
        LampCommentaryReader.Module(id: book.moduleId, name: book.seriesFull ?? book.moduleId, abbreviation: book.seriesAbbrev)
    }

    private static func pagedUnit(
        _ row: LampCommentaryReader.LinkedRow, of book: CommentaryBook, in db: Database
    ) throws -> (unit: LampCommentaryUnit, page: LampCommentaryPage)? {
        let page = try LampCommentaryReader.page(
            in: db, module: module(of: book), bookNumber: row.bookNumber, chapterNumber: row.chapterNumber,
            reference: nil, includingEarlierPassages: false
        )
        let wanted = LampExactID(row.id)
        guard let unit = page.units.first(where: { LampExactID($0.unitID) == wanted }) else { return nil }
        return (unit, page)
    }
}

/// Opens a commentary link a view was tapped on: reads where it goes off the
/// main actor, over both databases, and hands the answer back here. A later
/// tap, or `cancel()`, supersedes a read still running, which then hands
/// nothing back.
@MainActor
final class CommentaryLinkOpener {
    private var request = 0
    private(set) var task: Task<Void, Never>?

    /// Reads where `link` opens and gives it to `present`, unless asked
    /// again first. A read that fails gives nothing.
    func open(
        _ link: LampApplicationLink,
        fontSize: Double,
        present: @escaping @MainActor (CommentaryLinkOpening) -> Void
    ) {
        request += 1
        let request = request
        task?.cancel()
        task = Task { [weak self] in
            guard !Task.isCancelled else { return }
            guard let opening = try? await Self.read(link, fontSize: fontSize),
                  let self, !Task.isCancelled, request == self.request else { return }
            self.task = nil
            present(opening)
        }
    }

    func cancel() {
        request += 1
        task?.cancel()
        task = nil
    }

    /// Where `link` opens: in the bundled database if it holds the module,
    /// as the panel reads its series, else in the user's, each in one read
    /// of its own; its passage where neither does. Off the main actor.
    ///
    /// A section the bundle's volume lacks is asked of the user's too: the
    /// bundle holds no front matter, so a module installed under a bundled
    /// module's id has its sections only there (as
    /// `CommentaryFrontMatterPages.preferring`).
    /// Throws only `CancellationError`: a database that can't be read is
    /// taken as not holding the module.
    @concurrent nonisolated static func read(
        _ link: LampApplicationLink,
        fontSize: Double,
        bundled: BundledModuleDatabase = .shared,
        user: ModuleDatabase = .shared
    ) async throws -> CommentaryLinkOpening {
        let fromBundle = bundled.isReady ? try opening(
            of: link, fontSize: fontSize, reading: bundled.read, books: BundledModuleDatabase.commentaryBook(moduleID:bookNumber:in:)
        ) : nil
        try Task.checkCancellation()
        let found = try preferring(fromBundle) {
            do {
                return try CommentaryReadRetry.once("commentary link") {
                    try user.commentaries.opening(link, fontSize: fontSize)
                }
            }
            catch is CancellationError { throw CancellationError() }
            catch { return nil }
        }
        try Task.checkCancellation()
        return found ?? CommentaryLinkRead.notInstalled(link)
    }

    /// The bundle's opening where it holds the module and opens something
    /// there, else the user's; the bundle's missing section where the user's
    /// database doesn't hold the module either. Nil where neither does.
    nonisolated static func preferring(
        _ bundled: CommentaryLinkOpening?, else user: () throws -> CommentaryLinkOpening?
    ) rethrows -> CommentaryLinkOpening? {
        if let bundled {
            guard case .missingSection = bundled else { return bundled }
        }
        return try user() ?? bundled
    }

    private nonisolated static func opening(
        of link: LampApplicationLink,
        fontSize: Double,
        reading: ((Database) throws -> CommentaryLinkOpening?) throws -> CommentaryLinkOpening?,
        books: @escaping CommentaryLinkRead.BookLookup
    ) throws -> CommentaryLinkOpening? {
        do {
            return try CommentaryReadRetry.once("bundled commentary link") {
                try reading { db in try CommentaryLinkRead.read(link, fontSize: fontSize, in: db, books: books) }
            }
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            return nil
        }
    }
}

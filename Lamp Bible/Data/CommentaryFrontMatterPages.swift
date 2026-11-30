//
//  CommentaryFrontMatterPages.swift
//  Lamp Bible
//
//  A 2.3 commentary's front matter, read as core reads it (P3 of core's
//  RichModulesPlan step 6; Documentation/CommentaryFrontMatterPlan.md).
//

import Foundation
import GRDB
import LampCore
import LampModuleKit

/// A front-matter section as a link and a search hit name it: its module,
/// its book and the id its author gave it, never its row's id, which a
/// series install renames for the module.
///
/// Two places are one where their ids are the same bytes (`LampExactID`), as
/// core's `LinkedRow`: two sections whose ids differ only in their Unicode
/// form are two places.
struct CommentaryFrontMatterPlace: Hashable, Identifiable, Sendable {
    let moduleID: String
    let bookNumber: Int
    /// nil: the book's front matter from its top.
    let sectionID: String?
    /// The block to land on, as core's `resolve` found it.
    var anchor: LampBlockAnchor? = nil

    var id: Self { self }

    static func == (lhs: Self, rhs: Self) -> Bool {
        LampExactID(lhs.moduleID) == LampExactID(rhs.moduleID)
            && lhs.bookNumber == rhs.bookNumber
            && LampExactID.same(lhs.sectionID, rhs.sectionID)
            && lhs.anchor == rhs.anchor
    }

    func hash(into hasher: inout Hasher) {
        hasher.combine(LampExactID(moduleID))
        hasher.combine(bookNumber)
        hasher.combine(sectionID.map(LampExactID.init))
        hasher.combine(anchor)
    }
}

/// One book's front-matter sections, without their blocks, in core's order:
/// what a page lists above and below its section, and steps through.
///
/// Sections are found by their ids' bytes, as core and SQLite compare them.
struct CommentaryFrontMatterContents: Sendable {
    let moduleID: String
    let bookNumber: Int
    let seriesName: String
    let volumeTitle: String?
    let sections: [LampCommentaryFrontMatterSection]
    /// Each section's place in `sections`, by its id's bytes; the first of
    /// an id given twice.
    private let indexByID: [LampExactID: Int]

    init(
        moduleID: String, bookNumber: Int, seriesName: String, volumeTitle: String?,
        sections: [LampCommentaryFrontMatterSection]
    ) {
        self.moduleID = moduleID
        self.bookNumber = bookNumber
        self.seriesName = seriesName
        self.volumeTitle = volumeTitle
        self.sections = sections
        var indexByID: [LampExactID: Int] = [:]
        for (index, section) in sections.enumerated() where indexByID[LampExactID(section.sectionID)] == nil {
            indexByID[LampExactID(section.sectionID)] = index
        }
        self.indexByID = indexByID
    }

    /// The sections at the top: under none, or under one the module lacks.
    var topSections: [LampCommentaryFrontMatterSection] {
        sections.filter { $0.parentSectionID == nil }
    }

    /// What the panel's entry reads: nil with no sections, the only
    /// top-level section's title, or "Front Matter" where there are several.
    var entryTitle: String? {
        guard !sections.isEmpty else { return nil }
        let tops = topSections
        return tops.count == 1 ? tops[0].title : "Front Matter"
    }

    /// The only top-level section's id, which the entry opens; nil where
    /// there are none or several, which open as a list.
    var top: String? {
        let tops = topSections
        return tops.count == 1 ? tops[0].sectionID : nil
    }

    func section(_ sectionID: String) -> LampCommentaryFrontMatterSection? {
        indexByID[LampExactID(sectionID)].map { sections[$0] }
    }

    /// The sections `sectionID` sits under, outermost first. A parent chain
    /// that comes back on itself ends where it would.
    func ancestors(of sectionID: String) -> [LampCommentaryFrontMatterSection] {
        var chain: [LampCommentaryFrontMatterSection] = []
        var seen: Set<LampExactID> = [LampExactID(sectionID)]
        var parent = section(sectionID)?.parentSectionID
        while let id = parent, seen.insert(LampExactID(id)).inserted, let found = section(id) {
            chain.append(found)
            parent = found.parentSectionID
        }
        return chain.reversed()
    }

    /// The titles of the sections above `sectionID`, outermost first.
    func trail(above sectionID: String) -> [String] {
        ancestors(of: sectionID).map(\.title)
    }

    /// Every section under `sectionID`, nested ones too, in core's order;
    /// with nil, all of them.
    func below(_ sectionID: String?) -> [LampCommentaryFrontMatterSection] {
        guard let sectionID else { return sections }
        let parent = LampExactID(sectionID)
        return sections.filter { section in
            ancestors(of: section.sectionID).contains { LampExactID($0.sectionID) == parent }
        }
    }

    /// The sections before and after `sectionID` in core's order.
    func neighbours(
        of sectionID: String
    ) -> (previous: LampCommentaryFrontMatterSection?, next: LampCommentaryFrontMatterSection?) {
        guard let index = indexByID[LampExactID(sectionID)] else { return (nil, nil) }
        return (
            index > sections.startIndex ? sections[index - 1] : nil,
            index + 1 < sections.endIndex ? sections[index + 1] : nil
        )
    }

    /// Where `section` opens.
    func place(of section: LampCommentaryFrontMatterSection) -> CommentaryFrontMatterPlace {
        CommentaryFrontMatterPlace(moduleID: moduleID, bookNumber: bookNumber, sectionID: section.sectionID)
    }
}

/// One front-matter section made ready to draw, off the main thread.
struct CommentaryFrontMatterPage: Sendable {
    let contents: CommentaryFrontMatterContents
    let section: LampCommentaryFrontMatterSection
    /// Its blocks, set as a commentary's: a bare passage is a note, a bare
    /// section names nowhere.
    let document: BookSectionDocument
    /// Every passage its blocks open as a preview, in drawn order.
    let citations: [CommentaryBlockCitation]
    /// The pictures its book's blocks name, and where they are kept, read
    /// with the page: `BookContentBlockView` redraws on its document, not
    /// on these.
    let media: CommentaryMedia

    var mediaByID: [String: MediaReference] { media.byID }
}

/// What a place opens.
enum CommentaryFrontMatterLoad: Sendable {
    case page(CommentaryFrontMatterPage)
    /// The book's front matter from its top, where it has several
    /// top-level sections: a list of them all.
    case top(CommentaryFrontMatterContents)
    /// No such section: the book's contents, or nil where the module is in
    /// neither database.
    case missing(CommentaryFrontMatterContents?)

    var isMissing: Bool {
        if case .missing = self { return true }
        return false
    }
}

/// A place read at a size: a page's text is set at its size in the read.
struct CommentaryFrontMatterRequest: Equatable, Sendable {
    let place: CommentaryFrontMatterPlace
    let fontSize: Double
}

/// A commentary's front matter, all core's: its sections in order by
/// `LampCommentaryReader.frontMatterSections`, and a section's blocks by
/// `frontMatterSection`. The phone only draws them.
enum CommentaryFrontMatterPages {
    /// The module core reads, built as the panel's pages build it.
    static func module(for book: CommentaryBook, series: String? = nil) -> LampCommentaryReader.Module {
        LampCommentaryReader.Module(
            id: book.moduleId,
            name: book.seriesFull ?? series ?? book.moduleId,
            abbreviation: book.seriesAbbrev
        )
    }

    /// The book's sections in `book`'s module, in core's order. Opens no
    /// read of its own, so it runs inside the caller's.
    static func contents(in db: Database, book: CommentaryBook, series: String? = nil) throws -> CommentaryFrontMatterContents {
        let module = module(for: book, series: series)
        return CommentaryFrontMatterContents(
            moduleID: book.moduleId,
            bookNumber: book.bookNumber,
            seriesName: module.name,
            volumeTitle: book.title,
            sections: try LampCommentaryReader.frontMatterSections(in: db, module: module, bookNumber: book.bookNumber)
        )
    }

    /// The section its author named `sectionID`, with its blocks set at
    /// `fontSize`; nil where the book has none of that id.
    static func page(in db: Database, book: CommentaryBook, sectionID: String, fontSize: Double) throws -> CommentaryFrontMatterPage? {
        let contents = try contents(in: db, book: book)
        try Task.checkCancellation()
        return try page(in: db, book: book, contents: contents, sectionID: sectionID, fontSize: fontSize)
    }

    private static func page(
        in db: Database, book: CommentaryBook, contents: CommentaryFrontMatterContents, sectionID: String, fontSize: Double
    ) throws -> CommentaryFrontMatterPage? {
        guard let found = try LampCommentaryReader.frontMatterSection(
            in: db, module: module(for: book), bookNumber: book.bookNumber, sectionID: sectionID
        ) else { return nil }
        try Task.checkCancellation()
        let media = try CommentaryMedia.read(in: db, module: module(for: book), bookNumber: book.bookNumber)
        try Task.checkCancellation()
        let document = BookSectionDocument(
            sectionID: found.section.id,
            blocks: found.blocks,
            footnoteNumbers: [:],
            fontSize: fontSize,
            moduleID: book.moduleId,
            containingKind: "commentary"
        )
        return CommentaryFrontMatterPage(
            contents: contents,
            section: found.section,
            document: document,
            citations: CommentaryBlockCitation.citations(in: document),
            media: media
        )
    }

    /// What `place` opens in `book`'s module: its section's page; with no
    /// section, the only top-level section's page, or the list where there
    /// are several; `.missing` with the book's contents where there is no
    /// such section. Opens no read of its own.
    ///
    /// Throws `CancellationError` once its task is cancelled.
    static func load(
        in db: Database, book: CommentaryBook, place: CommentaryFrontMatterPlace, fontSize: Double
    ) throws -> CommentaryFrontMatterLoad {
        try Task.checkCancellation()
        let contents = try contents(in: db, book: book)
        try Task.checkCancellation()
        guard let sectionID = place.sectionID ?? contents.top else {
            return contents.sections.isEmpty ? .missing(contents) : .top(contents)
        }
        guard let page = try page(in: db, book: book, contents: contents, sectionID: sectionID, fontSize: fontSize) else {
            return .missing(contents)
        }
        return .page(page)
    }

    /// What `request` opens, bundled commentaries first (`preferring`); nil
    /// only when cancelled, which is never taken for "not in the bundle". It reads
    /// off the main actor, as the panel's rows are read
    /// (`ToolPanelView.readCommentaryRows`); await it from the view's task,
    /// as a child, so cancelling that task cancels the read.
    @concurrent nonisolated static func read(
        _ request: CommentaryFrontMatterRequest,
        bundled: BundledModuleDatabase,
        user: ModuleDatabase
    ) async -> CommentaryFrontMatterLoad? {
        let fromBundle = try? bundled.commentaryFrontMatter(request.place, fontSize: request.fontSize)
        if Task.isCancelled { return nil }
        let load = preferring(fromBundle) { try? user.commentaryFrontMatter(request.place, fontSize: request.fontSize) }
        if Task.isCancelled { return nil }
        return load ?? .missing(nil)
    }

    /// The bundle's load where it opens something, else the user's: the
    /// bundle holds no front matter, so a module installed under a bundled
    /// module's id would otherwise open as missing (found by Codex). The
    /// bundle's `.missing` stands where the user's database has no volume.
    static func preferring(
        _ bundled: CommentaryFrontMatterLoad?, else user: () -> CommentaryFrontMatterLoad?
    ) -> CommentaryFrontMatterLoad? {
        if let bundled, !bundled.isMissing { return bundled }
        return user() ?? bundled
    }
}

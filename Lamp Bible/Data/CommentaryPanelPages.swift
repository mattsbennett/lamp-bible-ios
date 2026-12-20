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
import LampModuleKit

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
    /// The stored ids (`unitID`) of the title-only units folded into this
    /// row's trail, outermost first: a link to one lands on this row
    /// (`CommentaryPanelPages.rowIndex(holding:in:)`).
    var foldedUnitIDs: [String] = []
}

extension CommentaryDrawnUnit {
    /// What the panel draws of one of core's units: what its row stores, in
    /// the order a reader draws it (`storedParts`), its blocks where they
    /// draw anything and standing where their copy is stored, and its notes.
    ///
    /// A unit's blocks are set at `fontSize`, resolved as a commentary's (a
    /// bare passage is a note, a bare section names nowhere), with their
    /// markers numbered as core numbers the unit's notes, and the passages
    /// they cite gathered here, off the main thread. Its pictures are
    /// `media`'s, read with it.
    init(_ unit: LampCommentaryUnit, fontSize: Double, media: CommentaryMedia = .none) {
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
            footnotesJSON: unit.footnotesJSON,
            media: media
        )
    }
}

/// Which units a chapter range shows, in what order, how they fold and what
/// stands above them: all core's, by `LampCommentaryReader.page` and
/// `LampCommentaryOutline`. The phone only draws them.
enum CommentaryPanelPages {
    /// The rows of `pages`, a chapter range in order, each with what its cell
    /// draws, its blocks set at `fontSize` and their pictures `media`'s.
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
        fontSize: Double,
        media: CommentaryMedia = .none
    ) throws -> [CommentaryPanelRow] {
        try rows(volumes: [(pages, abbreviations, media)], fontSize: fontSize)
    }

    /// The rows of several volumes' pages, in order, each unit drawn with
    /// its own volume's abbreviations and pictures: the English chapters a
    /// reader's chapter covers can cross into another book (the
    /// Septuagint's Ezra 13 is the English Nehemiah 3 and 4).
    ///
    /// A unit read twice, as a page read with the passages earlier chapters
    /// start reads one the page before it holds, is drawn once, where it is
    /// first read; ids are compared by their bytes (`LampExactID`), as core
    /// compares them. Rows are made once over the joined list, so a section
    /// is named once over the whole run (core-97).
    private static func rows(
        volumes: [(pages: [LampCommentaryPage], abbreviations: [CommentaryAbbreviation]?, media: CommentaryMedia)],
        fontSize: Double
    ) throws -> [CommentaryPanelRow] {
        var outline = LampCommentaryOutline()
        var units: [LampCommentaryUnit] = []
        var volumeOf: [LampExactID: Int] = [:]
        for (index, volume) in volumes.enumerated() {
            for page in volume.pages {
                outline.add(page)
                for unit in page.units where volumeOf[LampExactID(unit.id)] == nil {
                    volumeOf[LampExactID(unit.id)] = index
                    units.append(unit)
                }
            }
        }
        return try outline.rows(of: units).enumerated().map { index, row in
            try Task.checkCancellation()
            let volume = volumes[volumeOf[LampExactID(row.unit.id)] ?? 0]
            return CommentaryPanelRow(
                index: index,
                unit: row.unit,
                drawn: CommentaryDrawnUnit(row.unit, fontSize: fontSize, media: volume.media),
                abbreviations: volume.abbreviations,
                outlineTrail: row.opening + row.titles,
                foldedUnitIDs: row.trail.map(\.unitID)
            )
        }
    }
}

extension CommentaryPanelPages {
    /// The rows of `content`: its pages, with its volume's abbreviations and
    /// the pictures read with them.
    static func rows(_ content: CommentaryPanelContent, fontSize: Double) throws -> [CommentaryPanelRow] {
        try rows([content], fontSize: fontSize)
    }

    /// The rows of several volumes' contents, in order: one per book the
    /// panel's chapters are in (`rows(volumes:fontSize:)`).
    static func rows(_ contents: [CommentaryPanelContent], fontSize: Double) throws -> [CommentaryPanelRow] {
        try rows(volumes: contents.map { ($0.pages, $0.book.abbreviations, $0.media) }, fontSize: fontSize)
    }
}

/// What the panel reads for one series, book and pages: the pages
/// core gives, whose units carry the stored columns the cell draws.
struct CommentaryPanelContent {
    /// The series' volume for the book, for its abbreviations.
    let book: CommentaryBook
    /// One per page asked for, in order.
    let pages: [LampCommentaryPage]
    /// The pictures the book's blocks name, read once for the range.
    var media: CommentaryMedia = .none
}

/// Which pages the commentary panel shows: a run of numbered chapters of a
/// book (the reader's chapter, or a plan reading's run), the page of the
/// units filed under no chapter, which only a note's arrow opens, or the
/// English chapters a reader numbered otherwise covers.
enum CommentaryPanelChapters: Equatable, Hashable, Sendable {
    case numbered(ClosedRange<Int>)
    /// Core's page with no chapter (`page(chapterNumber: nil)`).
    case unfiled
    /// The English chapters a reader's chapters cover, where they aren't
    /// its own numbers (core's `LampVersification.englishChapters`,
    /// `CommentaryReaderNumbering`): the Septuagint's Psalm 50 is the
    /// English [51], the original's Malachi 3 is [3, 4], the Septuagint's
    /// Ezra 13 is Nehemiah [3, 4]. In order, each its own page, read with
    /// the passages earlier chapters start, as covered chapters need not
    /// run on (core-97); none for a chapter no English chapter holds.
    case covering([CommentaryChapter])

    /// The one page a unit filed under `chapter` is on: that chapter's, or
    /// the unfiled page for none.
    init(filedUnder chapter: Int?) {
        if let chapter {
            self = .numbered(chapter...chapter)
        } else {
            self = .unfiled
        }
    }

    /// The chapter numbers core's page is asked for in `book`, in order:
    /// nil is the page of no chapter. A numbered run and the unfiled page
    /// are of the one book asked for.
    func pageNumbers(in book: Int) -> [Int?] {
        switch self {
        case .numbered(let chapters): return chapters.map { $0 }
        case .unfiled: return [nil]
        case .covering(let chapters): return chapters.filter { $0.book == book }.map(\.chapter)
        }
    }

    /// Whether each page is read with the passages an earlier chapter
    /// starts and runs into it: the covered English chapters, which need
    /// not run on, so a note filed under the chapter between two of them
    /// is on the later one (Russian Romans 14 covers English 14 and 16; a
    /// note filed under 15 running into 16 would be on neither). A run of
    /// the reader's own chapters is read as it always was, without them.
    var includesEarlierPassages: Bool {
        if case .covering = self { return true }
        return false
    }

    /// The books the pages are in, in order, each once: the one book asked
    /// for, or the covered chapters' books.
    func books(asking book: Int) -> [Int] {
        guard case .covering(let chapters) = self else { return [book] }
        var books: [Int] = []
        for chapter in chapters where !books.contains(chapter.book) { books.append(chapter.book) }
        return books
    }
}

extension CommentaryPanelPages {
    /// The pages of `chapters` in `book`'s module, read in `db` as core reads
    /// them, core's statements and no others, and the book's pictures once
    /// for the range (`CommentaryMedia.read`).
    ///
    /// Each chapter is its own page. A run of the reader's own chapters is
    /// read without the passages an earlier chapter starts, as it always
    /// was; covered English chapters with them, the rows drawing a unit read
    /// twice once (`CommentaryPanelChapters.includesEarlierPassages`). Of
    /// covered chapters, only those in `book`. The unfiled page is core's
    /// page of no chapter.
    ///
    /// Opens no read of its own, so it runs inside the caller's.
    static func load(
        in db: Database,
        book: CommentaryBook,
        series: String,
        chapters: CommentaryPanelChapters,
        folders: LampBookMediaFiles.Folders? = nil
    ) throws -> CommentaryPanelContent {
        let module = LampCommentaryReader.Module(
            id: book.moduleId,
            name: book.seriesFull ?? series,
            abbreviation: book.seriesAbbrev
        )
        // Checked between chapters: a load the reader has moved on from
        // stops holding the database's queue rather than reading the rest of
        // its range (found by Codex).
        let pages = try chapters.pageNumbers(in: book.bookNumber).map { chapter in
            try Task.checkCancellation()
            return try LampCommentaryReader.page(
                in: db, module: module, bookNumber: book.bookNumber, chapterNumber: chapter,
                reference: nil, includingEarlierPassages: chapters.includesEarlierPassages
            )
        }
        try Task.checkCancellation()
        return CommentaryPanelContent(
            book: book, pages: pages, media: try CommentaryMedia.read(in: db, module: module, bookNumber: book.bookNumber, folders: folders)
        )
    }

    /// Read each book in chapter order, preferring the chosen volume when
    /// it covers the book. Without a lock, bundled series take precedence.
    /// An empty chapter mapping shows an empty page. A cancelled or failed
    /// read returns nil so the panel never reports a missing book for it.
    nonisolated static func read(
        _ request: CommentaryPanelRequest,
        bundled: BundledModuleDatabase,
        user: ModuleDatabase
    ) -> (coverage: Bool, rows: [CommentaryPanelRow])? {
        if case .covering(let chapters) = request.chapters, chapters.isEmpty { return (true, []) }
        let reads = user.commentaries
        var contents: [CommentaryPanelContent] = []
        for book in request.chapters.books(asking: request.book) {
            let fromBundle = try? bundled.commentaryPanelPages(
                seriesFull: request.series, bookNumber: book, chapters: request.chapters, moduleID: request.moduleID
            )
            if Task.isCancelled { return nil }
            let content: CommentaryPanelContent?
            do {
                if let fromBundle, request.moduleID == nil || request.moduleID == LampExactID(fromBundle.book.moduleId) {
                    content = fromBundle
                } else {
                    // A bundled series match must yield to the chosen installed volume.
                    content = try reads.commentaryPanelPages(
                        seriesFull: request.series, bookNumber: book, chapters: request.chapters, moduleID: request.moduleID
                    ) ?? fromBundle
                }
            } catch { return nil }
            if Task.isCancelled { return nil }
            if let content { contents.append(content) }
        }
        guard !contents.isEmpty else { return (false, []) }
        // Throws only when cancelled.
        guard let rows = try? rows(contents, fontSize: request.fontSize) else { return nil }
        return (true, rows)
    }

    /// The pages of a run of numbered chapters (`load(in:book:series:chapters:)`).
    static func load(
        in db: Database,
        book: CommentaryBook,
        series: String,
        chapters: ClosedRange<Int>
    ) throws -> CommentaryPanelContent {
        try load(in: db, book: book, series: series, chapters: .numbered(chapters))
    }
}

/// The pictures a commentary's blocks name for one book, by media id, and
/// the folders they are found in here. Read with the page or rows that draw
/// them, in the same read, off the main thread: `BookContentBlockView`
/// redraws on its document, not on its media, so pictures that arrived
/// later would never be drawn.
struct CommentaryMedia: Sendable {
    let byID: [String: MediaReference]
    /// Where the commentary's pictures are kept here, as core builds them
    /// (`ModuleMediaStorage.commentaryFolders`): never the module cache a
    /// book of the same id uses. Nil where nothing was read.
    let folders: LampBookMediaFiles.Folders?

    /// Nothing read: every picture drawn as one not here.
    static let none = CommentaryMedia(byID: [:], folders: nil)

    /// How `ModuleMediaView` finds these pictures.
    var lookup: ModuleMediaLookup { .commentary(folders) }

    /// The media `module` lists for `bookNumber`, by core
    /// (`LampCommentaryReader.media`), and the folders they are kept in,
    /// told apart from the other commentaries in `db` as sync tells them
    /// apart. Core's statements for the list, then one for the
    /// commentaries, only where it names any. Opens no read of its own.
    static func read(
        in db: Database, module: LampCommentaryReader.Module, bookNumber: Int,
        folders: LampBookMediaFiles.Folders? = nil
    ) throws -> CommentaryMedia {
        let media = try LampCommentaryReader.media(in: db, module: module, bookNumber: bookNumber)
        guard !media.isEmpty else { return CommentaryMedia(byID: [:], folders: nil) }
        // As the install-time fetch reads them (`commentaryMediaItems`); a
        // database without the table, the bundle's say, has none to clash.
        let locations = folders ?? ModuleMediaStorage.shared.commentaryFolders(for: module.id, among: (try? String.fetchAll(
            db, sql: "SELECT id FROM modules WHERE type = ?", arguments: [ModuleType.commentary.rawValue]
        )) ?? [])
        return CommentaryMedia(
            byID: Dictionary(
                media.compactMap(MediaReference.init).map { ($0.id, $0) },
                uniquingKeysWith: { first, _ in first }
            ),
            folders: locations
        )
    }
}

extension MediaReference {
    /// One of core's media entries as the book views draw it; nil for a kind
    /// the views don't draw, as a book's entry of that kind doesn't decode.
    init?(_ media: LampBookMedia) {
        guard let type = MediaType(rawValue: media.type) else { return nil }
        self.init(
            id: media.id,
            type: type,
            filename: media.filename,
            mimeType: media.mimeType,
            size: media.size,
            width: media.width,
            height: media.height,
            duration: media.duration,
            waveform: media.waveform.isEmpty ? nil : media.waveform.map(Float.init),
            transcription: media.transcription,
            alt: media.alt,
            created: media.created
        )
    }
}

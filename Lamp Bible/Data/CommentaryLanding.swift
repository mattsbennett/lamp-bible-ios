//
//  CommentaryLanding.swift
//  Lamp Bible
//
//  The note sheet's arrow (P4 item 6, Documentation/CommentaryLinksPlan.md):
//  the reader at the note's passage, and the commentary panel on that
//  commentary, scrolled to the row that draws the note.
//

import Combine
import Foundation
import os
import LampCore
import LampModuleKit

/// A commentary's chapter of a book, in the commentary's (English)
/// numbering.
struct CommentaryChapter: Equatable, Hashable, Sendable {
    let book: Int
    let chapter: Int
}

/// Where the reader stands, as the commentary panel follows it: its book
/// and its chapter, or a plan reading's run of chapters, in the reader's own
/// numbering; and the commentary chapters the panel shows beside it.
struct CommentaryReaderPlace: Equatable, Hashable, Sendable {
    let book: Int
    let chapters: ClosedRange<Int>
    /// The commentary chapters the panel shows for this place, which a
    /// landing on a note in one of them is at home in: the English chapters
    /// the reader's chapters cover (`CommentaryReaderNumbering.place`, core's
    /// `LampVersification.englishChapters(covering:of:in:)`: Hebrew
    /// Malachi 3 shows 3 and 4), or by default the reader's own book and
    /// chapter numbers.
    let shown: [CommentaryChapter]

    /// The reader's own book and chapter numbers, as commentary chapters.
    var ownChapters: [CommentaryChapter] {
        chapters.map { CommentaryChapter(book: book, chapter: $0) }
    }

    /// The pages the panel reads beside this place: the reader's own run of
    /// chapters, read as it always was, where the chapters shown are its own
    /// numbers; else the English chapters shown.
    var panelChapters: (book: Int, chapters: CommentaryPanelChapters) {
        shown == ownChapters
            ? (book, .numbered(chapters))
            : (shown.first?.book ?? book, .covering(shown))
    }

    init(book: Int, chapters: ClosedRange<Int>, shown: [CommentaryChapter]? = nil) {
        self.book = book
        self.chapters = chapters
        self.shown = shown ?? chapters.map { CommentaryChapter(book: book, chapter: $0) }
    }

    /// Whether `verse`, a verse id in the reader's numbering, is in it.
    func holds(_ verse: Int) -> Bool {
        verse / 1_000_000 == book && chapters.contains((verse / 1_000) % 1_000)
    }

    /// Whether the panel shows the commentary's `chapter` of `book` here;
    /// never a unit filed under no chapter.
    func shows(book: Int, chapter: Int?) -> Bool {
        guard let chapter else { return false }
        return shown.contains(CommentaryChapter(book: book, chapter: chapter))
    }
}

/// How the reader beside the commentary panel numbers its verses: its
/// translation's `LampVersification`. Read off main once for the
/// translation (`read`); the panel maps by it in memory (core-97).
///
/// A commentary is keyed to the English scheme, so the panel shows the
/// English chapters the reader's chapters cover (`place`), and its verse
/// sync crosses between the two numberings (`verseMapping`).
struct CommentaryReaderNumbering: Sendable {
    /// The translation it was read for, as asked.
    let translationID: String
    let versification: LampVersification
    /// The translations' generation it was read in (`forgetAll` moves it
    /// on); one read before a change is stale (`isCurrent`).
    var generation: Int = 0

    /// Each installed translation's numbering read since translations last
    /// changed, by the ID it was asked by: a panel made anew (a switch of
    /// tool, another reader) has its reader's on its first frame, rather
    /// than waiting a read with no rows and no landing taken.
    private struct Known {
        var byID: [String: CommentaryReaderNumbering] = [:]
        /// Bumped by `forgetAll`, so a read begun before is not kept.
        var generation = 0
    }
    private static let known = OSAllocatedUnfairLock(initialState: Known())

    /// Whether it was read since translations last changed: a read begun
    /// before a translation was installed or replaced under its ID is stale.
    nonisolated var isCurrent: Bool {
        Self.known.withLock { $0.generation } == generation
    }

    /// The numbering read for `translationID` since translations last
    /// changed, if any.
    nonisolated static func known(_ translationID: String) -> CommentaryReaderNumbering? {
        known.withLock { $0.byID[translationID] }
    }

    /// Forgets every numbering read, when a translation is installed,
    /// replaced or removed (`TranslationDatabase.forgetCoverage`): one
    /// installed after its reader's setting arrived, or under the ID of
    /// another, is read again (found by Codex).
    nonisolated static func forgetAll() {
        known.withLock {
            $0.byID.removeAll()
            $0.generation &+= 1
        }
    }

    /// The translation's numbering, read from its database; the English
    /// scheme where it isn't installed, as `versification(of:)` gives.
    /// Kept for `known` where the translation is installed; one not yet
    /// installed is read again.
    nonisolated static func read(
        translationID: String, database: TranslationDatabase = .shared
    ) -> CommentaryReaderNumbering {
        let generation = known.withLock { $0.generation }
        let id = database.held(translationID)
        guard let translation = try? database.getTranslation(id: id) else {
            return CommentaryReaderNumbering(translationID: translationID, versification: .standard(.english), generation: generation)
        }
        let numbering = CommentaryReaderNumbering(
            translationID: translationID, versification: database.versification(of: translation), generation: generation
        )
        known.withLock {
            if $0.generation == generation { $0.byID[translationID] = numbering }
        }
        return numbering
    }

    /// The reader's place at `chapters` of `book`, in its own numbering,
    /// with the English chapters the panel shows beside it: each chapter's
    /// `englishChapters`, joined in order, each once. A chapter the
    /// numbering lacks keeps its own number, as the panel always read it:
    /// there is nothing to map it by. One no English chapter holds (the
    /// Septuagint's Psalm 151) shows none.
    func place(book: Int, chapters: ClosedRange<Int>) -> CommentaryReaderPlace {
        var shown: [CommentaryChapter] = []
        for chapter in chapters {
            let covered: [CommentaryChapter]
            if versification.lastVerse(ofChapterOf: book * 1_000_000 + chapter * 1_000) == nil {
                covered = [CommentaryChapter(book: book, chapter: chapter)]
            } else {
                covered = LampVersification.englishChapters(covering: chapter, of: book, in: versification)
                    .map { CommentaryChapter(book: $0.book, chapter: $0.chapter) }
            }
            for chapter in covered where !shown.contains(chapter) { shown.append(chapter) }
        }
        return CommentaryReaderPlace(book: book, chapters: chapters, shown: shown)
    }

    /// How the panel's verse sync crosses between the reader's numbering
    /// and the commentary's at `chapters` of `book`; nil where every verse
    /// there is its own English counterpart both ways, so the list syncs by
    /// verse ids as it always has. Both ways: the Septuagint's Genesis 35
    /// lacks 35:21, and an English note on it would move the reader to 35:20
    /// by raw ids (found by Codex).
    func verseMapping(book: Int, chapters: ClosedRange<Int>) -> ReaderVerseMapping? {
        let english = LampVersification.standard(.english)
        let mapping = ReaderVerseMapping(reader: versification)
        for chapter in chapters {
            let head = book * 1_000_000 + chapter * 1_000
            for verse in versification.verses(from: head, through: head + 999)
            where versification.counterparts(of: verse, in: english) != [verse] {
                return mapping
            }
            for verse in english.verses(from: head, through: head + 999)
            where english.counterparts(of: verse, in: versification) != [verse] {
                return mapping
            }
        }
        return nil
    }
}

/// The verse sync between a reader in its own numbering and the commentary
/// panel's rows in the English scheme, by core's verse map (core-97).
struct ReaderVerseMapping: Sendable {
    /// The reader's numbering.
    let reader: LampVersification

    /// The English verses the reader's `verse` is: every one of its
    /// counterparts, as a title can be two; none where English has none.
    func rowVerses(forReader verse: Int) -> [Int] {
        reader.counterparts(of: verse, in: .standard(.english))
    }

    /// The reader's verse a row covering English `start` through `end` (or
    /// `start` alone) takes the reader to
    /// (`readerVerse(forEnglish:through:in:loaded:)`). A row on a chapter's
    /// head, a verse 0 the English scheme doesn't title, as an introduction
    /// is filed, stands for the chapter's first verse.
    func readerVerse(forRow start: Int, through end: Int? = nil, loaded: (Int) -> Bool) -> Int? {
        let english = LampVersification.standard(.english)
        if start % 1_000 == 0, !english.has(start), end.map({ $0 <= start }) ?? true,
           let first = english.verses(from: start, through: start + 999).first {
            return Self.readerVerse(forEnglish: first, through: nil, in: reader, loaded: loaded)
        }
        return Self.readerVerse(forEnglish: start, through: end, in: reader, loaded: loaded)
    }

    /// Where a passage Lamp names, English `sv` through `ev` (or `sv`
    /// alone), takes a reader numbered by `source` that has laid out the
    /// verses `loaded` accepts: the first counterpart in `source`
    /// (`counterparts(of:in:)`, all of them, in the reader's order) of the
    /// passage's verses, in the passage's order, that is loaded; nil where
    /// none is, and the reader stays. `loaded` is the verses the reader's
    /// text lays out: a plan reading's verses, not its whole chapters.
    ///
    /// The shape core is to take for both apps
    /// (`LampVersification.readerVerse(forEnglish:through:in:loaded:)`);
    /// until it lands, the phone's.
    ///
    /// One rule for every destination, where choosing one place and then
    /// checking it lost the rest (found by Codex, two rounds): the English
    /// Isaiah 63:19 is the Russian 63:19 and 64:1, and beside Isaiah 64 the
    /// reader goes to 64:1; a note on Joel 2:18–32 beside Brenton's Joel 3
    /// takes the reader to 3:1, the English 2:28; a reading of Romans
    /// 14:1–23 is shown the English 16, whose 16:25 is the reader's 14:24,
    /// not loaded, so it moves nothing rather than to 14:23; beside the
    /// Septuagint's Ezra 13, Nehemiah 4:10 is its Ezra 14:4, likewise. A
    /// title the reader keeps as a row of its own is loaded like a verse;
    /// one kept only as a heading has no row, and goes nowhere.
    ///
    /// A passage is walked within `sv`'s book, as far as `walkLimit` verses:
    /// an `ev` in another book reads as `sv` alone, and one past the book's
    /// end as its end. A legacy module's whole-number `ev` outside the
    /// English scheme otherwise had the walk go through every book number
    /// up to it, on main, as the list scrolled (found by Codex).
    static func readerVerse(forEnglish sv: Int, through ev: Int?, in source: LampVersification, loaded: (Int) -> Bool) -> Int? {
        let english = LampVersification.standard(.english)
        let last = ev.flatMap { $0 > sv && $0 / 1_000_000 == sv / 1_000_000 ? $0 : nil } ?? sv
        for verse in english.verses(from: sv, through: last).prefix(walkLimit) {
            for there in english.counterparts(of: verse, in: source).sorted() where loaded(there) {
                return there
            }
        }
        return nil
    }

    /// The most verses of a row's passage walked for the reader's verse: a
    /// backstop, far past any note's passage, short of a whole Psalter.
    static let walkLimit = 400
}

/// A row of the commentary panel the note sheet's arrow asked it to scroll
/// to: the note's unit, by its stored id, in its series' volume of a book.
/// Each arrow tap is a landing of its own, made once.
struct CommentaryLanding: Equatable {
    /// The series the panel shows it in (`selectedCommentarySeries`).
    let series: String
    let bookNumber: Int
    /// The unit's `unitID`, as core's `LinkedRow.id` is.
    let unitID: String
    /// The chapter the unit is filed under, in the commentary's numbering;
    /// nil for one filed under no chapter.
    let chapterNumber: Int?
    /// Where the arrow sends the reader, in the reader's numbering: the
    /// landing waits until the reader is there.
    let readerStart: Int
    let serial: Int
    /// When it was asked for: one the panel hasn't made soon after is
    /// dropped, so coming to that chapter later doesn't jump to it.
    let asked: Date

    /// How long a landing waits for the panel's rows.
    static let patience: TimeInterval = 15

    func isStale(at now: Date) -> Bool {
        now.timeIntervalSince(asked) > Self.patience
    }

    /// Whether the panel's rows, read for `series` and `book`, are the ones
    /// this landing is for.
    func isFor(series: String, book: Int) -> Bool {
        self.series == series && bookNumber == book
    }

    /// What the panel does with this landing, showing `series` beside a
    /// reader at `reader`.
    enum Take: Equatable {
        /// Not yet: the panel isn't on the series, or its reader hasn't
        /// arrived where the arrow sent it. Deciding before the reader moves
        /// would let its own jump undo the decision.
        case wait
        /// The note is in a chapter the panel shows beside the reader: the
        /// panel lands on it there, and keeps following the reader.
        case here
        /// The note is filed in no chapter the panel shows (another
        /// numbering's chapter, another book, no chapter at all): the panel
        /// opens the note's own page.
        case away
    }

    /// Here once the reader holds `readerStart` and the note's book and
    /// chapter are among those the panel shows beside it
    /// (`CommentaryReaderPlace.shown`); away for any other chapter, or none;
    /// else wait.
    func take(series: String, reader: CommentaryReaderPlace) -> Take {
        guard self.series == series, reader.holds(readerStart) else { return .wait }
        return reader.shows(book: bookNumber, chapter: chapterNumber) ? .here : .away
    }

    /// The row the panel's list lands on: a landing here once its reader
    /// has arrived, or the unit of the away page the panel shows, so a list
    /// rebuilt while away (a text size change) finds the note again. Nil
    /// before the reader arrives, so a row on the page being left isn't
    /// landed on: an LXX reader on Psalm 51 sent to its Psalm 50 would land
    /// on the English Psalm 51's note and lose it as the reader moved.
    static func rowToLand(
        pending: CommentaryLanding?,
        away: CommentaryPanelAway?,
        series: String,
        reader: CommentaryReaderPlace,
        now: Date
    ) -> (unitID: String, serial: Int)? {
        if let pending, !pending.isStale(at: now) {
            switch pending.take(series: series, reader: reader) {
            case .here:
                return (pending.unitID, pending.serial)
            case .away:
                // Its page isn't shown until the away is taken.
                guard let away, away.serial == pending.serial, away.applies(series: series, reader: reader) else {
                    return nil
                }
                return (away.unitID, away.serial)
            case .wait:
                break
            }
        }
        guard let away, away.applies(series: series, reader: reader) else { return nil }
        return (away.unitID, away.serial)
    }
}

/// The commentary panel showing a note's own page, away from its reader's
/// chapters: the note sheet's arrow landed on a note filed under another
/// chapter (Malachi 4 beside a Hebrew-numbered Malachi 3, the LXX Psalms)
/// or under none. It lasts while the reader stays where it was taken and
/// the series stays the same.
struct CommentaryPanelAway: Equatable {
    let series: String
    let book: Int
    /// The note's chapter; nil for the page of no chapter.
    let chapter: Int?
    /// Where the reader was when the panel went away.
    let reader: CommentaryReaderPlace
    /// The note's unit, which the list lands on again whenever it is rebuilt.
    let unitID: String
    /// The landing's serial, given up (`CommentaryLandings.done`) when the
    /// away ends, so coming back doesn't take it again.
    let serial: Int

    /// The page shown.
    var chapters: CommentaryPanelChapters { CommentaryPanelChapters(filedUnder: chapter) }

    /// Whether it still holds: the same series, and the reader in the same
    /// book and chapters (a verse within them is no move).
    func applies(series: String, reader: CommentaryReaderPlace) -> Bool {
        self.series == series && self.reader == reader
    }

    /// The away the panel holds once `pending` and the reader settle,
    /// from `away`, the one it held: a landing taken away starts one; a
    /// newer landing taken here ends it; else it lasts while it applies.
    /// Idempotent: settling again with nothing changed keeps what it gave.
    static func settled(
        _ away: CommentaryPanelAway?,
        pending: CommentaryLanding?,
        series: String,
        reader: CommentaryReaderPlace,
        now: Date
    ) -> CommentaryPanelAway? {
        if let pending, !pending.isStale(at: now) {
            switch pending.take(series: series, reader: reader) {
            case .away:
                return CommentaryPanelAway(
                    series: pending.series, book: pending.bookNumber, chapter: pending.chapterNumber,
                    reader: reader, unitID: pending.unitID, serial: pending.serial
                )
            case .here:
                return nil
            case .wait:
                break
            }
        }
        guard let away, away.applies(series: series, reader: reader) else { return nil }
        return away
    }

    /// The landings given up as the panel's away goes from `held` to
    /// `settled`: one just taken, which the away holds from here (its unit
    /// and serial are all the list needs), so a panel made anew before its
    /// rows arrive doesn't take it again (found by Codex); and one ended,
    /// so coming back within its patience doesn't take it either.
    static func landingsGivenUp(held: CommentaryPanelAway?, settled: CommentaryPanelAway?) -> [Int] {
        var serials: [Int] = []
        if let held, held.serial != settled?.serial { serials.append(held.serial) }
        if let settled, settled.serial != held?.serial { serials.append(settled.serial) }
        return serials
    }

    /// The page's name on the bar: "Malachi 4", or the book alone for the
    /// page of no chapter, as the note sheet's subtitle names it.
    static func pageName(book: String, chapter: Int?) -> String {
        [book, chapter.map(String.init)].compactMap { $0 }.joined(separator: " ")
    }

    /// The reader's place on the bar: "Malachi 3", or "Genesis 1–3" for a
    /// plan reading.
    static func readerName(book: String, chapters: ClosedRange<Int>) -> String {
        chapters.count > 1
            ? "\(book) \(chapters.lowerBound)–\(chapters.upperBound)"
            : "\(book) \(chapters.lowerBound)"
    }

    /// What the bar says: "Malachi 4 · Back to Malachi 3".
    static func barTitle(page: String, reader: String) -> String {
        "\(page) · Back to \(reader)"
    }

    /// What the bar says of this away, books named by `name`.
    func barTitle(name: (Int) -> String) -> String {
        Self.barTitle(
            page: Self.pageName(book: name(book), chapter: chapter),
            reader: Self.readerName(book: name(reader.book), chapters: reader.chapters)
        )
    }
}

extension CommentaryPanelPages {
    /// The index of the row that draws the unit `unitID`: the unit's own
    /// row, or the row whose trail it folded into, as a title-only unit
    /// does. Ids are compared by their bytes (`LampExactID`), as core
    /// compares them, so two units whose ids differ only in Unicode form
    /// are two rows. Two rows at one verse are told apart by id, not verse.
    static func rowIndex(holding unitID: String, in rows: [CommentaryPanelRow]) -> Int? {
        let wanted = LampExactID(unitID)
        return rows.firstIndex { row in
            LampExactID(row.unit.unitID) == wanted || row.foldedUnitIDs.contains { LampExactID($0) == wanted }
        }
    }
}

/// The landing the note sheet's arrow asked for, held until the panel's
/// rows for it publish, or until the panel shows the note's own page and
/// leaves it. One for the app: the arrow closes its sheet and
/// moves the reader, whose panel (or a new reader's) takes it from here.
@MainActor
final class CommentaryLandings: ObservableObject {
    static let shared = CommentaryLandings()

    @Published private(set) var pending: CommentaryLanding?
    private var serial = 0

    init() {}

    /// Asks the panel to land on `note`'s unit, in its series, in place of
    /// any landing still waiting, once its reader is at `readerStart`, the
    /// arrow's verse in the reader's numbering. A note of a volume with no
    /// series name has no panel to land in.
    func land(_ note: CommentaryLinkedNote, readerStart: Int, now: Date = Date()) {
        guard let series = note.book.seriesFull else { return }
        serial += 1
        pending = CommentaryLanding(
            series: series, bookNumber: note.unit.bookNumber, unitID: note.unit.unitID,
            chapterNumber: note.unit.chapterNumber, readerStart: readerStart, serial: serial, asked: now
        )
    }

    /// The landing made, or given up: it is not made again.
    func done(_ serial: Int) {
        guard pending?.serial == serial else { return }
        pending = nil
    }
}

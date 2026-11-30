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
    /// landing on a note in one of them is at home in. For now the reader's
    /// own book and chapter numbers; a reader numbered otherwise will be
    /// given the English chapters its chapters cover (core's
    /// `LampVersification.englishChapters(covering:of:in:)`: Hebrew
    /// Malachi 3 shows 3 and 4).
    let shown: [CommentaryChapter]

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

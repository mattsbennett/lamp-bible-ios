import XCTest
import LampCore
import LampModuleKit
import SwiftUI
import UIKit
import WebKit
import os
@testable import Lamp_Bible

/// The row of the commentary panel the note sheet's arrow lands on: the one
/// drawing the note's unit, found by its id among rows made as the panel
/// makes them (`CommentaryPanelPages.rows`).
final class CommentaryLandingTests: XCTestCase {
    private static let module = "landing"

    /// A unit of John 1 at `verse`; with no `note` it is a title-only
    /// section.
    private static func unit(
        _ id: String, verse: Int = 1, parent: String? = nil, title: String? = nil, note: String? = nil, order: Int
    ) -> LampCommentaryUnit {
        LampCommentaryUnit(
            unitID: "\(module):\(id)",
            moduleID: module,
            moduleName: "Notes",
            bookNumber: 43,
            chapterNumber: 1,
            startReference: 43_001_000 + verse,
            endReference: nil,
            unitType: note == nil ? "section" : "verse",
            level: 1,
            parentID: parent.map { "\(module):\($0)" },
            title: title,
            commentary: note,
            orderIndex: order,
            hasChildren: note == nil
        )
    }

    private static func rows(_ units: [LampCommentaryUnit]) throws -> [CommentaryPanelRow] {
        try CommentaryPanelPages.rows(pages: [LampCommentaryPage(units: units)], abbreviations: nil, fontSize: 17)
    }

    /// Two notes at one verse are two rows: a landing on the second is the
    /// second, not the first row at its verse.
    func testTheSecondOfTwoRowsAtOneVerse() throws {
        let rows = try Self.rows([
            Self.unit("first", verse: 5, note: "The first note on 1:5.", order: 0),
            Self.unit("second", verse: 5, note: "The second note on 1:5.", order: 1),
        ])
        XCTAssertEqual(rows.map(\.unit.startReference), [43_001_005, 43_001_005])
        XCTAssertEqual(CommentaryPanelPages.rowIndex(holding: "\(Self.module):second", in: rows), 1)
        XCTAssertEqual(CommentaryPanelPages.rowIndex(holding: "\(Self.module):first", in: rows), 0)
        XCTAssertNil(CommentaryPanelPages.rowIndex(holding: "\(Self.module):elsewhere", in: rows))
    }

    /// A title-only section folded into the trail of the row under it has
    /// no row of its own: a link to it lands on the row whose trail holds it.
    func testATitleOnlyUnitLandsOnTheRowWhoseTrailHoldsIt() throws {
        let rows = try Self.rows([
            Self.unit("opening", title: "Opening", order: 0),
            Self.unit("prologue", parent: "opening", title: "The Prologue", order: 1),
            Self.unit("note", verse: 2, parent: "prologue", note: "The Word was with God.", order: 2),
            Self.unit("later", verse: 6, note: "A man sent from God.", order: 3),
        ])
        XCTAssertEqual(rows.map(\.unit.unitID), ["\(Self.module):prologue", "\(Self.module):note", "\(Self.module):later"])
        XCTAssertEqual(rows[0].foldedUnitIDs, ["\(Self.module):opening"])
        XCTAssertEqual(rows[0].outlineTrail, ["Opening"])
        XCTAssertEqual(CommentaryPanelPages.rowIndex(holding: "\(Self.module):opening", in: rows), 0)
        XCTAssertEqual(CommentaryPanelPages.rowIndex(holding: "\(Self.module):prologue", in: rows), 0)
        XCTAssertEqual(CommentaryPanelPages.rowIndex(holding: "\(Self.module):later", in: rows), 2)
    }

    /// Ids are compared by their bytes, as core compares them: two units
    /// whose ids differ only in Unicode form are two rows, and a landing on
    /// the second finds the second.
    func testIDsAreComparedByBytes() throws {
        let composed = "caf\u{E9}"
        let decomposed = "cafe\u{301}"
        XCTAssertEqual(composed, decomposed, "Swift's == takes them for one")
        let rows = try Self.rows([
            Self.unit(composed, verse: 3, note: "Composed.", order: 0),
            Self.unit(decomposed, verse: 3, note: "Decomposed.", order: 1),
        ])
        XCTAssertEqual(rows.count, 2)
        XCTAssertEqual(CommentaryPanelPages.rowIndex(holding: "\(Self.module):\(decomposed)", in: rows), 1)
        XCTAssertEqual(CommentaryPanelPages.rowIndex(holding: "\(Self.module):\(composed)", in: rows), 0)
    }

    /// A note of `series`' volume of `book`, filed under `chapter`, as the
    /// note sheet hands it to the arrow.
    static func note(
        _ id: String = "note", series: String? = "Notes", book: Int = 43, chapter: Int?
    ) -> CommentaryLinkedNote {
        let unit = LampCommentaryUnit(
            unitID: "\(module):\(id)",
            moduleID: module,
            moduleName: "Notes",
            bookNumber: book,
            chapterNumber: chapter,
            startReference: book * 1_000_000 + (chapter ?? 1) * 1_000 + 1,
            endReference: nil,
            unitType: "verse",
            level: 1,
            parentID: nil,
            title: nil,
            commentary: "A note.",
            orderIndex: 0,
            hasChildren: false
        )
        let volume = CommentaryBook(moduleId: module, bookNumber: book, seriesFull: series)
        return CommentaryLinkedNote(unit: unit, drawn: CommentaryDrawnUnit(unit, fontSize: 17), trail: [], book: volume, anchor: nil)
    }

    /// The landing the arrow on `note` makes, sending the reader to `start`.
    @MainActor
    private static func landing(_ note: CommentaryLinkedNote, start: Int, at now: Date = Date()) throws -> CommentaryLanding {
        let landings = CommentaryLandings()
        landings.land(note, readerStart: start, now: now)
        return try XCTUnwrap(landings.pending)
    }

    private static func reader(_ book: Int, _ chapters: ClosedRange<Int>) -> CommentaryReaderPlace {
        CommentaryReaderPlace(book: book, chapters: chapters)
    }

    /// A landing is for the panel's rows of its series and book, made once
    /// and given up when the panel doesn't make it in time.
    @MainActor
    func testALandingIsForItsSeriesAndBookAndGoesStale() throws {
        let landings = CommentaryLandings()
        let asked = Date(timeIntervalSince1970: 1_000)
        landings.land(Self.note(chapter: 1), readerStart: 43_001_001, now: asked)
        let landing = try XCTUnwrap(landings.pending)
        XCTAssertEqual(landing.unitID, "\(Self.module):note")
        XCTAssertEqual(landing.chapterNumber, 1)
        XCTAssertEqual(landing.readerStart, 43_001_001)
        XCTAssertEqual(landing.isFor(series: "Notes", book: 43), true)
        XCTAssertEqual(landing.isFor(series: "Other", book: 43), false)
        XCTAssertEqual(landing.isFor(series: "Notes", book: 44), false)
        XCTAssertEqual(landing.isStale(at: asked.addingTimeInterval(1)), false)
        XCTAssertEqual(landing.isStale(at: asked.addingTimeInterval(CommentaryLanding.patience + 1)), true)

        // A later arrow replaces it: the earlier one, once made, clears nothing.
        landings.land(Self.note("later", chapter: 1), readerStart: 43_001_006, now: asked)
        landings.done(landing.serial)
        XCTAssertEqual(landings.pending?.unitID, "\(Self.module):later")
        landings.done(landings.pending?.serial ?? 0)
        XCTAssertNil(landings.pending)

        // A volume with no series name has no panel to land in.
        landings.land(Self.note(series: nil, chapter: 1), readerStart: 43_001_001, now: asked)
        XCTAssertNil(landings.pending)
    }

    /// The panel waits for its reader to arrive where the arrow sent it,
    /// then lands here where the note's chapter is among those it shows
    /// beside the reader, and opens the note's own chapter, or the page of
    /// no chapter, where not.
    @MainActor
    func testALandingWaitsForItsReaderThenOpensTheNotesChapter() throws {
        // Malachi 4 in the commentary, 3:19 in a Hebrew-numbered reader.
        let malachi = try Self.landing(Self.note(book: 39, chapter: 4), start: 39_003_019)
        XCTAssertEqual(malachi.take(series: "Notes", reader: Self.reader(39, 3...3)), .away)
        XCTAssertEqual(malachi.take(series: "Notes", reader: Self.reader(39, 1...1)), .wait, "decided before the reader arrived")
        XCTAssertEqual(malachi.take(series: "Other", reader: Self.reader(39, 3...3)), .wait, "another series")
        let away = try XCTUnwrap(CommentaryPanelAway.settled(
            nil, pending: malachi, series: "Notes", reader: Self.reader(39, 3...3), now: malachi.asked
        ))
        XCTAssertEqual(away.chapters, .numbered(4...4))
        XCTAssertEqual(away.book, 39)

        let unfiled = try Self.landing(Self.note(book: 39, chapter: nil), start: 39_003_019)
        XCTAssertEqual(unfiled.take(series: "Notes", reader: Self.reader(39, 3...3)), .away)
        XCTAssertEqual(
            CommentaryPanelAway.settled(nil, pending: unfiled, series: "Notes", reader: Self.reader(39, 3...3), now: unfiled.asked)?.chapters,
            .unfiled
        )

        // John 3, from a reader at John 1: wait until it gets there.
        let john = try Self.landing(Self.note(chapter: 3), start: 43_003_016)
        XCTAssertEqual(john.take(series: "Notes", reader: Self.reader(43, 1...1)), .wait)
        XCTAssertEqual(john.take(series: "Notes", reader: Self.reader(43, 3...3)), .here)
        XCTAssertNil(CommentaryPanelAway.settled(nil, pending: john, series: "Notes", reader: Self.reader(43, 1...1), now: john.asked))
        XCTAssertNil(CommentaryPanelAway.settled(nil, pending: john, series: "Notes", reader: Self.reader(43, 3...3), now: john.asked))

        // A note of chapter 4 in a reading of 3–5 is in the reading.
        let reading = try Self.landing(Self.note(chapter: 4), start: 43_004_001)
        XCTAssertEqual(reading.take(series: "Notes", reader: Self.reader(43, 3...5)), .here)
        // Another book than the reader's is away, though its chapter matches.
        let otherBook = try Self.landing(Self.note(book: 44, chapter: 3), start: 43_003_001)
        XCTAssertEqual(otherBook.take(series: "Notes", reader: Self.reader(43, 3...3)), .away)

        // Home is the chapters the panel shows, not the reader's numbers: a
        // Hebrew Malachi 3 shown as the English 3 and 4 holds the note on 4,
        // and an LXX Psalm 50 shown as Psalm 51 holds 51's note, not 50's.
        let hebrew = CommentaryReaderPlace(
            book: 39, chapters: 3...3, shown: [CommentaryChapter(book: 39, chapter: 3), CommentaryChapter(book: 39, chapter: 4)]
        )
        XCTAssertEqual(malachi.take(series: "Notes", reader: hebrew), .here)
        XCTAssertNil(CommentaryPanelAway.settled(nil, pending: malachi, series: "Notes", reader: hebrew, now: malachi.asked))
        XCTAssertEqual(unfiled.take(series: "Notes", reader: hebrew), .away, "no chapter is ever shown")
        let lxx = CommentaryReaderPlace(book: 19, chapters: 50...50, shown: [CommentaryChapter(book: 19, chapter: 51)])
        let psalm51 = try Self.landing(Self.note(book: 19, chapter: 51), start: 19_050_003)
        let psalm50 = try Self.landing(Self.note(book: 19, chapter: 50), start: 19_050_003)
        XCTAssertEqual(psalm51.take(series: "Notes", reader: lxx), .here)
        XCTAssertEqual(psalm50.take(series: "Notes", reader: lxx), .away)
    }

    /// A landing on a chapter the panel shows by the reader's numbering is
    /// at home: a Hebrew-numbered reader at Malachi 3 is shown the English
    /// 3 and 4, so the note on 4 is landed on there, with no bar and verse
    /// sync on, and the request is the reader's covered chapters. A note on
    /// 2 is still away.
    @MainActor
    func testALandingOnACoveredChapterIsAtHome() throws {
        let hebrew = CommentaryReaderNumbering(translationID: "hebrew", versification: .standard(.original))
        let reader = hebrew.place(book: 39, chapters: 3...3)
        XCTAssertEqual(reader.shown, [CommentaryChapter(book: 39, chapter: 3), CommentaryChapter(book: 39, chapter: 4)])
        let malachi4 = try Self.landing(Self.note(book: 39, chapter: 4), start: 39_003_019)
        XCTAssertEqual(malachi4.take(series: "Notes", reader: reader), .here)
        let away = CommentaryPanelAway.settled(nil, pending: malachi4, series: "Notes", reader: reader, now: malachi4.asked)
        XCTAssertNil(away, "a covered chapter went away")
        XCTAssertEqual(
            CommentaryLanding.rowToLand(pending: malachi4, away: away, series: "Notes", reader: reader, now: malachi4.asked)?.serial,
            malachi4.serial
        )
        XCTAssertEqual(
            CommentaryPanelRequest.shown(series: "Notes", reader: reader, away: away, fontSize: 17).chapters,
            .covering(reader.shown)
        )
        let malachi2 = try Self.landing(Self.note(book: 39, chapter: 2), start: 39_003_019)
        XCTAssertEqual(malachi2.take(series: "Notes", reader: reader), .away)
    }

    /// One rule takes a row to the reader: the first counterpart, in the
    /// row's passage order, of any of its verses, that the reader has laid
    /// out; else nowhere. Each case Codex found choosing one place first and
    /// checking it after:
    /// - the English Isaiah 63:19 is the Russian 63:19 and 64:1: beside
    ///   Isaiah 64, it goes to 64:1;
    /// - a note on Joel 2:18–32 beside Brenton's Joel 3 goes to 3:1, the
    ///   English 2:28, though it starts outside the chapter;
    /// - a reading of Romans 14:1–23 in a text whose 14:24–26 is the English
    ///   16:25–27 is shown the English 16, whose 16:25 goes nowhere, not to
    ///   the unloaded 14:24;
    /// - beside the Septuagint's Ezra 13, Nehemiah 4:10 (its Ezra 14:4) goes
    ///   nowhere, and Nehemiah 3:1 to its 13:1;
    /// - the Septuagint's Genesis 35 lacks 35:21: its verses are compared by
    ///   the map, not raw ids, and the note on 35:21 goes nowhere.
    func testARowTakesTheReaderToItsFirstCounterpartTheReaderHasLoaded() throws {
        func loaded(_ numbering: LampVersification, _ first: Int, _ last: Int) -> (Int) -> Bool {
            let verses = Set(numbering.verses(from: first, through: last))
            return { verses.contains($0) }
        }
        let russianScheme = LampVersification.standard(.russianOrthodox)
        let russian = CommentaryReaderNumbering(translationID: "rso", versification: russianScheme)
        let isaiah = try XCTUnwrap(russian.verseMapping(book: 23, chapters: 64...64))
        XCTAssertEqual(
            isaiah.readerVerse(forRow: 23_063_019, loaded: loaded(russianScheme, 23_064_000, 23_064_999)), 23_064_001,
            "the first counterpart alone was outside the chapter loaded"
        )

        let septuagint = LampVersification.standard(.septuagint)
        let lxx = CommentaryReaderNumbering(translationID: "lxx", versification: septuagint)
        let joel = try XCTUnwrap(lxx.verseMapping(book: 29, chapters: 3...3))
        let joel3 = loaded(septuagint, 29_003_000, 29_003_999)
        XCTAssertEqual(joel.readerVerse(forRow: 29_002_018, through: 29_002_032, loaded: joel3), 29_003_001,
                       "a note starting before the chapter moved nothing")
        XCTAssertNil(joel.readerVerse(forRow: 29_002_018, loaded: joel3))

        let doxology = LampVersification.standard(.english).departing(by: ["ROM 14:24-26 = ROM 16:25-27"])
        let web = CommentaryReaderNumbering(translationID: "web", versification: doxology)
        XCTAssertEqual(web.place(book: 45, chapters: 14...14).shown.map(\.chapter), [14, 16])
        let romans = try XCTUnwrap(web.verseMapping(book: 45, chapters: 14...14))
        let reading = loaded(doxology, 45_014_001, 45_014_023)
        XCTAssertNil(romans.readerVerse(forRow: 45_016_025, loaded: reading), "a verse the reading didn't load")
        XCTAssertEqual(romans.readerVerse(forRow: 45_014_005, loaded: reading), 45_014_005)

        let ezra = try XCTUnwrap(lxx.verseMapping(book: 15, chapters: 13...13))
        let ezra13 = loaded(septuagint, 15_013_000, 15_013_999)
        XCTAssertEqual(ezra.readerVerse(forRow: 16_003_001, loaded: ezra13), 15_013_001)
        XCTAssertNil(ezra.readerVerse(forRow: 16_004_010, loaded: ezra13), "a note opening in Ezra 14 moved a reader at Ezra 13")

        let genesis = try XCTUnwrap(lxx.verseMapping(book: 1, chapters: 35...35), "raw ids beside a chapter lacking a verse")
        let genesis35 = loaded(septuagint, 1_035_000, 1_035_999)
        XCTAssertNil(genesis.readerVerse(forRow: 1_035_021, loaded: genesis35))
        XCTAssertEqual(genesis.readerVerse(forRow: 1_035_020, loaded: genesis35), 1_035_020)
        XCTAssertEqual(lxx.place(book: 1, chapters: 35...35).panelChapters.chapters, .numbered(35...35))

        // A title the reader keeps as a row is loaded like a verse: the
        // English Psalm 147:12 is the Septuagint's 147:0.
        let psalms = try XCTUnwrap(lxx.verseMapping(book: 19, chapters: 147...147))
        XCTAssertEqual(psalms.readerVerse(forRow: 19_147_012, loaded: { $0 == 19_147_000 || $0 == 19_147_001 }), 19_147_000)
        // One kept only as a heading, with no row, lands on its verse 1
        // (core's rule, as `readerOpens` did).
        XCTAssertEqual(psalms.readerVerse(forRow: 19_147_012, loaded: { $0 == 19_147_001 }), 19_147_001)
        // But one the translation keeps as a verse, which a reading left
        // out, stays left out: the reader doesn't move to the verse after
        // it (core's `holds`; found by Codex, Russian Orthodox Psalm 115:0).
        let orthodox = LampVersification.standard(.russianOrthodox)
        XCTAssertEqual(LampVersification.standard(.english).counterparts(of: 19_116_010, in: orthodox), [19_115_000])
        func psalm115Reading(_ verse: Int) -> Bool { verse >= 19_115_001 && verse <= 19_115_009 }
        let headingOnly = try XCTUnwrap(
            CommentaryReaderNumbering(translationID: "rso", versification: orthodox).verseMapping(book: 19, chapters: 115...115)
        )
        XCTAssertEqual(headingOnly.readerVerse(forRow: 19_116_010, loaded: psalm115Reading), 19_115_001)
        let keepsTitle = try XCTUnwrap(
            CommentaryReaderNumbering(translationID: "rso", versification: orthodox, titleVerses: [19_115_000])
                .verseMapping(book: 19, chapters: 115...115)
        )
        XCTAssertNil(keepsTitle.readerVerse(forRow: 19_116_010, loaded: psalm115Reading), "a title a reading left out moved the reader")
        // A chapter's head, as an introduction is filed, stands for its
        // first verse: the English Malachi 4's is the original's 3:19.
        let original = LampVersification.standard(.original)
        let hebrew = CommentaryReaderNumbering(translationID: "org", versification: original)
        let malachi = try XCTUnwrap(hebrew.verseMapping(book: 39, chapters: 3...3))
        XCTAssertEqual(malachi.readerVerse(forRow: 39_004_000, loaded: loaded(original, 39_003_000, 39_003_999)), 39_003_019)
        // A legacy module's `ev` outside the English scheme returns at
        // once: one in another book reads as `sv` alone (2:18, not loaded),
        // one past `sv`'s book as its end (found by Codex; core bounds the
        // walk to a scheme's books).
        let started = Date()
        XCTAssertNil(joel.readerVerse(forRow: 29_002_018, through: 30_000_000_000_000, loaded: joel3))
        XCTAssertEqual(joel.readerVerse(forRow: 29_002_018, through: 29_999_999, loaded: joel3), 29_003_001)
        XCTAssertLessThan(Date().timeIntervalSince(started), 0.2, "a malformed end walked on")
    }

    /// An away lasts while its reader and series stay, and ends for good
    /// when either moves, or a newer landing lands here.
    @MainActor
    func testAnAwayLastsWhileItsReaderAndSeriesStay() throws {
        let atA = Self.reader(39, 3...3)
        let atB = Self.reader(39, 2...2)
        let landing = try Self.landing(Self.note(book: 39, chapter: 4), start: 39_003_019)
        let now = landing.asked
        let taken = try XCTUnwrap(CommentaryPanelAway.settled(nil, pending: landing, series: "Notes", reader: atA, now: now))
        XCTAssertEqual(CommentaryPanelAway.settled(taken, pending: landing, series: "Notes", reader: atA, now: now), taken)
        // Landed: nothing pending, still away.
        XCTAssertEqual(CommentaryPanelAway.settled(taken, pending: nil, series: "Notes", reader: atA, now: now), taken)

        let left = CommentaryPanelAway.settled(taken, pending: nil, series: "Notes", reader: atB, now: now)
        XCTAssertNil(left, "the reader moved on")
        XCTAssertNil(CommentaryPanelAway.settled(left, pending: nil, series: "Notes", reader: atA, now: now), "came back")
        XCTAssertNil(CommentaryPanelAway.settled(taken, pending: nil, series: "Other", reader: atA, now: now), "another series")

        // A newer landing here ends it.
        let here = try Self.landing(Self.note("here", book: 39, chapter: 3), start: 39_003_001)
        XCTAssertNil(CommentaryPanelAway.settled(taken, pending: here, series: "Notes", reader: atA, now: now))
    }

    /// Before the reader arrives the list lands on nothing, though the page
    /// it is leaving may hold the note (an LXX reader on Psalm 51, whose
    /// note's arrow sends it to its Psalm 50); after, on the away's unit.
    @MainActor
    func testARowOnThePageBeingLeftIsNotLandedOn() throws {
        let landing = try Self.landing(Self.note(book: 19, chapter: 51), start: 19_050_003)
        let leaving = Self.reader(19, 51...51)
        let arrived = Self.reader(19, 50...50)
        let now = landing.asked
        let before = CommentaryPanelAway.settled(nil, pending: landing, series: "Notes", reader: leaving, now: now)
        XCTAssertNil(before)
        XCTAssertNil(CommentaryLanding.rowToLand(pending: landing, away: before, series: "Notes", reader: leaving, now: now))

        let away = CommentaryPanelAway.settled(nil, pending: landing, series: "Notes", reader: arrived, now: now)
        XCTAssertEqual(away?.chapters, .numbered(51...51))
        let row = CommentaryLanding.rowToLand(pending: landing, away: away, series: "Notes", reader: arrived, now: now)
        XCTAssertEqual(row?.unitID, landing.unitID)
        XCTAssertEqual(row?.serial, landing.serial)
        // Not yet settled: the reader's own page isn't the note's.
        XCTAssertNil(CommentaryLanding.rowToLand(pending: landing, away: nil, series: "Notes", reader: arrived, now: now))
        // Landed and given up, the away's unit still: a rebuilt list finds it.
        XCTAssertEqual(
            CommentaryLanding.rowToLand(pending: nil, away: away, series: "Notes", reader: arrived, now: now)?.unitID, landing.unitID
        )
        XCTAssertNil(CommentaryLanding.rowToLand(pending: nil, away: away, series: "Notes", reader: leaving, now: now))

        // A landing here, once arrived.
        let john = try Self.landing(Self.note(chapter: 3), start: 43_003_016)
        XCTAssertNil(CommentaryLanding.rowToLand(pending: john, away: nil, series: "Notes", reader: Self.reader(43, 1...1), now: now))
        XCTAssertEqual(
            CommentaryLanding.rowToLand(pending: john, away: nil, series: "Notes", reader: Self.reader(43, 3...3), now: now)?.serial,
            john.serial
        )
    }

    /// A landing taken away is given up as it is taken, the away holding
    /// it, so a panel made anew before its rows arrive doesn't take it
    /// again; an away ended or replaced gives its own up; one kept gives up
    /// nothing.
    func testAnAwayGivesUpTheLandingsItTakesAndEnds() {
        let reader = Self.reader(39, 3...3)
        func away(_ serial: Int) -> CommentaryPanelAway {
            CommentaryPanelAway(series: "Notes", book: 39, chapter: 4, reader: reader, unitID: "u\(serial)", serial: serial)
        }
        XCTAssertEqual(CommentaryPanelAway.landingsGivenUp(held: nil, settled: away(1)), [1], "a taken landing stayed pending")
        XCTAssertEqual(CommentaryPanelAway.landingsGivenUp(held: away(1), settled: away(1)), [])
        XCTAssertEqual(CommentaryPanelAway.landingsGivenUp(held: away(1), settled: nil), [1])
        XCTAssertEqual(CommentaryPanelAway.landingsGivenUp(held: away(1), settled: away(2)), [1, 2])
        XCTAssertEqual(CommentaryPanelAway.landingsGivenUp(held: nil, settled: nil), [])
    }

    /// The request the panel reads: the away page while the away applies,
    /// the reader's chapters otherwise.
    @MainActor
    func testTheRequestShownIsTheAwayPageWhileItApplies() throws {
        let reader = Self.reader(39, 3...3)
        let landing = try Self.landing(Self.note(book: 39, chapter: 4), start: 39_003_019)
        let away = try XCTUnwrap(CommentaryPanelAway.settled(nil, pending: landing, series: "Notes", reader: reader, now: landing.asked))
        let shown = CommentaryPanelRequest.shown(series: "Notes", reader: reader, away: away, fontSize: 17)
        XCTAssertEqual(shown.book, 39)
        XCTAssertEqual(shown.chapters, .numbered(4...4))
        let readers = CommentaryPanelRequest.shown(series: "Notes", reader: reader, away: nil, fontSize: 17)
        XCTAssertEqual(readers.chapters, .numbered(3...3))
        XCTAssertNotEqual(shown, readers)
        XCTAssertNotEqual(shown.pageKey, readers.pageKey)
        // Moved on, or on another series: the reader's chapters again.
        XCTAssertEqual(
            CommentaryPanelRequest.shown(series: "Notes", reader: Self.reader(39, 2...2), away: away, fontSize: 17).chapters,
            .numbered(2...2)
        )
        XCTAssertEqual(CommentaryPanelRequest.shown(series: "Other", reader: reader, away: away, fontSize: 17).chapters, .numbered(3...3))

        let unfiled = CommentaryPanelAway(series: "Notes", book: 39, chapter: nil, reader: reader, unitID: "u", serial: 9)
        let unfiledShown = CommentaryPanelRequest.shown(series: "Notes", reader: reader, away: unfiled, fontSize: 17)
        XCTAssertEqual(unfiledShown.chapters, .unfiled)
        XCTAssertEqual(unfiledShown.chapters.pageNumbers(in: 39), [nil])
        XCTAssertEqual(CommentaryPanelChapters.numbered(1...3).pageNumbers(in: 39), [1, 2, 3])
        XCTAssertEqual(
            CommentaryPanelChapters.covering([CommentaryChapter(book: 15, chapter: 10), CommentaryChapter(book: 16, chapter: 3)]).pageNumbers(in: 16),
            [3]
        )
        XCTAssertNotEqual(unfiledShown, shown)
    }
}

/// The bar over the commentary panel while it shows a note's own page.
final class CommentaryAwayBarTests: XCTestCase {
    private static let names = [39: "Malachi", 1: "Genesis"]
    private static func name(_ book: Int) -> String { names[book] ?? "?" }

    /// The page by its book and chapter, the book alone for the page of no
    /// chapter, and the reader's place, a plan reading's run of chapters
    /// with a dash.
    func testTheBarNamesThePageAndTheReadersPlace() {
        let malachi3 = CommentaryReaderPlace(book: 39, chapters: 3...3)
        func away(_ chapter: Int?, reader: CommentaryReaderPlace = malachi3) -> CommentaryPanelAway {
            CommentaryPanelAway(series: "Notes", book: 39, chapter: chapter, reader: reader, unitID: "u", serial: 1)
        }
        XCTAssertEqual(away(4).barTitle(name: Self.name), "Malachi 4 · Back to Malachi 3")
        XCTAssertEqual(away(nil).barTitle(name: Self.name), "Malachi · Back to Malachi 3")
        XCTAssertEqual(
            away(4, reader: CommentaryReaderPlace(book: 1, chapters: 1...3)).barTitle(name: Self.name),
            "Malachi 4 · Back to Genesis 1–3"
        )
        XCTAssertEqual(CommentaryPanelAway.pageName(book: "Malachi", chapter: 4), "Malachi 4")
        XCTAssertEqual(CommentaryPanelAway.pageName(book: "Malachi", chapter: nil), "Malachi")
        XCTAssertEqual(CommentaryPanelAway.readerName(book: "Genesis", chapters: 1...3), "Genesis 1–3")
        XCTAssertEqual(CommentaryPanelAway.readerName(book: "Malachi", chapters: 3...3), "Malachi 3")
    }

    /// The bar drawn, light and dark, over rows as the panel's list draws
    /// them: kept under `/tmp/pc-away` to look at.
    @MainActor
    func testTheBarIsDrawn() async throws {
        let bar = VStack(spacing: 0) {
            ForEach(0..<4) { index in
                Text("Malachi 4:\(index + 1) The day comes, burning like an oven, when all the arrogant and every evildoer will be stubble.")
                    .font(.system(size: 17, design: .serif))
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.horizontal, 20)
                    .padding(.vertical, 10)
            }
            Spacer()
        }
        .padding(.top, CommentaryAwayBar.height)
        .overlay(alignment: .top) {
            CommentaryAwayBar(title: "Malachi 4 · Back to Malachi 3") {}
        }
        .background(Color(uiColor: .lampPanelBackground))
        for (style, name) in [(UIUserInterfaceStyle.light, "light"), (.dark, "dark")] {
            let window = UIWindow(frame: CGRect(x: 0, y: 0, width: 390, height: 360))
            window.windowScene = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first
            window.windowLevel = .alert + 1
            window.overrideUserInterfaceStyle = style
            window.rootViewController = UIHostingController(rootView: bar)
            window.makeKeyAndVisible()
            try await Task.sleep(for: .seconds(1))
            CommentaryPanelShots.keep(window, as: "bar-\(name)")
            window.isHidden = true
        }
    }
}

/// Windows drawn by the commentary panel's tests, kept as files under
/// `/tmp/pc-away` to look at, as no assertion can see them.
enum CommentaryPanelShots {
    @MainActor
    static func keep(_ window: UIWindow, as name: String) {
        let image = UIGraphicsImageRenderer(bounds: window.bounds).image { _ in
            window.drawHierarchy(in: window.bounds, afterScreenUpdates: true)
        }
        let folder = URL(fileURLWithPath: "/tmp/pc-away", isDirectory: true)
        try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        try? image.pngData()?.write(to: folder.appendingPathComponent("\(name).png"))
    }
}

/// The panel's list itself, hosted in a window: it lands on the row asked
/// for, the second of two at one verse, and the reader settling on that
/// verse leaves it there, where it used to pull back to the first.
final class CommentaryLandingListTests: XCTestCase {
    @MainActor
    func testTheListLandsOnTheRowAndTheReadersVerseLeavesItThere() throws {
        let verses = [43_001_001, 43_001_005, 43_001_005, 43_001_009, 43_001_012, 43_001_014, 43_001_018]
        let controller = UIKitVerseListController<Int, AnyView>()
        controller.cellContent = { index in
            AnyView(
                Text("Row \(index), verse \(verses[index] % 1_000)")
                    .font(.title2)
                    .frame(maxWidth: .infinity, minHeight: 240, alignment: .topLeading)
                    .padding()
                    .background(index == 2 ? Color.yellow.opacity(0.4) : Color.gray.opacity(0.15))
            )
        }
        let window = UIWindow(frame: CGRect(x: 0, y: 0, width: 390, height: 700))
        // On the host's screen, so the rows are drawn.
        window.windowScene = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first
        window.windowLevel = .alert + 1
        window.rootViewController = controller
        window.makeKeyAndVisible()
        defer { window.isHidden = true }
        controller.view.layoutIfNeeded()
        controller.updateItems(
            verses.enumerated().map { VerseItem(verse: $1, id: "landing_\($0)_\($1)") },
            rawData: Array(verses.indices)
        )
        func settle() { RunLoop.main.run(until: Date().addingTimeInterval(0.6)) }
        settle()
        XCTAssertEqual(controller.indexAtReadingLine(), 0)

        // A short hold, over by the time the checks below run.
        controller.landingHold = 0.3
        controller.land(at: 2)
        settle()
        XCTAssertEqual(controller.indexAtReadingLine(), 2, "landed on the second row at 1:5")
        Self.keep(window, as: "landed")

        // The reader, moved to 1:5, tells the panel its verse: the landed row
        // already starts there, so it stays.
        controller.scrollToVerse(43_001_005)
        settle()
        XCTAssertEqual(controller.indexAtReadingLine(), 2, "verse sync pulled the panel back to the first row at 1:5")

        // Another verse still moves it, and coming back to 1:5 from there
        // finds its first row, as before.
        controller.scrollToVerse(43_001_009)
        settle()
        XCTAssertEqual(controller.indexAtReadingLine(), 3)
        controller.scrollToVerse(43_001_005)
        settle()
        XCTAssertEqual(controller.indexAtReadingLine(), 1)

        // Just landed, the reader's jump reports its verse in its own
        // numbering, which may name another row: the landed row stands
        // through it (found by Codex).
        controller.landingHold = 5
        controller.land(at: 2)
        settle()
        XCTAssertEqual(controller.indexAtReadingLine(), 2)
        controller.scrollToVerse(43_001_012)
        settle()
        XCTAssertEqual(controller.indexAtReadingLine(), 2, "the reader's jump undid the landing")

        // A drag of the reader ends the hold: where it settles is followed
        // (found by Codex).
        controller.readerBeganDragging()
        controller.scrollToVerse(43_001_012)
        settle()
        XCTAssertEqual(controller.indexAtReadingLine(), 4, "the reader's own drag was held off")
    }

    /// Beside a Septuagint reader, the list's English rows follow its
    /// verse at its English counterparts, and the reader is moved where it
    /// opens a row's verse: its Psalm 50:3 is the English 51:1, and the
    /// English 51:6 is its 50:8.
    @MainActor
    func testAListSyncsAcrossItsReadersNumbering() throws {
        let defaults = UserDefaults.standard
        let linked = defaults.object(forKey: "toolPanelScrollLinked")
        defaults.set(true, forKey: "toolPanelScrollLinked")
        defer {
            if let linked { defaults.set(linked, forKey: "toolPanelScrollLinked") } else { defaults.removeObject(forKey: "toolPanelScrollLinked") }
        }
        let lxx = CommentaryReaderNumbering(translationID: "lxx", versification: .standard(.septuagint))
        let mapping = try XCTUnwrap(lxx.verseMapping(book: 19, chapters: 50...50))
        let verses = [19_051_001, 19_051_003, 19_051_006, 19_051_010, 19_051_014, 19_051_018]
        let controller = UIKitVerseListController<Int, AnyView>()
        controller.verseMapping = mapping
        controller.cellContent = { index in
            AnyView(
                Text("Row \(index), verse \(verses[index] % 1_000)")
                    .frame(maxWidth: .infinity, minHeight: 240, alignment: .topLeading)
                    .padding()
            )
        }
        let window = UIWindow(frame: CGRect(x: 0, y: 0, width: 390, height: 700))
        window.windowScene = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first
        window.windowLevel = .alert + 1
        window.rootViewController = controller
        window.makeKeyAndVisible()
        defer { window.isHidden = true }
        controller.view.layoutIfNeeded()
        controller.updateItems(
            verses.enumerated().map { VerseItem(verse: $1, id: "mapped_\($0)_\($1)") },
            rawData: Array(verses.indices)
        )
        func settle() { RunLoop.main.run(until: Date().addingTimeInterval(0.6)) }
        settle()
        let list = try XCTUnwrap(controller.view.subviews.compactMap { $0 as? UICollectionView }.first)
        func move(to index: Int) throws {
            let frame = try XCTUnwrap(list.layoutAttributesForItem(at: IndexPath(item: index, section: 0))).frame
            list.setContentOffset(CGPoint(x: 0, y: frame.minY - list.adjustedContentInset.top), animated: false)
            settle()
        }
        let coordinator = ScrollSyncCoordinator.shared
        coordinator.scrollEnded(from: .reader)
        // The reader's Psalm 50, as its text lays it out.
        coordinator.updateReaderVersePositions(Dictionary(uniqueKeysWithValues: (1...21).map { (19_050_000 + $0, CGFloat($0 * 40)) }))
        defer { coordinator.updateReaderVersePositions([:]) }

        // The reader to the list.
        controller.scrollToVerse(19_050_012)
        settle()
        XCTAssertEqual(controller.indexAtReadingLine(), 3, "the reader's 50:12 is the English 51:10")
        controller.scrollToVerse(19_050_003)
        settle()
        XCTAssertEqual(controller.indexAtReadingLine(), 0, "the reader's 50:3 is the English 51:1")

        // The list to the reader.
        try move(to: 2)
        XCTAssertEqual(coordinator.currentVerse, 19_050_008, "the English 51:6 opens at the reader's 50:8")
        // A reading that stops at 50:10: the English 51:10, its 50:12, is
        // not laid out, and moves the reader nowhere.
        coordinator.updateReaderVersePositions(Dictionary(uniqueKeysWithValues: (1...10).map { (19_050_000 + $0, CGFloat($0 * 40)) }))
        try move(to: 3)
        XCTAssertEqual(coordinator.currentVerse, 19_050_008, "a verse the reader hadn't laid out was sent to it")
        coordinator.scrollEnded(from: .toolPanel)
    }

    /// Rows are resolved to the reader's verse as they reach the reading
    /// line, and one resolving to nothing records nothing: beside Brenton's
    /// Joel 3, a note on 2:18–27 moves the reader nowhere, and the next, on
    /// 2:18–32, to its 3:1, though both start at 2:18 (found by Codex).
    @MainActor
    func testTheNextRowAtAVerseIsReportedWhereTheFirstWentNowhere() throws {
        let defaults = UserDefaults.standard
        let linked = defaults.object(forKey: "toolPanelScrollLinked")
        defaults.set(true, forKey: "toolPanelScrollLinked")
        defer {
            if let linked { defaults.set(linked, forKey: "toolPanelScrollLinked") } else { defaults.removeObject(forKey: "toolPanelScrollLinked") }
        }
        let lxx = CommentaryReaderNumbering(translationID: "lxx", versification: .standard(.septuagint))
        let rows: [(verse: Int, end: Int?)] = [(29_002_001, nil), (29_002_018, 29_002_027), (29_002_018, 29_002_032), (29_002_030, nil)]
        let controller = UIKitVerseListController<Int, AnyView>()
        controller.verseMapping = try XCTUnwrap(lxx.verseMapping(book: 29, chapters: 3...3))
        controller.cellContent = { index in
            AnyView(
                Text("Row \(index)")
                    .frame(maxWidth: .infinity, minHeight: 240, alignment: .topLeading)
                    .padding()
            )
        }
        let window = UIWindow(frame: CGRect(x: 0, y: 0, width: 390, height: 700))
        window.windowScene = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first
        window.windowLevel = .alert + 1
        window.rootViewController = controller
        window.makeKeyAndVisible()
        defer { window.isHidden = true }
        controller.view.layoutIfNeeded()
        controller.updateItems(
            rows.enumerated().map { VerseItem(verse: $1.verse, id: "ranged_\($0)", endVerse: $1.end) },
            rawData: Array(rows.indices)
        )
        func settle() { RunLoop.main.run(until: Date().addingTimeInterval(0.6)) }
        settle()
        let list = try XCTUnwrap(controller.view.subviews.compactMap { $0 as? UICollectionView }.first)
        func move(to index: Int) throws {
            let frame = try XCTUnwrap(list.layoutAttributesForItem(at: IndexPath(item: index, section: 0))).frame
            list.setContentOffset(CGPoint(x: 0, y: frame.minY - list.adjustedContentInset.top), animated: false)
            settle()
        }
        let coordinator = ScrollSyncCoordinator.shared
        coordinator.scrollEnded(from: .reader)
        // Brenton's Joel 3, 3:1–5, as its text lays it out.
        coordinator.updateReaderVersePositions(Dictionary(uniqueKeysWithValues: (1...5).map { (29_003_000 + $0, CGFloat($0 * 40)) }))
        defer { coordinator.updateReaderVersePositions([:]) }

        try move(to: 1)
        let before = coordinator.currentVerse
        XCTAssertNotEqual(before, 29_003_001)
        try move(to: 2)
        XCTAssertEqual(coordinator.currentVerse, 29_003_001, "the second row at 2:18 was taken for the first")
        coordinator.scrollEnded(from: .toolPanel)
    }

    /// Where no row is at the reader's verse, the list goes to the row at
    /// the closest preceding verse by verse, not by row order: a Russian
    /// reading of Romans 14–16 shows the English 14, 16 and 15, and its
    /// 14:25, the English 16:26, belongs at 16:25's note, not 15:1's
    /// (found by Codex).
    @MainActor
    func testTheClosestPrecedingRowIsFoundByVerse() throws {
        let russian = CommentaryReaderNumbering(translationID: "rso", versification: .standard(.russianOrthodox))
        let place = russian.place(book: 45, chapters: 14...16)
        XCTAssertEqual(place.shown.map(\.chapter), [14, 16, 15])
        let verses = [45_014_001, 45_016_025, 45_015_001]
        let controller = UIKitVerseListController<Int, AnyView>()
        controller.verseMapping = try XCTUnwrap(russian.verseMapping(book: 45, chapters: 14...16))
        controller.cellContent = { index in
            AnyView(
                Text("Row \(index), verse \(verses[index] % 1_000)")
                    .frame(maxWidth: .infinity, minHeight: 240, alignment: .topLeading)
                    .padding()
            )
        }
        let window = UIWindow(frame: CGRect(x: 0, y: 0, width: 390, height: 700))
        window.windowScene = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first
        window.windowLevel = .alert + 1
        window.rootViewController = controller
        window.makeKeyAndVisible()
        defer { window.isHidden = true }
        controller.view.layoutIfNeeded()
        controller.updateItems(
            verses.enumerated().map { VerseItem(verse: $1, id: "unordered_\($0)_\($1)") },
            rawData: Array(verses.indices)
        )
        RunLoop.main.run(until: Date().addingTimeInterval(0.6))
        XCTAssertEqual(controller.indexAtReadingLine(), 0)
        controller.scrollToVerse(45_014_025)
        RunLoop.main.run(until: Date().addingTimeInterval(0.6))
        XCTAssertEqual(controller.indexAtReadingLine(), 1, "the last row before the verse, not the row at the closest verse")
        ScrollSyncCoordinator.shared.scrollEnded(from: .toolPanel)
    }

    /// A list apart from its reader, as the commentary panel's is on a
    /// note's own page, neither follows the reader's verse nor reports its
    /// own; back with the reader, it does both again.
    @MainActor
    func testAListApartFromItsReaderNeitherFollowsNorLeads() throws {
        let defaults = UserDefaults.standard
        let linked = defaults.object(forKey: "toolPanelScrollLinked")
        defaults.set(true, forKey: "toolPanelScrollLinked")
        defer {
            if let linked { defaults.set(linked, forKey: "toolPanelScrollLinked") } else { defaults.removeObject(forKey: "toolPanelScrollLinked") }
        }
        let verses = [43_001_001, 43_001_005, 43_001_009, 43_001_012, 43_001_014, 43_001_018]
        let controller = UIKitVerseListController<Int, AnyView>()
        controller.cellContent = { index in
            AnyView(
                Text("Row \(index), verse \(verses[index] % 1_000)")
                    .frame(maxWidth: .infinity, minHeight: 240, alignment: .topLeading)
                    .padding()
            )
        }
        let window = UIWindow(frame: CGRect(x: 0, y: 0, width: 390, height: 700))
        window.windowScene = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first
        window.windowLevel = .alert + 1
        window.rootViewController = controller
        window.makeKeyAndVisible()
        defer { window.isHidden = true }
        controller.view.layoutIfNeeded()
        controller.updateItems(
            verses.enumerated().map { VerseItem(verse: $1, id: "apart_\($0)_\($1)") },
            rawData: Array(verses.indices)
        )
        func settle() { RunLoop.main.run(until: Date().addingTimeInterval(0.6)) }
        settle()
        let list = try XCTUnwrap(controller.view.subviews.compactMap { $0 as? UICollectionView }.first)
        /// Drags the list by hand, as far as to put row `index` on the
        /// reading line.
        func move(to index: Int) throws {
            let frame = try XCTUnwrap(list.layoutAttributesForItem(at: IndexPath(item: index, section: 0))).frame
            list.setContentOffset(CGPoint(x: 0, y: frame.minY - list.adjustedContentInset.top), animated: false)
            settle()
        }
        let coordinator = ScrollSyncCoordinator.shared
        coordinator.scrollEnded(from: .reader)
        XCTAssertEqual(controller.indexAtReadingLine(), 0)
        try move(to: 1)
        XCTAssertEqual(coordinator.currentVerse, 43_001_005, "the list with its reader reports its verse")

        controller.syncsWithReader = false
        controller.scrollToVerse(43_001_012)
        settle()
        XCTAssertEqual(controller.indexAtReadingLine(), 1, "the reader's verse moved a list apart from it")
        try move(to: 3)
        XCTAssertEqual(controller.indexAtReadingLine(), 3)
        XCTAssertEqual(coordinator.currentVerse, 43_001_005, "a list apart from its reader reported its verse")

        // With its reader again: both again.
        controller.syncsWithReader = true
        controller.scrollToVerse(43_001_018)
        settle()
        XCTAssertEqual(controller.indexAtReadingLine(), 5)
        try move(to: 2)
        XCTAssertEqual(coordinator.currentVerse, 43_001_009)
        coordinator.scrollEnded(from: .toolPanel)
    }

    /// The window drawn, kept as an attachment and, where the host allows,
    /// as a file under `/tmp/p4y-landing`.
    @MainActor
    private static func keep(_ window: UIWindow, as name: String) {
        let image = UIGraphicsImageRenderer(bounds: window.bounds).image { context in
            window.layer.render(in: context.cgContext)
        }
        guard let data = image.pngData() else { return }
        let folder = URL(fileURLWithPath: "/tmp/p4y-landing", isDirectory: true)
        try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        try? data.write(to: folder.appendingPathComponent("\(name).png"))
    }
}

/// The notes' and commentary's list, told of new rows by SwiftUI while one of
/// those it shows has the focus.
@MainActor
final class VerseListFocusTests: XCTestCase {
    /// Ends the tests when the main thread stops: the app going round in one
    /// update would otherwise hold them for ever.
    final class Watchdog: @unchecked Sendable {
        /// Ticks in a row the main thread hasn't answered. Not the time gone
        /// by: the whole app can be given none for a while.
        private let state = OSAllocatedUnfairLock(initialState: (unanswered: 0, doing: ""))
        private let timer = DispatchSource.makeTimerSource(queue: .global(qos: .userInteractive))

        init() {
            timer.schedule(deadline: .now() + 1, repeating: 1)
            timer.setEventHandler { [state] in
                let now = state.withLock { state in
                    state.unanswered += 1
                    return state
                }
                if now.unanswered > 20 { fatalError("The app froze: \(now.doing)") }
                DispatchQueue.main.async { state.withLock { $0.unanswered = 0 } }
            }
            timer.resume()
        }

        func now(_ doing: String) { state.withLock { $0 = (0, doing) } }
        deinit { timer.cancel() }
    }

    // MARK: The rows

    /// What has the focus in a row, and how it was asked to let it go.
    private final class Field: UITextView {
        /// Told whether that was in SwiftUI's update, or as the list took its
        /// rows in, when it isn't wholly the old one or the new.
        var resigned: ((_ insideUpdate: Bool) -> Void)?
        /// How many times it won't, as WebKit can't be made to at once.
        var refusals = 0
        override func resignFirstResponder() -> Bool {
            resigned?(Thread.callStackSymbols.contains { $0.contains("updateUIViewController") || $0.contains("updateItems") })
            refusals -= 1
            return refusals < 0 && super.resignFirstResponder()
        }
    }

    private struct FieldView: UIViewRepresentable {
        let text: String
        let resigned: (Bool) -> Void
        func makeUIView(context: Context) -> Field { Field() }
        func updateUIView(_ view: Field, context: Context) {
            view.text = text
            view.resigned = resigned
        }
    }

    fileprivate struct Row {
        let id: String
        var words = ""
        var verse: Int { 43_001_000 + Int(id.utf8.first ?? 0) }
    }

    @Observable @MainActor fileprivate final class Rows {
        var rows: [Row] = []
        var list = "a"
        var landing: VerseListLanding?
        @ObservationIgnored var landed: [Int] = []
        @ObservationIgnored var resigned: [Bool] = []
    }

    private struct RowsList: View {
        let rows: Rows
        var body: some View {
            UIKitVerseList(
                items: rows.rows.map { (verse: $0.verse, data: $0) },
                cellContent: { row in
                    FieldView(text: row.id + row.words) { rows.resigned.append($0) }.frame(height: 120)
                },
                listId: rows.list, rowID: \.id, landing: rows.landing, onLanded: { rows.landed.append($0) },
                syncsWithReader: false
            )
        }
    }

    /// The views in sight: a list keeps the cells of rows gone, hidden.
    private func seen<V: UIView>(_ type: V.Type, in view: UIView) -> [V] {
        view.isHidden ? [] : ((view as? V).map { [$0] } ?? []) + view.subviews.flatMap { seen(type, in: $0) }
    }

    private func fields(in view: UIView) -> [Field] { seen(Field.self, in: view) }

    /// Closes a window whatever holds the focus in it: a web view left
    /// holding it turns the next window's down.
    private func close(_ shown: Hosted) {
        shown.window.endEditing(true)
        shown.close()
    }

    /// A row that goes gives the focus up after the update that takes it
    /// away, and before the list changes. One that stays keeps it, wherever
    /// it moves to.
    func testARowThatGoesGivesTheFocusUpAfterTheUpdate() async throws {
        let ways: [(name: String, keeps: Bool, change: (Rows) -> Void)] = [
            ("removed", false, { $0.rows.remove(at: 1) }),
            ("renamed", false, { $0.rows[1] = Row(id: "z") }),
            ("the only one replaced", false, { $0.rows = [Row(id: "z")] }),
            ("another list", false, { $0.list = "b" }),
            ("another removed", true, { $0.rows.remove(at: 2) }),
            ("one put above", true, { $0.rows.insert(Row(id: "z"), at: 0) }),
            ("changed", true, { $0.rows[1].words = " again" })
        ]
        for (name, keeps, change) in ways {
            let rows = Rows()
            rows.rows = ["a", "b", "c"].map { Row(id: $0) }
            let shown = Hosted(RowsList(rows: rows))
            defer { close(shown) }
            try await shown.eventually("the rows, \(name)") { fields(in: shown.window).contains { $0.text == "b" } }
            let field = try XCTUnwrap(fields(in: shown.window).first { $0.text == "b" })
            XCTAssertTrue(field.becomeFirstResponder(), name)
            change(rows)
            try await shown.eventually("the new rows, \(name)") {
                fields(in: shown.window).map(\.text).sorted() == rows.rows.map { $0.id + $0.words }.sorted()
                    && field.isFirstResponder == keeps
            }
            try await Task.sleep(for: .milliseconds(100))
            XCTAssertEqual(rows.resigned, keeps ? [] : [false], name)
        }
    }

    private typealias List = UIKitVerseListController<String, AnyView>

    private func rows(_ ids: [String], _ words: String, drawn: @escaping (String) -> Void = { _ in }) -> List.Rows {
        List.Rows(
            items: ids.enumerated().map { VerseItem(verse: 43_001_001 + $0, id: $1) }, data: ids.map { $0 + words },
            cellContent: { data in
                drawn(data)
                return AnyView(FieldView(text: data) { _ in }.frame(height: 120))
            },
            syncsWithReader: true, verseMapping: nil
        )
    }

    /// A list of three rows, the first with the focus.
    private func focusedList() async throws -> (Hosted, List, Field) {
        let controller = List()
        let shown = Hosted(EmptyView())
        shown.window.rootViewController = controller
        controller.view.layoutIfNeeded()
        controller.landingHold = 0
        controller.update(rows(["a", "b", "c"], "1"), scrollingTo: nil, landing: nil)
        try await shown.eventually("the rows") { fields(in: shown.window).count == 3 }
        let field = try XCTUnwrap(fields(in: shown.window).first { $0.text == "a1" })
        XCTAssertTrue(field.becomeFirstResponder())
        return (shown, controller, field)
    }

    /// While the rows wait, the list is as it was; the newest of two updates
    /// is the one shown, with its own data and the first one's landing.
    func testTheNewestOfTheRowsWaitingAreShownAndLandedOn() async throws {
        let (shown, controller, field) = try await focusedList()
        defer { close(shown) }
        let next = (1...20).map { "n\($0)" }
        var drawn: [String] = [], landed = 0
        controller.update(rows(next, "2") { drawn.append($0) }, scrollingTo: nil, landing: .init(rowID: "n9") { landed += 1 })
        controller.scrollToVerse(43_001_004)
        controller.update(rows(["n0"] + next, "3") { drawn.append($0) }, scrollingTo: nil, landing: nil)
        XCTAssertTrue(field.isFirstResponder)
        XCTAssertEqual(drawn, [])
        XCTAssertEqual(controller.indexAtReadingLine(), 0)
        XCTAssertEqual(landed, 0)

        try await shown.eventually("the landing") { landed == 1 && controller.indexAtReadingLine() == 9 }
        XCTAssertFalse(field.isFirstResponder)
        XCTAssertFalse(drawn.isEmpty)
        XCTAssertTrue(drawn.allSatisfy { $0.hasSuffix("3") }, "\(drawn)")

        // A scroll asked for in between is to the rows on their way. The first
        // of them: a row further down is reached by the heights guessed for
        // those above it, which is only near it.
        let last = try XCTUnwrap(fields(in: shown.window).first { $0.text == "n93" })
        XCTAssertTrue(last.becomeFirstResponder())
        controller.update(rows((1...20).map { "m\($0)" }, "4"), scrollingTo: 43_001_008, landing: nil)
        controller.scrollToVerse(43_001_001)
        try await shown.eventually("the scroll") {
            fields(in: shown.window).contains { $0.text == "m14" } && controller.indexAtReadingLine() == 0
        }
        XCTAssertEqual(landed, 1)
    }

    /// Asked for the next view to take the focus, SwiftUI can draw the list
    /// again there and then. Those rows follow the ones being taken in.
    func testRowsDrawnAsTheFocusGoesFollowThoseBeforeThem() async throws {
        for refusals in [0, 1] {
            let (shown, controller, field) = try await focusedList()
            defer { close(shown) }
            field.refusals = refusals
            var asked = 0
            field.resigned = { [self] _ in
                asked += 1
                controller.update(rows(["x\(asked)"], ""), scrollingTo: nil, landing: nil)
            }
            controller.update(rows(["n"], ""), scrollingTo: nil, landing: nil)
            try await shown.eventually("the last rows") { asked == refusals + 1 && fields(in: shown.window).map(\.text) == ["x\(asked)"] }
        }
    }

    /// A list gone before its next turn takes nothing in, and is let go of.
    func testAListGoneWhileItsRowsWaitIsLetGo() async throws {
        let rows = Rows()
        rows.rows = ["a", "b"].map { Row(id: $0) }
        weak var list: UIViewController?
        do {
            let shown = Hosted(RowsList(rows: rows))
            try await shown.eventually("the rows") { fields(in: shown.window).count == 2 }
            let field = try XCTUnwrap(fields(in: shown.window).first)
            list = sequence(first: field as UIResponder, next: \.next).lazy.compactMap { $0 as? UIViewController }
                .first { "\(type(of: $0))".hasPrefix("UIKitVerseListController") }
            XCTAssertNotNil(list)
            XCTAssertTrue(field.becomeFirstResponder())
            rows.list = "b"
            shown.window.layoutIfNeeded()
            shown.close()
        }
        let deadline = Date().addingTimeInterval(10)
        while list != nil, Date() < deadline { try await Task.sleep(for: .milliseconds(50)) }
        XCTAssertNil(list)
    }

    // MARK: Scrolls asked for with the rows

    /// Takes the focus as it comes into a window, as a note's editor can, and
    /// says what happened to it inside SwiftUI's update.
    private final class Taker: UITextView {
        var takesFocus = false
        var inUpdate: (String) -> Void = { _ in }
        private func check(_ what: String) {
            if VerseListFocusTests.isInUpdate { inUpdate(what) }
        }
        override func didMoveToWindow() {
            super.didMoveToWindow()
            guard window != nil else { return }
            check("\(text ?? "") put in the window")
            if takesFocus { becomeFirstResponder() }
        }
        override func layoutSubviews() {
            super.layoutSubviews()
            check("\(text ?? "") laid out")
        }
        override func becomeFirstResponder() -> Bool {
            check("\(text ?? "") given the focus")
            return super.becomeFirstResponder()
        }
    }

    private struct TakerView: UIViewRepresentable {
        let text: String
        let takesFocus: Bool
        let inUpdate: (String) -> Void
        func makeUIView(context: Context) -> Taker { Taker() }
        func updateUIView(_ view: Taker, context: Context) {
            view.text = text
            view.takesFocus = takesFocus
            view.inUpdate = inUpdate
        }
    }

    nonisolated private static var isInUpdate: Bool {
        Thread.callStackSymbols.contains { $0.contains("updateUIViewController") }
    }

    /// Rows of three heights, each at the verse after the last one's.
    @Observable @MainActor fileprivate final class Asked {
        var ids = (0..<30).map { "a\($0)" }
        var list = "a"
        var landing: VerseListLanding?
        var inset: CGFloat = 0
        /// The row whose view takes the focus.
        var taker = ""
        @ObservationIgnored var landed: [Int] = []
        @ObservationIgnored var inUpdate: [String] = []

        func land(on id: String, serial: Int = 1) {
            landing = ids.firstIndex(of: id).map { VerseListLanding(index: $0, serial: serial) }
        }
    }

    private struct AskedList: View {
        let asked: Asked
        var body: some View {
            UIKitVerseList(
                items: asked.ids.enumerated().map { (verse: 43_001_001 + $0, data: $1) },
                cellContent: { [taker = asked.taker] id in
                    TakerView(text: id, takesFocus: id == taker) { asked.inUpdate.append($0) }
                        .frame(height: 90 + 60 * CGFloat(id.utf8.reduce(0) { $0 + Int($1) } % 3))
                },
                listId: asked.list, rowID: { $0 }, topInset: asked.inset, landing: asked.landing,
                onLanded: { asked.landed.append($0) }
            )
        }
    }

    /// The row at the reading line, by its text.
    private func top(of list: UICollectionView) -> String? {
        let line = list.contentOffset.y + list.adjustedContentInset.top + ScrollSyncCoordinator.readingLineInset
        let cell = list.visibleCells.first { !$0.isHidden && $0.frame.minY <= line && $0.frame.maxY > line }
        return cell.flatMap { seen(Taker.self, in: $0).first?.text ?? fields(in: $0).first?.text }
    }

    /// Puts the reader at a verse, with neither pane scrolling.
    private func putReader(at verse: Int) {
        let sync = ScrollSyncCoordinator.shared
        sync.scrollEnded(from: .toolPanel)
        sync.readerDidScrollToVerse(verse)
        sync.scrollEnded(from: .reader)
    }

    private func withScrollsLinked(_ body: () async throws -> Void) async throws {
        let key = "toolPanelScrollLinked", linked = UserDefaults.standard.object(forKey: key)
        UserDefaults.standard.set(true, forKey: key)
        defer {
            UserDefaults.standard.set(linked, forKey: key)
            ScrollSyncCoordinator.shared.scrollEnded(from: .toolPanel)
        }
        try await body()
    }

    /// The rows an update brings are laid out and scrolled to after it: a row
    /// that takes the focus as it comes into sight would otherwise ask the
    /// views being updated for it, and the app could go round in there for
    /// ever.
    func testNoRowIsLaidOutOrScrolledToInTheUpdateThatAsksForIt() async throws {
        let ways: [(name: String, top: String, landings: [Int], change: (Asked) -> Void)] = [
            ("another list, landed far down at the reader's verse", "b45", [1], {
                ($0.list, $0.ids, $0.taker) = ("b", (0..<50).map { "b\($0)" }, "b45")
                $0.land(on: "b45")
            }),
            ("another list, landed near its top", "b1", [1], {
                ($0.list, $0.ids, $0.taker) = ("b", (0..<50).map { "b\($0)" }, "b1")
                $0.land(on: "b1")
            }),
            ("another list, at the reader's verse", "b45", [], {
                ($0.list, $0.ids, $0.taker) = ("b", (0..<50).map { "b\($0)" }, "b45")
            }),
            ("a row put in and landed on", "new", [1], {
                $0.ids.insert("new", at: 1)
                $0.taker = "new"
                $0.land(on: "new")
            }),
            ("a row far down landed on under a taller bar", "a20", [1], {
                ($0.inset, $0.taker) = (60, "a20")
                $0.land(on: "a20")
            }),
            ("a row in sight drawn otherwise", "a0", [], { $0.taker = "a0" })
        ]
        let watchdog = Watchdog()
        try await withScrollsLinked {
            for (name, row, landings, change) in ways {
                watchdog.now(name)
                putReader(at: 43_001_001)
                let asked = Asked()
                let shown = Hosted(AskedList(asked: asked))
                defer { close(shown) }
                try await shown.eventually("the rows, \(name)") { !seen(Taker.self, in: shown.window).isEmpty }
                let list = try XCTUnwrap(seen(UICollectionView.self, in: shown.window).first)
                try await shown.eventually("the first row, \(name)") { top(of: list) == "a0" }
                let moves = list.observe(\.contentOffset, options: [.old, .new]) { _, change in
                    guard change.oldValue != change.newValue, VerseListFocusTests.isInUpdate else { return }
                    MainActor.assumeIsolated { asked.inUpdate.append("scrolled to \(change.newValue?.y ?? 0)") }
                }
                defer { moves.invalidate() }
                asked.inUpdate = []
                // The reader's verse alone, which would move the list now.
                ScrollSyncCoordinator.shared.registerToolPanel(Deaf.shared)
                putReader(at: 43_001_046)
                change(asked)
                try await shown.eventually("the row, \(name)") { top(of: list) == row && asked.landed == landings }
                try await Task.sleep(for: .milliseconds(200))
                XCTAssertEqual(top(of: list), row, name)
                XCTAssertEqual(asked.landed, landings, name)
                XCTAssertEqual(asked.inUpdate, [], name)
            }
        }
        withExtendedLifetime(watchdog) {}
    }

    /// In the list's place while the reader's verse changes.
    private final class Deaf: ToolPanelScrollable {
        static let shared = Deaf()
        func scrollToVerse(_ verse: Int, animated: Bool) {}
        func readerBeganDragging() {}
    }

    /// Rows drawn for the first time are drawn where the list is to be, not
    /// from their top first.
    func testNewRowsAreFirstDrawnAtTheRowAskedFor() async throws {
        try await withScrollsLinked {
            for landsToo in [false, true] {
                putReader(at: 43_001_001)
                let asked = Asked()
                let shown = Hosted(AskedList(asked: asked))
                defer { close(shown) }
                try await shown.eventually("the rows") { !seen(Taker.self, in: shown.window).isEmpty }
                let list = try XCTUnwrap(seen(UICollectionView.self, in: shown.window).first)
                try await shown.eventually("the first row") { top(of: list) == "a0" }
                var drawn: [String] = []
                let mark = Mark(frame: CGRect(x: 0, y: 0, width: 4, height: 4))
                mark.drawn = { [self] in if let row = top(of: list), drawn.last != row { drawn.append(row) } }
                shown.window.addSubview(mark)
                try await shown.eventually("the mark") { drawn == ["a0"] }

                ScrollSyncCoordinator.shared.registerToolPanel(Deaf.shared)
                putReader(at: 43_001_046)
                (asked.list, asked.ids) = ("b", (0..<50).map { "b\($0)" })
                let row = landsToo ? "b20" : "b45"
                if landsToo { asked.land(on: row) }
                try await shown.eventually("the row") { drawn.last == row }
                try await Task.sleep(for: .milliseconds(200))
                XCTAssertEqual(drawn, ["a0", row])
            }
        }
    }

    /// Drawn with every commit to the screen, once the views are laid out.
    private final class Mark: UIView {
        var drawn: () -> Void = {}
        override func draw(_ rect: CGRect) {
            drawn()
            DispatchQueue.main.async { [weak self] in self?.setNeedsDisplay() }
        }
    }

    /// The list by itself, laid out with rows drawn at one height.
    private func plainList(_ ids: [String], height: CGFloat = 700) async throws -> (Hosted, List) {
        let controller = List(), shown = Hosted(EmptyView())
        shown.window.rootViewController = UIViewController()
        let root = try XCTUnwrap(shown.window.rootViewController)
        root.addChild(controller)
        root.view.addSubview(controller.view)
        controller.view.frame = CGRect(x: 0, y: 0, width: 390, height: height)
        controller.landingHold = 0
        controller.update(rows(ids, ""), scrollingTo: nil, landing: nil)
        if height > 0 { try await shown.eventually("the rows") { !fields(in: shown.window).isEmpty } }
        return (shown, controller)
    }

    /// Until the list is laid out nothing moves; then it is at the newest
    /// landing asked for, found by its id in the newest rows, whatever verse
    /// the reader came to meanwhile. Each is told of once.
    func testTheNewestLandingIsMadeOnceTheListIsLaidOut() async throws {
        try await withScrollsLinked {
            let ids = (0..<20).map { "a\($0)" }
            let (shown, controller) = try await plainList(ids)
            defer { close(shown) }
            var taken: [String] = []
            func landing(_ id: String) -> List.Landing { .init(rowID: id) { taken.append(id) } }
            let next = (0..<20).map { "b\($0)" }
            controller.update(rows(next, ""), scrollingTo: 43_001_016, landing: landing("b4"))
            controller.update(rows(next, ""), scrollingTo: nil, landing: landing("b8"))
            controller.scrollToVerse(43_001_003)
            controller.update(rows(["n0", "n1"] + next, ""), scrollingTo: nil, landing: nil)
            XCTAssertEqual(controller.indexAtReadingLine(), 0)
            XCTAssertEqual(taken, [])
            try await shown.eventually("the landing") { controller.indexAtReadingLine() == 10 }
            try await Task.sleep(for: .milliseconds(200))
            XCTAssertEqual(controller.indexAtReadingLine(), 10)
            XCTAssertEqual(taken, ["b4", "b8"])

            // Of two verses the newest is scrolled to: the first row's, which
            // no guess at the heights above it can miss.
            controller.update(rows(next, ""), scrollingTo: 43_001_006, landing: nil)
            controller.scrollToVerse(43_001_001)
            try await shown.eventually("the verse") { controller.indexAtReadingLine() == 0 }

            // The one asked for has gone by the time the list is laid out.
            controller.update(rows(next, ""), scrollingTo: nil, landing: landing("b9"))
            controller.update(rows(ids, ""), scrollingTo: nil, landing: nil)
            try await shown.eventually("no landing") { taken == ["b4", "b8", "b9"] }
            try await Task.sleep(for: .milliseconds(200))
            XCTAssertEqual(controller.indexAtReadingLine(), 0)
        }
    }

    /// A drag of either pane lets go of a landing: before it is made, and
    /// before the second scroll that puts it right. A drag of the list lets go
    /// of the reader's verse too.
    func testADragLetsALandingGo() async throws {
        let drags: [(String, (List, UICollectionView) -> Void)] = [
            ("the list", { $0.scrollViewWillBeginDragging($1) }), ("the reader", { list, _ in list.readerBeganDragging() })
        ]
        for (name, drag) in drags {
            for isMade in [false, true] {
                let (shown, controller) = try await plainList((0..<20).map { "a\($0)" })
                defer { close(shown) }
                let list = try XCTUnwrap(controller.view.subviews.compactMap { $0 as? UICollectionView }.first)
                controller.update(rows((0..<20).map { "b\($0)" }, ""), scrollingTo: nil, landing: .init(rowID: "b9") {})
                if isMade {
                    controller.view.layoutIfNeeded()
                    XCTAssertGreaterThan(controller.indexAtReadingLine() ?? 0, 0)
                }
                drag(controller, list)
                // Where the finger takes it.
                list.contentOffset.y = -list.adjustedContentInset.top
                try await Task.sleep(for: .milliseconds(300))
                XCTAssertEqual(controller.indexAtReadingLine(), 0, "\(name), made: \(isMade)")
            }
        }

        // A verse waiting to be scrolled to is the reader's, so a drag of the
        // reader keeps it, and a drag of the list lets go of it. Not with the
        // rows it is among still on their way.
        for (name, drag, rowsWait, isKept) in [
            ("the list", drags[0].1, false, false), ("the reader", drags[1].1, false, true),
            ("the list, with rows on their way", drags[0].1, true, true)
        ] {
            let (shown, controller) = try await plainList((0..<20).map { "a\($0)" })
            defer { close(shown) }
            let list = try XCTUnwrap(controller.view.subviews.compactMap { $0 as? UICollectionView }.first)
            // A list not laid out since its first rows starts at the first.
            controller.view.setNeedsLayout()
            controller.view.layoutIfNeeded()
            if rowsWait {
                XCTAssertTrue(try XCTUnwrap(fields(in: shown.window).first { $0.text == "a0" }).becomeFirstResponder())
            }
            controller.update(rows((0..<20).map { "b\($0)" }, ""), scrollingTo: 43_001_013, landing: nil)
            drag(controller, list)
            XCTAssertEqual(controller.indexAtReadingLine(), 0, name)
            if isKept {
                // By the heights guessed for the rows above it, near it.
                try await shown.eventually("the verse, \(name)") { (10...12).contains(controller.indexAtReadingLine() ?? 0) }
            } else {
                try await Task.sleep(for: .milliseconds(300))
                XCTAssertEqual(controller.indexAtReadingLine(), 0, name)
            }
            XCTAssertTrue(fields(in: shown.window).allSatisfy { $0.text.hasPrefix("b") }, name)
        }
    }

    /// The rows are new and the list hasn't moved to the one asked for: the
    /// one in its place isn't the reader's to follow.
    func testAListAboutToMoveReportsNoVerse() async throws {
        try await withScrollsLinked {
            putReader(at: 43_001_001)
            let (shown, controller) = try await plainList((0..<20).map { "a\($0)" })
            defer { close(shown) }
            let list = try XCTUnwrap(controller.view.subviews.compactMap { $0 as? UICollectionView }.first)
            for asksForVerse in [true, false] {
                try await Task.sleep(for: .milliseconds(400))
                putReader(at: 43_001_001)
                controller.update(
                    rows((0..<20).map { "b\($0)\(asksForVerse)" }, ""), scrollingTo: asksForVerse ? 43_001_009 : nil,
                    landing: asksForVerse ? nil : .init(rowID: "b12false") {}
                )
                list.contentOffset.y += 500
                XCTAssertEqual(ScrollSyncCoordinator.shared.currentVerse, 43_001_001)
                // A verse is scrolled to by the heights guessed for the rows
                // above it, which is only near it.
                try await shown.eventually("the scroll") {
                    controller.indexAtReadingLine().map { asksForVerse ? (7...9).contains($0) : $0 == 12 } == true
                }
                XCTAssertEqual(ScrollSyncCoordinator.shared.currentVerse, 43_001_001)
            }
        }
    }

    func testAListWithNoHeightLandsOnceItHasOne() async throws {
        let (shown, controller) = try await plainList((0..<20).map { "a\($0)" }, height: 0)
        defer { close(shown) }
        var taken = 0
        controller.update(rows((0..<20).map { "b\($0)" }, ""), scrollingTo: nil, landing: .init(rowID: "b9") { taken += 1 })
        try await Task.sleep(for: .milliseconds(200))
        XCTAssertEqual(taken, 1)
        controller.view.frame.size.height = 700
        try await shown.eventually("the landing") { controller.indexAtReadingLine() == 9 }
        XCTAssertEqual(taken, 1)
    }

    /// A list gone before it is laid out is let go of. The landing it took is
    /// told of all the same, or the next list would land on a row of its own.
    func testAListGoneBeforeItLandsIsLetGo() async throws {
        weak var list: List?
        var taken = 0
        do {
            let (shown, controller) = try await plainList(["a"])
            list = controller
            controller.update(rows(["b", "c"], ""), scrollingTo: nil, landing: .init(rowID: "c") { taken += 1 })
            controller.view.removeFromSuperview()
            controller.removeFromParent()
            shown.close()
        }
        let deadline = Date().addingTimeInterval(10)
        while list != nil, Date() < deadline { try await Task.sleep(for: .milliseconds(50)) }
        XCTAssertNil(list)
        try await Task.sleep(for: .milliseconds(100))
        XCTAssertEqual(taken, 1)
    }

    /// A list just made starts at its first row, wherever the reader is.
    func testAListJustMadeStartsAtItsFirstRow() async throws {
        try await withScrollsLinked {
            ScrollSyncCoordinator.shared.registerToolPanel(Deaf.shared)
            putReader(at: 43_001_021)
            let asked = Asked()
            let shown = Hosted(AskedList(asked: asked))
            defer { close(shown) }
            try await shown.eventually("the rows") { !seen(Taker.self, in: shown.window).isEmpty }
            try await Task.sleep(for: .milliseconds(200))
            XCTAssertEqual(top(of: try XCTUnwrap(seen(UICollectionView.self, in: shown.window).first)), "a0")
        }
    }

    // MARK: A note open in its editor

    private final class FixtureManager: ModuleSyncManager {
        override func scheduleLibraryPass() async {}
    }

    /// The panel at a chapter of Genesis, with a note asked for there.
    @Observable @MainActor fileprivate final class Notes {
        var chapter = 1
        var asked: Int? = 1_001_003
        @ObservationIgnored let pane = NotesPane()
        @ObservationIgnored let editor = NoteEditorHandle()
        @ObservationIgnored let maximizedEditor = NoteEditorHandle()
        @ObservationIgnored var focus = NoteEditorFocus.shared
        @ObservationIgnored let store: NotesStore
        @ObservationIgnored let highlights: HighlightManager
        init(_ store: NotesStore) { (self.store, highlights) = (store, HighlightManager(database: store.database)) }
    }

    /// The panel itself: what stands round its list decides whether an update
    /// that takes the focus away goes round for ever. A list hosted by itself
    /// never did.
    private struct Panel: View {
        @Bindable var notes: Notes
        let tools: PhoneStudyPane
        var body: some View {
            ToolPanelView(
                verseSource: PhoneVerseSource(), highlightManager: notes.highlights,
                book: 1, chapter: notes.chapter, currentVerse: 1, readerTranslationId: "fixture-focus",
                toolbarsHidden: .constant(false), toolbarsCollapsed: .constant(false),
                requestAddNoteForVerse: $notes.asked, pane: tools,
                notesPane: notes.pane, panelNoteEditor: notes.editor, maximizedNoteEditor: notes.maximizedEditor,
                noteEditorFocus: notes.focus, notesStore: notes.store
            )
            .environment(\.openingNotesModule, .constant("notes"))
        }
    }

    private let chapter = NotesScope(moduleId: "notes", book: 1, chapter: 1)
    private let next = NotesScope(moduleId: "notes", book: 1, chapter: 2)

    /// Opens the note on verse 3 in its editor, types in it, and does
    /// something that takes its row away, some times over. The words must be
    /// in the store afterwards, once, or gone with the note. How the row goes
    /// varies from one time to the next, so tests of that take all ten.
    private func typing(
        _ name: String, others: [NoteSection] = [.verse(5, content: "Five")], isReported: Bool = false,
        keepsWords: Bool = true, rounds: Int = 10, then change: (Hosted, Notes) async throws -> Void
    ) async throws {
        let translation = TipTapPagePool.shared.readerTranslation, catalog = TipTapPagePool.shared.verseCatalog
        TipTapPagePool.shared.readerTranslation = { "fixture-focus" }
        TipTapPagePool.shared.verseCatalog = { _ in #"{"names":{"genesis":1},"abbreviations":{"gen":1},"verses":{"1":[31,25]}}"# }
        defer {
            TipTapPagePool.shared.readerTranslation = translation
            TipTapPagePool.shared.verseCatalog = catalog
        }
        let suite = TemporaryDefaults()
        defer { withExtendedLifetime(suite) {} }
        let tools = PhoneStudyPane(defaults: suite.defaults, aiEnabled: false)
        tools.mode = .notes
        let watchdog = Watchdog()
        let focus = try NoteEditorPageTests.FocusWatch()
        defer { focus.end() }
        for round in 1...rounds {
            watchdog.now("\(name), round \(round) of \(rounds)")
            focus.stacks = []
            TipTapPagePool.shared.forgetDocuments { [chapter] in $0.hasPrefix(chapter.editorKeyPrefix) }
            let database = try UserModulesFixture.empty(in: self)
            try database.saveModule(Module(id: "notes", type: .notes, name: "Study", filePath: "notes.lamp", isEditable: true))
            try database.write { try database.recordClaim(.notes, in: $0) }
            let manager = FixtureManager(database: database)
            await manager.initialConflictLoad?.value
            let store = NotesStore(database: database, manager: manager)
            try await store.saveChapter([.verse(3, content: "Three")] + others, base: [], in: chapter)
            try await store.saveChapter([.verse(1, content: "Next")], base: [], in: next)
            let notes = Notes(store)
            let shown = Hosted(Panel(notes: notes, tools: tools))
            defer { close(shown) }
            try await editing("the editor, \(name)", in: shown)
            notes.editor.run("insertScriptureQuote('Genesis 1:3', 'Just typed')")
            if isReported {
                try await shown.eventually("the words, \(name)") { notes.pane.sections.contains { $0.content.contains("Just typed") } }
            }
            try await change(shown, notes)
            try await shown.eventually("the editor to go, \(name)") { seen(NoteEditorHostView.self, in: shown.window).isEmpty }
            XCTAssertFalse(focus.stacks.isEmpty, "\(name): no focus was let go of")
            XCTAssertEqual(focus.insideUpdates, [], name)
            func stored() async throws -> Int {
                notes.pane.flushNotes(store: store)
                await notes.pane.waitForSaves()
                return try await store.all(moduleId: "notes").filter { $0.content.contains("Just typed") }.count
            }
            if keepsWords {
                try await shown.eventually("the words in the store, \(name)") { try await stored() == 1 }
            } else {
                try await Task.sleep(for: .milliseconds(200))
                let count = try await stored()
                XCTAssertEqual(count, 0, name)
            }
            let all = try await store.all(moduleId: "notes")
            XCTAssertFalse(all.contains { $0.content.contains("Five") && $0.content.contains("Just typed") }, name)
        }
    }

    /// Waits for an editor to have the focus and keep it.
    private func editing(
        _ what: String, in shown: Hosted, after last: NoteEditorHostView? = nil, focus: NoteEditorFocus = .shared
    ) async throws {
        var steady = 0, state = ""
        defer { if steady < 10 { XCTFail("\(what): \(state)") } }
        try await shown.eventually(what) {
            let editors = seen(NoteEditorHostView.self, in: shown.window)
            let editor = editors.first { $0 !== last }
            state = "\(editors.count) editors, the last one's \(last.map(editors.contains) == true ? "still there" : "gone"), "
                + "shows its note \(editor?.isShowingDocument == true), has the keyboard \(editor?.focusedView != nil), "
                + "counted as typed in \(focus.isEditing)"
            // The keyboard is allowed up for a second, which a busy machine can miss.
            if let editor, editor.isShowingDocument, editor.focusedView == nil {
                seen(WKWebView.self, in: editor).first?.becomeFirstResponder()
            }
            let isTyping = editor?.isShowingDocument == true && editor?.focusedView != nil && focus.isEditing
            steady = isTyping ? steady + 1 : 0
            return steady == 10
        }
    }

    private func index(of id: String, in notes: Notes) throws -> Int {
        try XCTUnwrap(notes.pane.sections.firstIndex { $0.id == id })
    }

    func testChangingAnOpenNotesVerses() async throws {
        try await typing("verses changed", isReported: true) { _, notes in
            let index = try index(of: "v3", in: notes)
            notes.pane.sections[index] = notes.pane.sections[index].changingVerses(start: 4, end: 4)
            notes.pane.scheduleSave(store: notes.store)
        }
    }

    func testDeletingAnOpenNote() async throws {
        try await typing("deleted", keepsWords: false) { _, notes in
            notes.pane.deleteSection(at: try index(of: "v3", in: notes))
            notes.pane.scheduleSave(store: notes.store)
        }
    }

    /// The list can make the next note's editor twice over as the row goes.
    /// The one that stays has the caret.
    func testOpeningAnotherNoteAsTheOpenOneIsDeleted() async throws {
        try await typing("deleted, another opened", keepsWords: false) { shown, notes in
            notes.pane.deleteSection(at: try index(of: "v3", in: notes))
            notes.pane.scheduleSave(store: notes.store)
            try await openAnother(shown, notes)
        }
    }

    func testDeletingTheOnlyNoteWhileItIsOpen() async throws {
        try await typing("only note deleted", others: [], keepsWords: false) { _, notes in
            notes.pane.sections.removeAll { $0.id != "v3" }
            notes.pane.deleteSection(at: 0)
            notes.pane.scheduleSave(store: notes.store)
            XCTAssertEqual(notes.pane.sections.map(\.id), ["general"])
        }
    }

    func testLeavingTheChapterWhileTyping() async throws {
        try await typing("chapter left") { shown, notes in
            notes.chapter = 2
            try await shown.eventually("the next chapter") { notes.pane.load.scope == next }
        }
    }

    func testASyncedCopyReplacingAnOpenNote() async throws {
        try await typing("synced copy", isReported: true) { _, notes in
            notes.pane.flushNotes(store: notes.store)
            await notes.pane.waitForSaves()
            // The note is on verse 4 in the copy.
            let saved = notes.pane.load.savedSections
            let moved = saved.map { $0.id == "v3" ? $0.changingVerses(start: 4, end: 4) : $0 }
            try await notes.store.saveChapter(moved, base: saved, in: chapter)
            let copy = try await notes.store.readChapter(chapter)
            XCTAssertTrue(notes.pane.takeInSyncedNotes(copy, for: chapter) {})
        }
    }

    /// The words go to the note they were typed in, not the one opened as it
    /// closes, which takes the same page.
    func testOpeningAnotherNoteWhileTyping() async throws {
        try await typing("another opened") { shown, notes in try await openAnother(shown, notes) }
    }

    /// Opens the note on verse 5, and closes it once its text keeps the focus.
    private func openAnother(_ shown: Hosted, _ notes: Notes) async throws {
        let first = seen(NoteEditorHostView.self, in: shown.window).first
        notes.asked = 1_001_005
        try await editing("the next note", in: shown, after: first)
        notes.editor.run("blur()")
    }

    /// The page still has the note closed last, and its editor is made
    /// before it is laid out. The letter tapped is where the note reads.
    func testATapOnTheNoteClosedLastPutsTheCaretThere() async throws {
        try await typing("tapped", others: [.verse(5, content: "Oscar papa quebec romeo.")], rounds: 1) { shown, notes in
            for tap in 1...6 {
                notes.editor.dismissKeyboard()
                try await shown.eventually("the note to close") { seen(NoteEditorHostView.self, in: shown.window).isEmpty }
                var drawn: UITextView?
                try await shown.eventually("the note to read") {
                    drawn = seen(UITextView.self, in: shown.window).first { $0.text.hasPrefix("Oscar") }
                    return (drawn?.bounds.width ?? 0) > 0
                }
                let read = try XCTUnwrap(drawn), text = read.text as NSString, letter = text.range(of: "omeo").location
                let place = read.layoutManager.boundingRect(
                    forGlyphRange: NSRange(location: read.layoutManager.glyphIndexForCharacter(at: letter), length: 1), in: read.textContainer
                )
                // The cell has the text 12 points in and 10 down.
                notes.editor.focusOnOpen = CGPoint(x: 12 + place.minX + 2, y: 10 + place.midY)
                notes.pane.openNoteID = "v5"
                try await editing("the note, tap \(tap)", in: shown)
                try await Task.sleep(for: .milliseconds(300))
                let page = try XCTUnwrap(seen(WKWebView.self, in: shown.window).first)
                let before = try await page.callAsyncJavaScript("""
                    const caret = getSelection();
                    return caret.anchorNode.textContent.slice(0, caret.anchorOffset);
                    """, in: nil, contentWorld: .page) as? String
                XCTAssertEqual(before, text.substring(to: letter), "tap \(tap)")
            }
            notes.editor.dismissKeyboard()
        }
    }

    /// The list says it is at one note once another has been asked for.
    func testALandingOnAnEarlierNoteLeavesTheNextToShow() {
        let pane = NotesPane()
        pane.open("v3")
        let first = pane.notesShown
        pane.open("v5")
        pane.showed(first)
        XCTAssertEqual(pane.noteToShow, "v5")
        pane.showed(pane.notesShown)
        XCTAssertNil(pane.noteToShow)
    }

    /// Add Note on a verse whose place in the list is out of sight.
    func testANewNoteBelowTheOnesInSightIsOpened() async throws {
        let long = String(repeating: "Words enough to fill the panel. ", count: 20)
        try await typing("below", others: (5...20).map { .verse($0, content: long) }, rounds: 2) { shown, notes in
            notes.editor.dismissKeyboard()
            try await shown.eventually("the note to close") { seen(NoteEditorHostView.self, in: shown.window).isEmpty }
            notes.asked = 1_001_025
            try await editing("the new note", in: shown)
            let editor = try XCTUnwrap(seen(NoteEditorHostView.self, in: shown.window).first)
            XCTAssertTrue(shown.window.bounds.intersects(editor.convert(editor.bounds, to: nil)))
            XCTAssertEqual(notes.pane.openNoteID, "v25")
            notes.editor.dismissKeyboard()
        }
    }

    /// The notes above it were made since the chapter was opened, none of
    /// them loaded from the store, and the list is back at its top.
    func testANewNoteBelowOthersJustMadeIsOpened() async throws {
        let long = String(repeating: "Words enough to fill the panel. ", count: 20)
        try await typing("made here", others: [], rounds: 2) { shown, notes in
            var last = try XCTUnwrap(seen(NoteEditorHostView.self, in: shown.window).first)
            for verse in [5, 11, 16, 18] {
                notes.editor.dismissKeyboard()
                try await shown.eventually("the note above verse \(verse) to close") {
                    seen(NoteEditorHostView.self, in: shown.window).isEmpty
                }
                let list = try XCTUnwrap(seen(UICollectionView.self, in: shown.window).first)
                list.setContentOffset(CGPoint(x: 0, y: -list.adjustedContentInset.top), animated: false)
                notes.asked = 1_001_000 + verse
                try await editing("the new note on verse \(verse)", in: shown, after: last)
                last = try XCTUnwrap(seen(NoteEditorHostView.self, in: shown.window).first)
                XCTAssertTrue(shown.window.bounds.intersects(last.convert(last.bounds, to: nil)), "\(verse)")
                XCTAssertEqual(notes.pane.openNoteID, "v\(verse)")
                notes.editor.run("insertScriptureQuote('Genesis 1:\(verse)', '\(long)')")
                try await shown.eventually("the words on verse \(verse)") {
                    notes.pane.sections.contains { $0.verseStart == verse && $0.content.contains("Words enough") }
                }
            }
            notes.editor.dismissKeyboard()
        }
    }

    /// The panel's editor loses the keyboard to the sheet's, however late it
    /// says so: that isn't the end of typing in the note.
    func testANoteStaysOpenAsTheKeyboardMovesToTheSheet() async throws {
        try await typing("moved", rounds: 2) { shown, notes in
            @MainActor func editors() -> [NoteEditorHostView] { seen(NoteEditorHostView.self, in: shown.window) }
            let first = try XCTUnwrap(editors().first)
            notes.pane.isMaximized = true
            try await shown.eventually("the sheet") {
                shown.window.rootViewController?.presentedViewController?.isBeingPresented == false && editors().count == 2
            }
            notes.maximizedEditor.resumeTyping()
            try await editing("the note in the sheet", in: shown, after: first)
            let page = try XCTUnwrap(seen(WKWebView.self, in: first).first)
            _ = try await page.evaluateJavaScript("document.dispatchEvent(new Event('focusout')); true")
            try await Task.sleep(for: .milliseconds(300))
            XCTAssertEqual(editors().count, 2)
            XCTAssertTrue(NoteEditorFocus.shared.isEditing)

            notes.maximizedEditor.dismissKeyboard()
            try await shown.eventually("the note to close") { editors().isEmpty }
            notes.pane.isMaximized = false
            try await shown.eventually("the sheet to go") { shown.window.rootViewController?.presentedViewController == nil }
        }
    }

    /// The note stays open in both lists, and each list's controls work its
    /// own editor.
    func testTheControlsWorkTheNoteInSightAsTheNotesAreMaximized() async throws {
        try await typing("maximized", rounds: 2) { shown, notes in
            @MainActor func sheet() -> UIViewController? { shown.window.rootViewController?.presentedViewController }
            @MainActor func editor() -> NoteEditorHostView? { sheet().flatMap { seen(NoteEditorHostView.self, in: $0.view).first } }
            @MainActor func holds(_ words: [String]) async throws {
                try await shown.eventually("\(words) in the note") {
                    notes.pane.sections.contains { note in words.allSatisfy(note.content.contains) }
                }
            }
            notes.pane.isMaximized = true
            try await shown.eventually("the note in the sheet") {
                sheet()?.isBeingPresented == false && editor()?.isShowingDocument == true
            }
            try await holds(["Just typed"])
            notes.maximizedEditor.run("insertScriptureQuote('Genesis 1:4', 'Maximized')")
            let page = editor().flatMap { seen(WKWebView.self, in: $0).first }
            let text = try await page?.evaluateJavaScript("window.editorAPI.getContent()") as? String
            XCTAssertEqual(text?.contains("Maximized"), true)
            try await holds(["Just typed", "Maximized"])

            notes.pane.isMaximized = false
            try await shown.eventually("the sheet to go") { sheet() == nil }
            // The note may have closed with the sheet, whose editor had the
            // focus: opened again, it has the words of both.
            try await shown.eventually("the note to close") {
                notes.editor.dismissKeyboard()
                return seen(NoteEditorHostView.self, in: shown.window).isEmpty
            }
            notes.asked = 1_001_003
            try await editing("the note in the panel", in: shown)
            notes.editor.run("insertScriptureQuote('Genesis 1:5', 'Minimized')")
            try await holds(["Just typed", "Maximized", "Minimized"])
            notes.editor.dismissKeyboard()
        }
    }

    /// The second window goes straight from one note to the one changed in the
    /// first, never free to read the chapter again: the note keeps both texts.
    func testGoingFromAnOpenNoteToOneAnotherWindowHasChanged() async throws {
        try await typingInTwoWindows { shown, notes, other, others in
            others.asked = 1_001_005
            try await editing("another note in the other window", in: other, focus: others.focus)
            let first = seen(NoteEditorHostView.self, in: other.window).first
            notes.editor.run("insertScriptureQuote('Genesis 1:4', 'First window')")
            notes.editor.dismissKeyboard()
            @MainActor func stored(_ words: [String]) async throws -> Bool {
                try await notes.store.all(moduleId: "notes").contains { note in words.allSatisfy(note.content.contains) }
            }
            try await shown.eventually("the first window's words in the store") { try await stored(["Just typed", "First window"]) }

            others.asked = 1_001_003
            try await editing("the note in the other window", in: other, after: first, focus: others.focus)
            others.editor.run("insertScriptureQuote('Genesis 1:5', 'Second window')")
            others.editor.dismissKeyboard()
            try await other.eventually("the words of both windows") {
                try await stored(["Just typed", "First window", "Second window"])
            }
        }
    }

    private func typingInTwoWindows(_ change: (Hosted, Notes, Hosted, Notes) async throws -> Void) async throws {
        try await typing("another window", rounds: 2) { shown, notes in
            let suite = TemporaryDefaults()
            defer { withExtendedLifetime(suite) {} }
            let tools = PhoneStudyPane(defaults: suite.defaults, aiEnabled: false)
            tools.mode = .notes
            let others = Notes(notes.store)
            others.asked = nil
            others.focus = NoteEditorFocus()
            let other = Hosted(Panel(notes: others, tools: tools))
            defer { close(other) }
            try await other.eventually("the other window's notes") {
                others.pane.sections.contains { $0.content.contains("Three") }
            }
            try await change(shown, notes, other, others)
        }
    }

    /// One note open in both windows, and closed in the first.
    func testClosingANoteLeavesItOpenInAnotherWindow() async throws {
        try await typingInTwoWindows { shown, notes, other, others in
            others.asked = 1_001_003
            try await editing("the note in the other window", in: other, focus: others.focus)
            notes.editor.resumeTyping()
            try await editing("the note in the first window", in: shown)
            notes.editor.dismissKeyboard()
            try await shown.eventually("the note to close") { seen(NoteEditorHostView.self, in: shown.window).isEmpty }
            XCTAssertEqual(others.pane.openNoteID, "v3")
            XCTAssertEqual(seen(NoteEditorHostView.self, in: other.window).count, 1)
            others.editor.dismissKeyboard()
        }
    }

    /// Typing in Chat, or in its pairing code, takes the space above the
    /// keyboard in the window it is in, and in no other.
    func testTypingInChatReachesItsOwnWindow() async throws {
        let demo = UserDefaults.standard.string(forKey: "AgentRemoteDemo")
        defer {
            UserDefaults.standard.set(demo, forKey: "AgentRemoteDemo")
            NotificationCenter.default.post(name: .userDatabaseDidChange, object: nil)
        }
        for name in ["chat", "pair"] {
            UserDefaults.standard.set(name, forKey: "AgentRemoteDemo")
            NotificationCenter.default.post(name: .userDatabaseDidChange, object: nil)
            let suite = TemporaryDefaults()
            defer { withExtendedLifetime(suite) {} }
            let tools = PhoneStudyPane(defaults: suite.defaults, aiEnabled: true)
            tools.showChat()
            let database = try await UserModulesFixture.claimed(in: self)
            let notes = Notes(NotesStore(database: database, manager: FixtureManager(database: database)))
            (notes.asked, notes.focus) = (nil, NoteEditorFocus())
            let shown = Hosted(Panel(notes: notes, tools: tools))
            defer { close(shown) }
            func field() -> UIView? {
                seen(UITextField.self, in: shown.window).first ?? seen(UITextView.self, in: shown.window).first { $0.isEditable }
            }
            try await shown.eventually("the field, \(name)") { field() != nil }
            XCTAssertFalse(notes.focus.isEditing)
            field()?.becomeFirstResponder()
            try await shown.eventually("typing there, \(name)") { notes.focus.isEditing }
            XCTAssertFalse(NoteEditorFocus.shared.isEditing, name)
            field()?.resignFirstResponder()
            try await shown.eventually("no typing there, \(name)") { !notes.focus.isEditing }
        }
    }

    /// Two windows on one chapter: a note typed in and closed in the first
    /// is typed in again in the second, which had read the chapter before.
    func testTypingInANoteAnotherWindowHasChanged() async throws {
        try await typingInTwoWindows { shown, notes, other, others in
            notes.editor.run("insertScriptureQuote('Genesis 1:4', 'First window')")
            notes.editor.dismissKeyboard()
            try await other.eventually("the first window's words") {
                others.pane.sections.contains { $0.content.contains("Just typed") && $0.content.contains("First window") }
            }
            others.asked = 1_001_003
            try await editing("the note in the other window", in: other, focus: others.focus)
            others.editor.run("insertScriptureQuote('Genesis 1:5', 'Second window')")
            others.editor.dismissKeyboard()
            try await shown.eventually("the words of both windows") {
                let stored = try await notes.store.all(moduleId: "notes").map(\.content)
                return [stored, notes.pane.sections.map(\.content)].allSatisfy { notes in
                    notes.contains { note in ["Just typed", "First window", "Second window"].allSatisfy(note.contains) }
                }
            }
        }
    }

    /// The row stays, drawn again without the editor.
    func testClosingAnOpenNote() async throws {
        try await typing("closed") { _, notes in notes.editor.run("blur()") }
    }
}

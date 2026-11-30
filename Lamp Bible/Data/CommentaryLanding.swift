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

/// A row of the commentary panel the note sheet's arrow asked it to scroll
/// to: the note's unit, by its stored id, in its series' volume of a book.
/// Each arrow tap is a landing of its own, made once.
struct CommentaryLanding: Equatable {
    /// The series the panel shows it in (`selectedCommentarySeries`).
    let series: String
    let bookNumber: Int
    /// The unit's `unitID`, as core's `LinkedRow.id` is.
    let unitID: String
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
/// rows for it publish. One for the app: the arrow closes its sheet and
/// moves the reader, whose panel (or a new reader's) takes it from here.
@MainActor
final class CommentaryLandings: ObservableObject {
    static let shared = CommentaryLandings()

    @Published private(set) var pending: CommentaryLanding?
    private var serial = 0

    init() {}

    /// Asks the panel to land on `unitID`, in place of any landing still
    /// waiting.
    func land(series: String, bookNumber: Int, unitID: String, now: Date = Date()) {
        serial += 1
        pending = CommentaryLanding(series: series, bookNumber: bookNumber, unitID: unitID, serial: serial, asked: now)
    }

    /// The landing made, or given up: it is not made again.
    func done(_ serial: Int) {
        guard pending?.serial == serial else { return }
        pending = nil
    }
}

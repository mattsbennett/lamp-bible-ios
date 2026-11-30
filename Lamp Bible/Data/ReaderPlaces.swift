//
//  ReaderPlaces.swift
//  Lamp Bible
//

import Foundation
import LampModuleKit

/// Where a passage Lamp names opens in a translation: core's one rule,
/// `LampVersification.readerOpens`, asked of an installed translation.
///
/// Lamp names a passage in the English scheme: a commentary's citations, its
/// notes' passages, a verse link naming no translation. A link naming its
/// translation gives that translation's own numbering and opens unmapped, so
/// it never comes here.
enum ReaderPlaces {
    /// Where `reference` through `end`, in the English scheme, opens in the
    /// translation `translationID`. Reads the database, so never on main.
    ///
    /// nil where the translation isn't installed, or has no verse there:
    /// the reader stays where it is rather than opening something else.
    nonisolated static func opens(
        _ reference: Int,
        through end: Int? = nil,
        in translationID: String,
        database: TranslationDatabase = .shared
    ) -> LampVersification.ReaderPlace? {
        let id = database.held(translationID)
        guard let translation = try? database.getTranslation(id: id) else { return nil }
        return LampVersification.readerOpens(
            reference,
            through: end,
            in: database.versification(of: translation),
            // One question: is there a row. A failed read is no row.
            holds: { (try? database.verseExists(translationId: translation.id, ref: $0)) ?? false }
        )
    }

    /// The verses a preview reads for a passage: where `opens` puts it when
    /// Lamp names it, else the passage as given, in the translation's own
    /// numbering. nil where a passage Lamp names has nowhere to open.
    nonisolated static func shown(
        _ reference: Int,
        through end: Int?,
        in translationID: String,
        namedByLamp: Bool,
        database: TranslationDatabase = .shared
    ) -> LampVersification.ReaderPlace? {
        guard namedByLamp else { return LampVersification.ReaderPlace(start: reference, end: end) }
        return opens(reference, through: end, in: translationID, database: database)
    }
}

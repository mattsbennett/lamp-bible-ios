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
    /// the reader stays where it is rather than opening something else. A
    /// verse its numbering has but its rows don't, as an Old Testament verse
    /// in a New Testament alone, is no verse there.
    ///
    /// An end on verse 900 or above is the chapter's end, as a link to a
    /// whole chapter names it (`43003999`), not a verse to map.
    ///
    /// With `sourceTranslationID`, the passage is in that translation's own
    /// numbering instead: a verse one translation shows, opened in another
    /// (core's `readerOpens(_:through:from:in:holds:)`). nil where the source
    /// isn't installed.
    nonisolated static func opens(
        _ reference: Int,
        through end: Int? = nil,
        from sourceTranslationID: String? = nil,
        in translationID: String,
        database: TranslationDatabase = .shared
    ) -> LampVersification.ReaderPlace? {
        let id = database.held(translationID)
        guard let translation = try? database.getTranslation(id: id) else { return nil }
        var source = LampVersification.standard(.english)
        if let sourceTranslationID {
            guard let from = try? database.getTranslation(id: database.held(sourceTranslationID)) else { return nil }
            source = database.versification(of: from)
        }
        // One question: is there a row. A failed read is no row.
        let holds = { (try? database.verseExists(translationId: translation.id, ref: $0)) ?? false }
        guard let place = LampVersification.readerOpens(
            reference,
            through: end.map { chapterEnd($0, in: source) },
            from: source,
            in: database.versification(of: translation),
            holds: holds
        ), holds(place.start) else {
            return nil
        }
        return place
    }

    /// `end`, or for a chapter's-end sentinel the chapter's last verse in
    /// `scheme`, the numbering the passage is named in, where it has the
    /// chapter.
    nonisolated static func chapterEnd(
        _ end: Int, in scheme: LampVersification = .standard(.english)
    ) -> Int {
        guard end % 1_000 >= 900, let last = scheme.lastVerse(ofChapterOf: end) else { return end }
        return end - end % 1_000 + last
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

/// A verse as the translation it was shown in numbers it: where a jump into
/// the reader starts from. A Strong's analysis row's verse is in its
/// translation's numbering; a Septuagint row's is in the Hebrew text's.
struct ReaderSource: Equatable, Hashable, Sendable {
    let reference: Int
    let translationID: String
}

/// A host's reader, which a verse shown elsewhere opens in: the translation
/// it shows, which only the host knows (standalone Search opens its own
/// reader in the search's translation, the panel's window shows its own),
/// and how the host goes there. A verse is mapped into it from the
/// numbering it was shown in before the host offers to open it.
struct ReaderDestination {
    /// The translation the host's reader shows.
    let translationID: String
    /// Opens the host's reader at a verse in that translation's numbering.
    let open: (Int) -> Void

    /// Where `source` opens in the reader showing `translationID`, in its
    /// numbering: core's `readerOpens` from the source translation's own
    /// numbering, so a psalm's title the source keeps as verse 0 opens at
    /// verse 1 in a reader keeping it as a heading, and a verse in the
    /// Hebrew's numbering at its counterpart. nil where it has nowhere to
    /// go there. Reads the database, so off the main actor.
    ///
    /// In the translation it was shown in, the verse itself wherever that
    /// translation holds its row, though its declared scheme may not number
    /// it (the bundled Septuagint's Proverbs 24:35): shown there, it is
    /// there to open (found by Codex).
    @concurrent nonisolated static func start(
        of source: ReaderSource, in translationID: String, database: TranslationDatabase = .shared
    ) async -> Int? {
        if database.held(source.translationID) == database.held(translationID),
           (try? database.verseExists(translationId: database.held(translationID), ref: source.reference)) == true {
            return source.reference
        }
        let place = ReaderPlaces.opens(source.reference, from: source.translationID, in: translationID, database: database)
        return place?.start
    }
}

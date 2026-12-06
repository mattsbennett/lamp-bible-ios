//
//  ModuleTextLink.swift
//  Lamp Bible
//
//  What a link tapped in a module's text opens (P4 of core's RichModulesPlan
//  step 6.7): one reading, for the book reader, its footnote sheet and a
//  commentary unit's blocks alike.
//

import Foundation
import LampCore

/// A link tapped in a module's text, read once: a view decides how to show
/// it, but not what it is. Built from the URL alone, through core's
/// `LampApplicationLink`; it reads nothing.
///
/// Only a link that isn't Lamp's own leaves the app (`web`): a `lampbible`
/// link no view here opens, or that doesn't read, is `nothing`, and handled.
enum ModuleTextLink: Equatable, Sendable {
    /// A marker's link to one of the text's notes, by the note's id.
    case footnote(String)
    /// A passage, and the translation the link names, as written: a view
    /// takes it as installed (`TranslationDatabase.held`) when it opens it.
    case passage(reference: Int, endReference: Int?, translationID: String?)
    case strongs(String)
    /// A place in a book: the book, a section, a block.
    case bookPlace(BookPlaceLink)
    /// A place in a commentary, as core's link names it, whole: a note on a
    /// passage (`.commentaryPassage`), or a section of a volume's front
    /// matter (`.commentaryFrontMatter`). `CommentaryLinkRead` finds where
    /// it opens, from the link itself, as core's resolver takes it.
    case commentaryPlace(LampApplicationLink)
    /// One of the person's writings.
    case writing(id: String)
    /// One of Lamp's own links that opens nothing from a module's text: a
    /// section of the app, the reader with no place, one that doesn't read.
    /// Handled, so it never goes to the system.
    case nothing
    /// A link that isn't Lamp's: the system opens it.
    case web(URL)

    init(_ url: URL) {
        guard LampApplicationLink.isLampLink(url) else {
            self = .web(url)
            return
        }
        if let id = BookTextStyler.footnoteID(in: url) {
            self = .footnote(id)
            return
        }
        // Only a book route goes to core's parser this way: the styler asks
        // `BookPlaceLink` of every link as it prepares a section.
        if let place = BookPlaceLink(url: url) {
            self = .bookPlace(place)
            return
        }
        guard let link = LampApplicationLink(url: url) else {
            self = .nothing
            return
        }
        switch link {
        case .verse(let reference, let endReference, let translationID):
            self = .passage(reference: reference, endReference: endReference, translationID: translationID)
        case .reading(let reference, let endReference, _):
            self = .passage(reference: reference, endReference: endReference, translationID: nil)
        case .reader(let reference?, let translationID):
            self = .passage(reference: reference, endReference: nil, translationID: translationID)
        case .strongs(let key):
            self = .strongs(key)
        case .commentaryPassage, .commentaryFrontMatter:
            self = .commentaryPlace(link)
        case .writing(let id):
            self = .writing(id: id)
        case .book, .reader(nil, _), .section, .moduleFile, .dataFile:
            self = .nothing
        case .dictionaryEntry:
            // A dictionary article's link to another (core's lexicon 3.1,
            // `LexiconArticlesPlan.md`): opened once the phone draws
            // articles (P3). Until then nothing opens, as on a build that
            // predates it.
            self = .nothing
        }
    }

    /// The passage of a commentary place on one, which a view that opens no
    /// note opens in its place: nil for any other link, and for front
    /// matter, which has none.
    var commentaryPassage: (reference: Int, endReference: Int?)? {
        guard case .commentaryPlace(.commentaryPassage(_, let reference, let endReference, _, _, _)) = self else { return nil }
        return (reference, endReference)
    }
}

import Foundation
import LampCore
import LampModuleKit

/// A place in a book a link opens: the book, a section in it by the ID the
/// book declares, and a block in that section by its own `id`, its block id.
///
/// A block id is not a reading position's `anchor`, which is a block's
/// opening words (`LampBookReadingPosition`).
struct BookPlaceLink: Hashable, Sendable {
    /// The book's module ID; nil for the book the link is in.
    let moduleID: String?
    /// The section's declared ID (`BookSection.sectionId`), never its row ID.
    let sectionID: String?
    let blockID: String?

    /// A `lampbible://book?…` link, as `BookTextStyler` writes one for a
    /// link's target in a book.
    init?(url: URL) {
        // Only a book route goes to core's parser: the styler asks this of
        // every link in a section as it prepares it, and a malformed
        // scripture address could trap there before anything was tapped.
        // Found by Codex. The route is read as core reads it.
        guard url.scheme?.lowercased() == "lampbible",
              let route = (url.host?.isEmpty == false ? url.host : url.pathComponents.dropFirst().first)?.lowercased(),
              route == "book" || route == "books",
              case .book(let moduleID, let sectionID, let blockID)? = LampApplicationLink(url: url) else {
            return nil
        }
        self.moduleID = moduleID
        self.sectionID = sectionID
        self.blockID = blockID
    }

    init(moduleID: String?, sectionID: String?, blockID: String?) {
        self.moduleID = moduleID
        self.sectionID = sectionID
        self.blockID = blockID
    }
}

/// A section's two IDs, without its text: the row ID the reader selects by
/// (`BookSection.id`) and the ID the book declares, which links name.
struct BookSectionKey: Equatable, Sendable {
    let id: String
    let sectionId: String

    init(id: String, sectionId: String) {
        self.id = id
        self.sectionId = sectionId
    }

    init(_ section: BookSection) {
        self.init(id: section.id, sectionId: section.sectionId)
    }
}

/// Where a place link lands in a book as installed.
enum BookPlaceResolution: Equatable {
    /// The book, as it opens on its own: the link names no section.
    case book
    /// The section's row, and the block id to scroll to in it.
    case section(rowID: String, blockID: String?)
    /// The book is installed, but its copy has no section by that ID.
    case missingSection
    case missingBook
}

/// What the reader says when a link's place isn't here, rather than
/// opening somewhere else or nothing.
struct BookPlaceAlert: Equatable {
    let title: String
    let message: String

    static let missingBook = BookPlaceAlert(
        title: "Book Not Installed",
        message: "The book this link goes to isn't in your library."
    )

    static func missingSection(in bookTitle: String) -> BookPlaceAlert {
        BookPlaceAlert(title: "Section Not Found", message: "This section isn't in the installed copy of \(bookTitle).")
    }
}

/// Finding a link's section and block in a book as the reader holds it.
enum BookPlaces {
    /// Where `place` lands in a book whose sections are `sections`, or nil
    /// for a book that isn't installed. A section is found by the ID the
    /// book declares, never by its row ID.
    static func resolve(_ place: BookPlaceLink, in sections: [BookSectionKey]?) -> BookPlaceResolution {
        guard let sections else { return .missingBook }
        guard let sectionID = place.sectionID else { return .book }
        guard let row = sections.first(where: { $0.sectionId == sectionID }) else { return .missingSection }
        return .section(rowID: row.id, blockID: place.blockID)
    }

    /// Each block id in a section, by where the reader lands for it: its
    /// block, or for a block inside a figure, the figure and which of its
    /// children it is. Where two blocks share an id, the first.
    static func anchorByID(_ blocks: [BookContentBlock]) -> [String: BookBlockAnchor] {
        var anchorByID: [String: BookBlockAnchor] = [:]
        for (index, block) in blocks.enumerated() {
            if let id = block.id, anchorByID[id] == nil {
                anchorByID[id] = BookBlockAnchor(block: index, child: nil)
            }
            for (child, inner) in block.children.enumerated() {
                guard let id = inner.id, anchorByID[id] == nil else { continue }
                anchorByID[id] = BookBlockAnchor(block: index, child: child)
            }
        }
        return anchorByID
    }
}

/// Where a link lands in a section: a block, and for one of a figure's
/// children, which. The reader's place is kept by `block`, the figure being
/// one of the section's blocks; the scroll goes on to the child, so that a
/// link to a tall figure's last part doesn't leave it off screen. Landing at
/// the figure alone did. Found by Codex.
struct BookBlockAnchor: Hashable, Sendable {
    /// The section's block, or -1 for its heading.
    let block: Int
    /// Which of the block's children, for a figure's.
    let child: Int?

    static let top = BookBlockAnchor(block: -1, child: nil)
}

/// The id a figure's child is drawn with, for the reader to scroll on to it.
/// Apart from a block's `Int` id, which alone marks the reader's place.
struct BookChildScrollID: Hashable {
    let block: Int
    let child: Int
}

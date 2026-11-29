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
        guard case .book(let moduleID, let sectionID, let blockID)? = LampApplicationLink(url: url) else {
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

/// Finding a link's section and block in a book as the reader holds it.
enum BookPlaces {
    /// The row ID (`BookSection.id`, which the reader selects by) of the
    /// section a link names by its declared ID, or nil if the book has none.
    static func sectionRowID(forSectionID sectionID: String, in sections: [BookSection]) -> String? {
        sections.first { $0.sectionId == sectionID }?.id
    }

    /// Each block id in a section, by the index of the block the reader
    /// scrolls to: a block's own, or for a block inside a figure, the
    /// figure's, which the reader draws as one block. Where two blocks share
    /// an id, the first.
    static func blockIndexByID(_ blocks: [BookContentBlock]) -> [String: Int] {
        var indexByID: [String: Int] = [:]
        for (index, block) in blocks.enumerated() {
            for id in [block.id] + block.children.map(\.id) {
                guard let id, indexByID[id] == nil else { continue }
                indexByID[id] = index
            }
        }
        return indexByID
    }
}

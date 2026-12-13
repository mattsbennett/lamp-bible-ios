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
    /// Its id is compared by its bytes (`LampExactID`), as SQLite stores
    /// it: two sections whose ids differ only in their Unicode form are two.
    static func resolve(_ place: BookPlaceLink, in sections: [BookSectionKey]?) -> BookPlaceResolution {
        guard let sections else { return .missingBook }
        guard let sectionID = place.sectionID else { return .book }
        guard let row = sections.first(where: { LampExactID.same($0.sectionId, sectionID) }) else { return .missingSection }
        return .section(rowID: row.id, blockID: place.blockID)
    }

    /// Where a link to `blockID` lands among a section's blocks: core's one
    /// walk over block ids (`LampBlockAnchor.find`), by their bytes; the
    /// section's heading for none, or for a block that isn't there.
    static func anchor(of blockID: String?, in blocks: [BookContentBlock]) -> LampBlockAnchor {
        blockID.flatMap { LampBlockAnchor.find($0, in: blocks) } ?? .top
    }

    /// The book a place names, where it names one other than the book
    /// `moduleID`, compared by bytes; nil for a place in that book.
    static func otherBook(of place: BookPlaceLink, from moduleID: String) -> String? {
        guard let other = place.moduleID, !LampExactID.same(other, moduleID) else { return nil }
        return other
    }

    /// Another book's title and its sections' IDs, without their text, or
    /// nil if it isn't installed: looked up where the reader reads a book,
    /// the user's library first. Reads, so off the main actor; awaited from
    /// a view's task, cancelling it stops the read between its steps.
    @concurrent nonisolated static func readPlaceBook(
        moduleID: String, user: ModuleDatabase = .shared, bundled: BundledModuleDatabase = .shared
    ) async throws -> BookPlaceBook? {
        let reads = user.books
        do {
            if let book = try reads.getBookModule(id: moduleID) {
                try Task.checkCancellation()
                let keys = try reads.getBookSectionKeys(moduleId: moduleID)
                try Task.checkCancellation()
                return BookPlaceBook(title: book.title, sections: keys)
            }
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            // An unreadable user copy can still have a bundled counterpart.
        }
        try Task.checkCancellation()
        if let book = try? bundled.getBookModule(id: moduleID) {
            try Task.checkCancellation()
            let keys = (try? bundled.getBookSectionKeys(moduleId: moduleID)) ?? []
            try Task.checkCancellation()
            return BookPlaceBook(title: book.title, sections: keys)
        }
        return nil
    }

    /// What a link to `place` in the book `moduleID`, read as `found`,
    /// opens: the book at the place, or P1's alert for a book or section
    /// that isn't here.
    static func opening(of place: BookPlaceLink, moduleID: String, in found: BookPlaceBook?) -> BookPlaceOpening {
        switch resolve(place, in: found?.sections) {
        case .missingBook:
            return .alert(.missingBook)
        case .missingSection:
            return .alert(.missingSection(in: found?.title ?? ""))
        case .book, .section:
            return .book(BookLinkedBook(moduleID: moduleID, place: place))
        }
    }
}

/// Another book's title and its sections' keys, as a link checks its place.
struct BookPlaceBook: Sendable {
    let title: String
    let sections: [BookSectionKey]
}

/// Another book a link opens, over the view it was tapped in, as the
/// library opens a book.
struct BookLinkedBook: Identifiable, Equatable {
    let moduleID: String
    let place: BookPlaceLink
    var id: String { moduleID }
}

/// What a link to a place in another book opens.
enum BookPlaceOpening: Equatable {
    case book(BookLinkedBook)
    case alert(BookPlaceAlert)
}

/// Opens a place in another book a view was tapped on: reads the book off
/// the main actor and hands what it opens back here. A later tap, or
/// `cancel()`, supersedes a read still running, which then hands nothing
/// back.
@MainActor
final class BookPlaceOpener {
    private var request = 0
    private(set) var task: Task<Void, Never>?

    /// Reads the book `place` names and gives what it opens to `present`,
    /// unless asked again first. A place naming no book names none here.
    func open(_ place: BookPlaceLink, present: @escaping @MainActor (BookPlaceOpening) -> Void) {
        request += 1
        let request = request
        task?.cancel()
        guard let moduleID = place.moduleID else {
            task = nil
            present(.alert(.missingBook))
            return
        }
        task = Task { [weak self] in
            guard !Task.isCancelled else { return }
            // Throws only when cancelled, which is never "not installed".
            let found: BookPlaceBook?
            do { found = try await BookPlaces.readPlaceBook(moduleID: moduleID) } catch { return }
            guard let self, !Task.isCancelled, request == self.request else { return }
            self.task = nil
            present(BookPlaces.opening(of: place, moduleID: moduleID, in: found))
        }
    }

    func cancel() {
        request += 1
        task?.cancel()
        task = nil
    }
}

extension LampBlockAnchor {
    /// A section's heading, above its blocks.
    static let top = LampBlockAnchor(block: -1)
}

/// The id a figure's child is drawn with, for the reader to scroll on to it.
/// Apart from a block's `Int` id, which alone marks the reader's place.
struct BookChildScrollID: Hashable {
    let block: Int
    let child: Int
}

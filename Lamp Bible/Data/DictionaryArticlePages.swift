import Foundation
import LampCore
import LampModuleKit

/// A requested address. Only core turns the printed anchor into a block and child.
struct DictionaryArticlePlace: Hashable, Identifiable, Sendable {
    let moduleID: LampExactID
    let key: LampExactID
    let anchor: LampExactID?

    var id: Self { self }

    init?(_ link: LampApplicationLink) {
        guard case let .dictionaryEntry(moduleID, key, anchor) = link else { return nil }
        self.moduleID = LampExactID(moduleID)
        self.key = LampExactID(key)
        self.anchor = anchor.map(LampExactID.init)
    }

    var link: LampApplicationLink {
        .dictionaryEntry(moduleID: moduleID.string, key: key.string, anchor: anchor?.string)
    }
}

struct DictionaryArticlePage: Sendable {
    let entry: LampDictionaryResult
    let title: String
    let document: BookSectionDocument?
    let anchor: LampBlockAnchor?
    let mediaByID: [String: MediaReference]
    let mediaLookup: ModuleMediaLookup
}

enum DictionaryArticlePages {
    // The phone opens articles and entry links only from the user's database.
    // The bundle has no articles, so a book link to a bundled lexicon entry
    // opens its web address if supplied, or does nothing.
    /// Check at tap time, without laying out the article or reading on the main actor.
    @concurrent nonisolated static func contains(_ place: DictionaryArticlePlace, user: ModuleDatabase?) async throws -> Bool {
        try Task.checkCancellation()
        return try (user ?? .shared).dictionaries.resolveDictionaryLink(place) != nil
    }

    @concurrent nonisolated static func read(
        _ place: DictionaryArticlePlace, fontSize: Double, user: ModuleDatabase
    ) async throws -> DictionaryArticlePage? {
        try Task.checkCancellation()
        let reads = user.dictionaries
        guard let found = try reads.resolveDictionaryLink(place) else { return nil }
        try Task.checkCancellation()
        let document = found.article.map {
            BookSectionDocument(
                sectionID: found.entry.key, blocks: $0.blocks, footnoteNumbers: [:],
                fontSize: fontSize, moduleID: found.entry.moduleID, containingKind: "dictionary"
            )
        }
        try Task.checkCancellation()
        var mediaByID: [String: MediaReference] = [:]
        for item in found.article?.media ?? [] {
            try Task.checkCancellation()
            // Only plain IDs can name pictures. Keep a malformed Unicode
            // spelling from shadowing an ASCII ID in the block renderer.
            guard item.id.utf8.allSatisfy({ $0 < 128 }), mediaByID[item.id] == nil else { continue }
            mediaByID[item.id] = MediaReference(item)
        }
        // Like CommentaryMedia.read, this checks only installed IDs. On a case-insensitive
        // volume a new dictionary can show a removed one's pictures if only the ID's case differs.
        let folders = mediaByID.isEmpty ? nil : ModuleMediaStorage(documentsURL: user.documentsURL).dictionaryFolders(
            for: found.entry.moduleID, among: try reads.dictionaryIDs()
        )
        try Task.checkCancellation()
        return DictionaryArticlePage(
            entry: found.entry, title: found.article?.summary.title ?? found.entry.lemma,
            document: document, anchor: found.anchor,
            mediaByID: mediaByID, mediaLookup: .dictionary(folders)
        )
    }

    @concurrent nonisolated static func browse(
        moduleID: String, after: LampDictionaryReader.BrowseCursor?, user: ModuleDatabase
    ) async throws -> LampDictionaryReader.BrowsePage? {
        try user.dictionaries.browse(moduleID: moduleID, after: after)
    }
}

/// A division may start on one page and finish on the next.
struct DictionaryArticleList {
    struct Division: Identifiable {
        let id: LampExactID?
        var articles: [LampDictionaryArticleSummary]
    }

    private(set) var divisions: [Division] = []
    private(set) var next: LampDictionaryReader.BrowseCursor?
    private(set) var hasMore = true

    mutating func append(_ page: LampDictionaryReader.BrowsePage?) {
        for division in page?.divisions ?? [] {
            let id = division.name.map(LampExactID.init)
            if let last = divisions.indices.last, divisions[last].id == id {
                divisions[last].articles.append(contentsOf: division.articles)
            } else {
                divisions.append(Division(id: id, articles: division.articles))
            }
        }
        next = page?.next
        hasMore = next != nil
    }
}

/// One host owns the pending reads, including taps from different hosted cells.
/// Cancel the previous read before checking the entry, even if it turns out to be absent.
@MainActor
final class ModulePlaceOpener {
    let books = BookPlaceOpener()
    let commentaries = CommentaryLinkOpener()
    private var dictionary: Task<Void, Never>?

    func cancel() {
        books.cancel()
        commentaries.cancel()
        cancelDictionary()
    }

    func cancelDictionary() {
        dictionary?.cancel()
        dictionary = nil
    }

    @discardableResult
    func openDictionary(
        _ link: LampApplicationLink, url: URL, user: ModuleDatabase? = nil,
        onDictionaryPlace: ((LampApplicationLink) -> Void)? = nil,
        local: @escaping (DictionaryArticlePlace) -> Void, web: @escaping (URL) -> Void
    ) -> Task<Void, Never> {
        cancel()
        let task = Task { [weak self] in
            guard !Task.isCancelled, let place = DictionaryArticlePlace(link),
                  let found = try? await DictionaryArticlePages.contains(place, user: user),
                  let self, !Task.isCancelled else { return }
            self.dictionary = nil
            if found {
                if let onDictionaryPlace { onDictionaryPlace(link) }
                else { local(place) }
            } else if let address = BookTextStyler.dictionaryFallback(in: url) {
                web(address)
            }
        }
        dictionary = task
        return task
    }
}

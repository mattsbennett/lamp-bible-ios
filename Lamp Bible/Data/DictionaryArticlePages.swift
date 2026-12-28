import Foundation
import LampCore
import LampModuleKit

/// A requested address. Only core turns the printed anchor into a block and child.
struct DictionaryArticlePlace: Hashable, Identifiable, Sendable {
    let moduleID: LampExactID
    let key: LampExactID
    let anchor: LampExactID?

    var id: Self { self }

    init(moduleID: String, key: String) {
        self.moduleID = LampExactID(moduleID)
        self.key = LampExactID(key)
        anchor = nil
    }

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
    let lexicon: LexiconEntry?
    let senses: [DictionarySense]
    let title: String
    let document: BookSectionDocument?
    let anchor: LampBlockAnchor?
    let mediaByID: [String: MediaReference]
    let mediaLookup: ModuleMediaLookup
    /// The edition with pictures that this dictionary, read from the app's own
    /// copy, can be replaced by.
    let pictureEdition: LampPictureEdition?
}

extension LampPinnedItem {
    init(entry: LampDictionaryResult, title: String, isHeadword: Bool) {
        self.init(kind: isHeadword ? .bibleDictionaryEntry : .lexiconEntry,
                  moduleID: entry.moduleID, key: entry.key, title: title)
    }
}

extension DictionaryArticlePage {
    var pin: LampPinnedItem { LampPinnedItem(entry: entry, title: title, isHeadword: lexicon == nil) }
}

enum DictionaryArticlePages {
    @concurrent nonisolated static func pin(at place: DictionaryArticlePlace, user: ModuleDatabase?) async throws -> LampPinnedItem? {
        try Task.checkCancellation()
        guard let resolution = try (user ?? .shared).dictionaries.resolve(place) else { return nil }
        let found = resolution.destination
        return LampPinnedItem(entry: found.entry, title: found.article?.summary.title ?? found.entry.lemma,
                              isHeadword: resolution.module.isHeadword)
    }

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
        guard let resolution = try reads.resolve(place) else { return nil }
        let found = resolution.destination
        let entry = found.entry
        let lexicon: LexiconEntry?
        if resolution.module.isHeadword {
            lexicon = nil
        } else if let source = resolution.bundled {
            var raw = DictionaryEntry(id: entry.entryID, moduleId: entry.moduleID, key: entry.key, lemma: entry.lemma,
                                      transliteration: entry.transliteration, pronunciation: entry.pronunciation)
            raw.sensesJson = found.sensesJSON
            lexicon = LexiconLookup.bundledReference(raw, in: source)
        } else {
            lexicon = LexiconEntry(id: entry.entryID, strongsId: entry.key, lemma: entry.lemma,
                                   xlit: entry.transliteration, pron: entry.pronunciation,
                                   lexiconKey: "user-\(entry.moduleID)", lexiconName: entry.moduleName,
                                   sensesJson: found.sensesJSON)
        }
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
        let folders = mediaByID.isEmpty ? nil : ModuleMediaStorage(database: user).dictionaryFolders(
            for: found.entry.moduleID, among: try reads.dictionaryIDs()
        )
        try Task.checkCancellation()
        let edition = resolution.bundled == nil ? nil : LampPictureEdition.named(found.entry.moduleID)
        let isOffered = (try? edition?.isOffered(in: user, bundle: reads.bundle)) == true
        try Task.checkCancellation()
        return DictionaryArticlePage(
            entry: entry, lexicon: lexicon, senses: parseUserSensesStatic(found.sensesJSON),
            title: found.article?.summary.title ?? found.entry.lemma,
            document: document, anchor: found.anchor,
            mediaByID: mediaByID, mediaLookup: .dictionary(folders),
            pictureEdition: isOffered ? edition : nil
        )
    }

    @concurrent nonisolated static func browse(
        moduleID: String, after: LampDictionaryReader.BrowseCursor?, user: ModuleDatabase
    ) async throws -> LampDictionaryReader.BrowsePage? {
        try user.dictionaries.browse(moduleID: moduleID, after: after)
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
        follow: ((LampPinnedItem, DictionaryArticlePlace) -> Void)? = nil,
        local: @escaping (DictionaryArticlePlace) -> Void, web: @escaping (URL) -> Void
    ) -> Task<Void, Never> {
        cancel()
        let task = Task { [weak self] in
            guard !Task.isCancelled, let place = DictionaryArticlePlace(link) else { return }
            let item: LampPinnedItem?
            do { item = try await DictionaryArticlePages.pin(at: place, user: user) }
            catch { return }
            guard let self, !Task.isCancelled else { return }
            self.dictionary = nil
            if let item {
                if let follow { follow(item, place) }
                else if let onDictionaryPlace { onDictionaryPlace(link) }
                else { local(place) }
            } else if let address = BookTextStyler.dictionaryFallback(in: url) {
                web(address)
            }
        }
        dictionary = task
        return task
    }
}

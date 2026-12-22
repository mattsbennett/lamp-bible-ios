import Foundation
import GRDB
import LampCore
import LampModuleKit

extension ModuleDatabase {
    var dictionaries: DictionaryReads { DictionaryReads(store: self, claimed: isClaimed(.dictionary)) }
}

/// One ownership snapshot for a lookup, including its metadata, or both
/// halves of a search. The bundled lexicons always have their own reader.
struct DictionaryReads {
    let store: ModuleDatabase
    let claimed: Bool
    var bundle = BundledModuleDatabase.shared

    private func read<T>(
        _ id: String, missing: T, listing: Bool = false, _ body: (Database) throws -> T
    ) throws -> T {
        guard claimed else { return try store.read(body) }
        if listing {
            return try store.phone.readForListing(moduleID: id, kind: .dictionary, body) { missing }
        }
        do {
            return try store.phone.read(moduleID: id, kind: .dictionary, body)
        } catch LampLibraryError.moduleNotFound {
            return missing
        }
    }

    func dictionaryIDs() throws -> [String] {
        if !claimed {
            return try store.read { try String.fetchAll($0, sql: "SELECT id FROM modules WHERE type = 'dictionary' ORDER BY id") }
        }
        // Include every owner when checking for media folder collisions.
        return try store.phone.installedModules().filter { $0.module.kind == .dictionary }
            .map(\.module.id).sorted { LampExactID($0) < LampExactID($1) }
    }

    private func header(_ id: String, in db: Database) throws -> Module? {
        if !claimed {
            return try Module.filter(Column("id") == id && Column("type") == "dictionary").fetchOne(db)
        }
        // Match saveImportedModuleMetadata, including legacy headers.
        struct Header: Decodable, FetchableRecord {
            let name: String
            let description, author, version, keyType, seriesFull, seriesAbbrev: String?
            static let databaseColumnDecodingStrategy = DatabaseColumnDecodingStrategy.convertFromSnakeCase
        }
        let legacy = try db.tableExists("module_meta") || db.viewExists("module_meta")
        let table = legacy ? "module_meta" : "module_metadata"
        guard let row = try Header.fetchOne(db, sql: "SELECT * FROM \(table) WHERE id COLLATE BINARY = ?", arguments: [id])
        else { return nil }
        return Module(id: id, type: .dictionary, name: row.name,
                      description: row.description, author: row.author, version: row.version,
                      filePath: "\(id).lamp", keyType: row.keyType, seriesFull: row.seriesFull, seriesAbbrev: row.seriesAbbrev)
    }

    func getModule(id: String) throws -> Module? {
        try read(id, missing: nil) { try header(id, in: $0) }
    }

    func getAllModules() throws -> [Module] {
        if !claimed {
            return try store.read {
                try Module.filter(Column("type") == "dictionary").order(Column("name"), Column("id")).fetchAll($0)
            }
        }
        var modules: [Module] = []
        for id in try dictionaryIDs() {
            let module: Module? = try read(id, missing: nil, listing: true) { try header(id, in: $0) }
            if let module { modules.append(module) }
        }
        return modules.sorted {
            (LampExactID($0.name), LampExactID($0.id)) < (LampExactID($1.name), LampExactID($1.id))
        }
    }

    func recordTables(id: String) throws -> [LampModuleRecord.Table] {
        try read(id, missing: []) { db in
            try claimed ? LampModuleRecord.tables(moduleDatabase: db)
                : LampModuleRecord.tables(sharedLayoutIn: db, kind: .dictionary, id: id)
        }
    }

    func getDictionaryEntry(moduleId: String, key: String) throws -> DictionaryEntry? {
        try read(moduleId, missing: nil) {
            try DictionaryEntry.filter(Column("module_id") == moduleId && Column("key") == key).fetchOne($0)
        }
    }

    func getDictionaryEntry(moduleId: String, matchingKey key: String) throws -> DictionaryEntry? {
        try read(moduleId, missing: nil) { try DictionaryEntry.matching(key: key, in: moduleId).fetchOne($0) }
    }

    func getDictionaryEntry(id: String) throws -> DictionaryEntry? {
        // Legacy entry IDs need not encode a module ID.
        if !claimed { return try store.read { try DictionaryEntry.fetchOne($0, key: id) } }
        for module in try dictionaryIDs() {
            let entry: DictionaryEntry? = try read(module, missing: nil, listing: true) {
                try DictionaryEntry.filter(Column("module_id") == module && Column("id") == id).fetchOne($0)
            }
            if let entry { return entry }
        }
        return nil
    }

    func getDictionaryEntries(moduleId: String, keys: [String]) throws -> [DictionaryEntry] {
        try read(moduleId, missing: []) {
            try DictionaryEntry.filter(Column("module_id") == moduleId && keys.contains(Column("key")))
                .order(Column("key"), Column("id")).fetchAll($0)
        }
    }

    func strongsEntries(for key: String, displayKey: String) throws -> [(Module, DictionaryEntry)] {
        var found: [(Module, DictionaryEntry)] = []
        for module in try getAllModules() where DictionaryKeyRule.answers(displayKey, keyType: module.keyType) {
            let entry: DictionaryEntry? = try read(module.id, missing: nil, listing: true) {
                try DictionaryEntry.strongsEntry(for: key, in: module.id, keyType: module.keyType, db: $0)
            }
            if let entry { found.append((module, entry)) }
        }
        return found
    }

    struct Resolution {
        let destination: LampDictionaryReader.LinkDestination
        let module: LampDictionaryReader.Module
        let bundled: BundledModuleDatabase.Lexicon?
    }

    func resolve(_ place: DictionaryArticlePlace) throws -> Resolution? {
        let id = place.moduleID.string
        // An installed edition owns the whole ID, including keys it lacks.
        let local: (owned: Bool, result: Resolution?) = try read(id, missing: (false, nil)) { db in
            guard let module = try header(id, in: db)?.dictionaryReader else { return (false, nil) }
            let found = try LampDictionaryReader.resolve(place.link, in: db, module: module)
            return (true, found.map { Resolution(destination: $0, module: module, bundled: nil) })
        }
        if local.owned { return local.result }
        try Task.checkCancellation()
        guard let source = bundle.dictionary(id: place.moduleID) else { return nil }
        return try bundle.read { db in
            try LampDictionaryReader.resolve(place.link, in: db, module: source.dictionaryReader).map {
                Resolution(destination: $0, module: source.dictionaryReader, bundled: source)
            }
        }
    }

    func resolveDictionaryLink(_ place: DictionaryArticlePlace) throws -> LampDictionaryReader.LinkDestination? {
        try resolve(place)?.destination
    }

    func catalog() throws -> PhoneDictionaryCatalog {
        var sources: [LampDictionarySource] = []
        var unreadable: [LampExactID] = []
        let ids = try dictionaryIDs()
        for id in ids {
            try Task.checkCancellation()
            let source: LampDictionarySource? = try read(id, missing: nil, listing: true) { db in
                guard let module = try header(id, in: db) else { return nil }
                return try module.dictionaryReader.source(in: db, bundled: false, abbreviation: module.seriesAbbrev)
            }
            if let source { sources.append(source) }
            else { unreadable.append(LampExactID(id)) }
        }
        let owned = Set(ids.map(LampExactID.init))
        for item in bundle.lexicons() where !owned.contains(LampExactID(item.moduleId)) {
            try Task.checkCancellation()
            sources.append(try bundle.read {
                try item.dictionaryReader.source(in: $0, bundled: true, language: item.language, abbreviation: item.shelfName)
            })
        }
        return PhoneDictionaryCatalog(shelf: LampDictionaryShelf(sources),
                                      unreadable: unreadable, bundleUnavailable: !bundle.isReady)
    }

    func page<T>(_ source: LampDictionarySource, _ body: (Database) throws -> T) throws -> T? {
        try Task.checkCancellation()
        if source.isBundled { return try bundle.read(body) }
        return try read(source.moduleID, missing: nil) { try body($0) }
    }

    func entries(_ source: LampDictionarySource, after: LampDictionaryReader.EntryCursor?) throws -> LampDictionaryReader.EntryPage? {
        try page(source) {
            try LampDictionaryReader.entries(in: $0, module: source.reader, after: after, limit: 200)
        }
    }

    func articles(_ source: LampDictionarySource, after: LampDictionaryReader.BrowseCursor?) throws -> LampDictionaryReader.BrowsePage? {
        try page(source) {
            try LampDictionaryReader.articles(in: $0, module: source.reader, after: after, limit: 200)
        }
    }

    func media(moduleID: String) throws -> [LampBookMedia] {
        try read(moduleID, missing: []) { db in
            guard let module = try header(moduleID, in: db) else { return [] }
            return try LampDictionaryReader.media(in: db, module: module.dictionaryReader)
        }
    }

    func browse(moduleID: String, after: LampDictionaryReader.BrowseCursor?) throws -> LampDictionaryReader.BrowsePage? {
        try read(moduleID, missing: nil) { db in
            guard let module = try header(moduleID, in: db) else { return nil }
            // Core can skip a whole page of Strong's-shaped keys.
            var cursor = after
            while true {
                try Task.checkCancellation()
                let page = try LampDictionaryReader.articles(in: db, module: module.dictionaryReader, after: cursor, limit: 200)
                guard page.divisions.isEmpty, let next = page.next else { return page }
                cursor = next
            }
        }
    }

    /// The bundle's Bible dictionaries that no installed copy replaces. An
    /// installed copy that can't be read still owns its ID, as in `catalog`.
    func bundledHeadwords() throws -> [BundledModuleDatabase.Lexicon] {
        let headwords = bundle.lexicons().filter(\.isHeadword)
        guard !headwords.isEmpty else { return [] }
        let owned = Set(try dictionaryIDs().map(LampExactID.init))
        return headwords.filter { !owned.contains(LampExactID($0.moduleId)) }
    }

    /// Ask in name and ID order in both layouts, then the bundle. Each source
    /// keeps the original module with its hits when core reopens it for snippets.
    func searchDatabases(filter: ModuleSearchFilter) throws -> [LampModuleSearchDatabase] {
        let chosen = filter.moduleIds.map { Set($0.map(LampExactID.init)) }
        let inBundle = filter.includeBundledDictionaries
            ? try bundledHeadwords().filter { chosen?.contains(LampExactID($0.moduleId)) != false }.map {
                LampSearchedModule(id: $0.moduleId, name: $0.name, isHeadwordDictionary: true)
            } : []
        let installed = try getAllModules().filter { chosen?.contains(LampExactID($0.id)) != false }.map { module in
            let id = module.id
            let searched = LampSearchedModule(id: id, name: module.name, isHeadwordDictionary: module.dictionaryReader.isHeadword)
            return LampModuleSearchDatabase(id: "dictionary:\(id)", modules: { db in
                try db.tableExists("dictionary_entries") ? [searched] : []
            }) { body in
                guard claimed else { return try store.read(body) }
                // Skip a file that can no longer be opened. Core's gather
                // and one-result-per-hit checks must still throw to the caller.
                let result = try store.phone.readForListing(moduleID: id, kind: .dictionary) { db in
                    Result { try body(db) }
                } ifUnavailable: {
                    try DatabaseQueue().read(body)
                    return .success(())
                }
                try result.get()
            }
        }
        guard !inBundle.isEmpty else { return installed }
        // No colon, so it can't be an installed module's.
        return installed + [LampModuleSearchDatabase(id: "bundled-dictionaries", modules: { _ in inBundle },
                                                     read: { try bundle.read($0) })]
    }

    func searchEntries(query: LampSearchQuery?, filter: ModuleSearchFilter, limit: Int) throws -> [ModuleSearchResult] {
        // A lexicon named in the filter is the bundle's. An installed Bible
        // dictionary replaces the bundle's copy.
        let bundled = filter.moduleIds == nil ? []
            : bundle.lexicons().filter { !$0.isHeadword }.map { LampExactID($0.searchId) }
        var results: [ModuleSearchResult] = []
        for module in try getAllModules() {
            try Task.checkCancellation()
            let id = module.id
            if let ids = filter.moduleIds, !ids.contains(where: { LampExactID.same($0, id) }) || bundled.contains(LampExactID(id)) {
                continue
            }
            if let query {
                let hits = try read(id, missing: [LampDictionarySearchHit](), listing: true) {
                    try LampModuleSearch.dictionaryEntries(in: $0, dictionaries: [id], query: query, limit: limit)
                }
                results += ModuleSearch.dictionaryResults(hits, name: module.name, query: query)
            } else if let key = filter.strongsKey, DictionaryKeyRule.answers(key, keyType: module.keyType) {
                let entries: [DictionaryEntry] = try read(id, missing: [], listing: true) {
                    try DictionaryEntry.filter(Column("module_id") == id && Column("key") == key)
                        .order(Column("id")).limit(limit - results.count).fetchAll($0)
                }
                for entry in entries {
                    let first = entry.senses.first
                    results.append(ModuleSearchResult(
                        id: entry.id, moduleId: id, moduleName: module.name, moduleType: .dictionary,
                        title: "\(entry.lemma) (\(entry.key))", snippet: first?.shortDefinitionText ?? first?.gloss ?? "",
                        verseId: nil, rank: 10, strongsKey: entry.key
                    ))
                }
                if results.count >= limit { break }
            }
        }
        return results
    }
}

private extension Module {
    var dictionaryReader: LampDictionaryReader.Module {
        .init(id: id, name: name, isHeadword: LampDictionaryKeyType.isHeadword(keyType))
    }
}

private extension LampDictionaryReader.Module {
    func source(in db: Database, bundled: Bool, language: String? = nil, abbreviation: String?) throws -> LampDictionarySource {
        let articles = try isHeadword && LampDictionaryReader.hasUsableArticle(in: db, module: self)
        return LampDictionarySource(moduleID: id, name: name,
                                    isHeadword: isHeadword, language: language, isBundled: bundled, hasArticles: articles,
                                    abbreviation: abbreviation)
    }
}

private extension LampDictionarySource {
    var reader: LampDictionaryReader.Module {
        .init(id: moduleID, name: name, isHeadword: kind == .dictionary)
    }
}

struct PhoneDictionaryCatalog {
    typealias Scope = LampDictionaryShelf.Scope
    let shelf: LampDictionaryShelf
    let unreadable: [LampExactID]
    let bundleUnavailable: Bool

    struct Choice: Identifiable {
        let id: Scope
        let title: String
        let abbreviation: String?
        let kind: LampDictionarySource.Kind?
    }

    var choices: [Choice] {
        [Choice(id: .allDictionaries, title: "All Dictionaries", abbreviation: nil, kind: nil)]
            + (shelf.dictionaries + shelf.lexicons).map {
                Choice(id: .source($0.id), title: $0.name, abbreviation: $0.abbreviation, kind: $0.kind)
            }
    }

    @concurrent static func load(user: ModuleDatabase = .shared) async throws -> Self {
        try user.dictionaries.catalog()
    }

    enum Listing {
        case dictionaries(LampDictionaryIndex)
        case lexicon(LampDictionaryEntryList)
    }

    @concurrent func listing(_ scope: Scope, user: ModuleDatabase = .shared) async throws -> Listing {
        let reads = user.dictionaries
        if let source = shelf.lexicons.first(where: { scope == .source($0.id) }) {
            var list = LampDictionaryEntryList()
            while list.hasMore {
                try Task.checkCancellation()
                guard let page = try reads.entries(source, after: list.next) else { throw CocoaError(.fileNoSuchFile) }
                list.append(page)
            }
            return .lexicon(list)
        }
        let sources = shelf.dictionaries.filter { scope == .allDictionaries || scope == .source($0.id) }
        return .dictionaries(try await LampDictionaryIndex.load(sources, entries: { source, cursor in
            try reads.entries(source, after: cursor)
        }, page: { source, cursor in
            try reads.articles(source, after: cursor)
        }))
    }
}

extension PhoneDictionaryCatalog {
    struct Match: Identifiable {
        let id: DictionaryArticlePlace
        let title: String
        let source: String
        let snippet: String
    }

    /// A submitted search includes definitions and article bodies. The live
    /// filter only needs the index already in memory.
    @concurrent func search(_ text: String, in scope: Scope, user: ModuleDatabase = .shared) async throws -> [Match] {
        let query = LampSearchQuery(text)
        let plan = shelf.searchPlan(for: text, in: scope)
        let reads = user.dictionaries
        var matches: [Match] = []
        var seen: Set<DictionaryArticlePlace> = []
        for source in shelf.dictionaries + shelf.lexicons where plan.entries.contains(source.id) {
            try Task.checkCancellation()
            let limit = 100 - matches.count
            guard limit > 0 else { break }
            let read: Bool? = try reads.page(source) { db in
                if plan.articles.contains(source.id) {
                    let module = LampSearchedModule(id: source.moduleID, name: source.name, isHeadwordDictionary: true)
                    for hit in try LampModuleSearch.dictionaryArticles(in: db, modules: [module], query: query, limit: limit) {
                        guard let key = hit.entryKey else { continue }
                        let place = DictionaryArticlePlace(moduleID: source.moduleID, key: key)
                        if seen.insert(place).inserted {
                            matches.append(Match(id: place, title: hit.title, source: source.name, snippet: hit.snippet))
                        }
                    }
                }
                let hits = try LampModuleSearch.dictionaryEntries(in: db, dictionaries: [source.moduleID],
                                                                 query: query, limit: 100 - matches.count)
                for hit in hits {
                    try Task.checkCancellation()
                    let place = DictionaryArticlePlace(moduleID: source.moduleID, key: hit.key)
                    guard seen.insert(place).inserted else { continue }
                    let body = hit.searchText ?? DictionarySearchText.text(fromSensesJSON: hit.sensesJSON)
                    matches.append(Match(id: place, title: hit.lemma, source: source.name,
                                         snippet: query.markedSnippet(body, limit: 160)))
                }
                return true
            }
            guard read != nil else { throw CocoaError(.fileNoSuchFile) }
        }
        return matches
    }
}

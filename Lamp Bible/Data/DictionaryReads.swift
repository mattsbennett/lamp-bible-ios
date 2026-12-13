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

    func resolveDictionaryLink(_ place: DictionaryArticlePlace) throws -> LampDictionaryReader.LinkDestination? {
        let id = place.moduleID.string
        return try read(id, missing: nil) { db in
            guard let module = try header(id, in: db) else { return nil }
            return try LampDictionaryReader.resolve(place.link, in: db, module: module.dictionaryReader)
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

    /// Ask in name and ID order in both layouts. Each source keeps the
    /// original module with its hits when core reopens it for snippets.
    func searchDatabases(filter: ModuleSearchFilter) throws -> [LampModuleSearchDatabase] {
        let chosen = filter.moduleIds.map { Set($0.map(LampExactID.init)) }
        return try getAllModules().filter { chosen?.contains(LampExactID($0.id)) != false }.map { module in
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
    }

    func searchEntries(query: LampSearchQuery?, filter: ModuleSearchFilter, limit: Int) throws -> [ModuleSearchResult] {
        let bundled = filter.moduleIds == nil ? [] : BundledModuleDatabase.shared.lexicons().map { LampExactID($0.searchId) }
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

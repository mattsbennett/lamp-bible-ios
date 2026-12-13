import Foundation
import GRDB
import LampCore
import LampModuleKit

extension ModuleDatabase {
    var books: BookReads { BookReads(store: self, claimed: isClaimed(.book)) }
}

/// Capture ownership once for the header and sections, or for both phases
/// of a search. The bundle has its own reader and never participates in a flip.
struct BookReads {
    let store: ModuleDatabase
    let claimed: Bool

    private func read<T>(
        _ id: String, missing: T, listing: Bool = false, _ body: (Database) throws -> T
    ) throws -> T {
        try Task.checkCancellation()
        guard !id.utf8.contains(0) else { return missing }
        guard claimed else { return try store.read(body) }
        if listing {
            return try store.phone.readForListing(moduleID: id, kind: .book, body) { missing }
        }
        do {
            return try store.phone.read(moduleID: id, kind: .book, body)
        } catch LampLibraryError.moduleNotFound {
            return missing
        }
    }

    /// A damaged book still owns its ID. Never infer availability from a
    /// display list, which can omit individual unreadable files.
    func bookIDs() throws -> [String] {
        try Task.checkCancellation()
        if !claimed {
            return try store.read { try String.fetchAll($0, sql: "SELECT id FROM modules WHERE type = 'book' ORDER BY id") }
        }
        return try store.phone.installedModules().filter { $0.module.kind == .book }
            .map(\.module.id).sorted { LampExactID($0) < LampExactID($1) }
    }

    func getBookModules() throws -> [BookModule] {
        let books: [BookModule]
        if claimed {
            books = try bookIDs().compactMap { id in
                try read(id, missing: nil, listing: true) { try BookModule.fetchOne($0, key: id) }
            }
        } else {
            books = try store.read { try BookModule.fetchAll($0) }
        }
        return books.sorted {
            let order = $0.title.localizedCaseInsensitiveCompare($1.title)
            return order == .orderedSame ? LampExactID($0.id) < LampExactID($1.id) : order == .orderedAscending
        }
    }

    func getBookModule(id: String) throws -> BookModule? {
        try read(id, missing: nil) { try BookModule.fetchOne($0, key: id) }
    }

    func getBookSections(moduleId: String) throws -> [BookSection] {
        try read(moduleId, missing: []) {
            try BookSection.filter(Column("module_id") == moduleId).order(Column.rowID).fetchAll($0)
        }
    }

    func getBookSectionKeys(moduleId: String) throws -> [BookSectionKey] {
        struct Key: FetchableRecord, Decodable {
            let id: String
            let sectionId: String
        }
        return try read(moduleId, missing: []) {
            try Key.fetchAll($0, sql: """
                SELECT id, section_id AS sectionId FROM book_sections WHERE module_id = ? ORDER BY rowid
                """, arguments: [moduleId]).map { BookSectionKey(id: $0.id, sectionId: $0.sectionId) }
        }
    }

    // Reading positions know the book. Don't open the whole library to
    // name one section, or assume a legacy row ID encodes the module.
    func getBookSectionTitle(id: String, moduleId: String? = nil) throws -> String? {
        guard !id.utf8.contains(0) else { return nil }
        guard let moduleId else { return try getBookSection(id: id)?.title }
        return try read(moduleId, missing: nil) {
            try String.fetchOne($0, sql: "SELECT title FROM book_sections WHERE module_id = ? AND id = ?",
                                arguments: [moduleId, id])
        }
    }

    func getBookSection(id: String) throws -> BookSection? {
        guard !id.utf8.contains(0) else { return nil }
        if !claimed { return try store.read { try BookSection.fetchOne($0, key: id) } }
        for module in try bookIDs() {
            let section: BookSection? = try read(module, missing: nil, listing: true) {
                try BookSection.filter(Column("module_id") == module && Column("id") == id).fetchOne($0)
            }
            if let section { return section }
        }
        return nil
    }

    private func header(_ book: BookModule) -> Module {
        Module(id: book.id, type: .book, name: book.title, description: book.description, author: book.author,
               version: book.version, filePath: "\(book.id).lamp", isEditable: book.isEditable != 0)
    }

    func getModule(id: String) throws -> Module? {
        if claimed { return try getBookModule(id: id).map(header) }
        return try store.read { try Module.filter(Column("type") == "book" && Column("id") == id).fetchOne($0) }
    }

    func getAllModules() throws -> [Module] {
        if !claimed {
            return try store.read {
                try Module.filter(Column("type") == "book").order(Column("name"), Column("id")).fetchAll($0)
            }
        }
        return try getBookModules().map(header).sorted {
            (LampExactID($0.name), LampExactID($0.id)) < (LampExactID($1.name), LampExactID($1.id))
        }
    }

    func recordTables(id: String) throws -> [LampModuleRecord.Table] {
        try read(id, missing: []) { db in
            try claimed ? LampModuleRecord.tables(moduleDatabase: db)
                : LampModuleRecord.tables(sharedLayoutIn: db, kind: .book, id: id)
        }
    }

    static func searchedModules(in db: Database, filter: ModuleSearchFilter) throws -> [LampSearchedModule] {
        guard try db.tableExists("book_modules") else { return [] }
        let chosen = filter.moduleIds.map { Set($0.map(LampExactID.init)) }
        return try Row.fetchAll(db, sql: "SELECT id, title FROM book_modules ORDER BY title, id")
            .map { LampSearchedModule(id: $0["id"], name: $0["title"]) }
            .filter { chosen?.contains(LampExactID($0.id)) != false }
    }

    /// One source per book in either layout keeps ties in title and ID
    /// order. Core ranks everything together and reopens the same source
    /// for each snippet.
    func searchDatabases(filter: ModuleSearchFilter) throws -> [LampModuleSearchDatabase] {
        let modules: [LampSearchedModule]
        if claimed {
            let chosen = filter.moduleIds.map { Set($0.map(LampExactID.init)) }
            var found: [LampSearchedModule] = []
            for id in try bookIDs() where chosen?.contains(LampExactID(id)) != false {
                let title: String? = try read(id, missing: nil, listing: true) {
                    try String.fetchOne($0, sql: "SELECT title FROM book_modules WHERE id = ?", arguments: [id])
                }
                if let title { found.append(.init(id: id, name: title)) }
            }
            modules = found.sorted {
                (LampExactID($0.name), LampExactID($0.id)) < (LampExactID($1.name), LampExactID($1.id))
            }
        } else {
            modules = try store.read { try Self.searchedModules(in: $0, filter: filter) }
        }
        return modules.map { module in
            let id = module.id
            return LampModuleSearchDatabase(id: "book:\(id)", modules: { db in
                try db.tableExists("book_modules") && db.tableExists("book_sections") ? [module] : []
            }) { body in
                guard claimed else { return try store.read(body) }
                let result = try store.phone.readForListing(moduleID: id, kind: .book) { db in
                    Result { try body(db) }
                } ifUnavailable: {
                    // A file can disappear between ranking and snippets.
                    // The first read needs no headers, the second no rows.
                    let empty = try DatabaseQueue()
                    try empty.write { db in
                        try db.execute(sql: "CREATE TABLE book_sections(id, module_id, search_text)")
                    }
                    try empty.read(body)
                    return .success(())
                }
                try result.get()
            }
        }
    }
}

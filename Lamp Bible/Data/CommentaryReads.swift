import Foundation
import GRDB
import LampCore
import LampModuleKit

/// For secondary reads that have no retry control of their own.
enum CommentaryReadRetry {
    static func once<T>(_ operation: String, _ read: () throws -> T) throws -> T {
        try Task.checkCancellation()
        do { return try read() }
        catch is CancellationError { throw CancellationError() }
        catch {
            try Task.checkCancellation()
            do { return try read() }
            catch {
                if !(error is CancellationError) { print("Failed to load \(operation) after retry: \(type(of: error))") }
                throw error
            }
        }
    }
}

extension ModuleDatabase {
    var commentaries: CommentaryReads { CommentaryReads(store: self, claimed: isClaimed(.commentary)) }
}

/// One claim snapshot per operation. Core reads the original tables. Only
/// the phone's records need the columns and keys added by the old import.
/// In a series, the panel uses core's stored unitID (local in a compiled
/// file, module-prefixed in the shared database). Phone lookups and search
/// hits always use the prefixed ID. Volume keys are unchanged in both stores.
struct CommentaryReads {
    let store: ModuleDatabase
    let claimed: Bool

    private func read<T>(_ id: String, missing: T, _ body: (Database) throws -> T) throws -> T {
        try Task.checkCancellation()
        guard !id.utf8.contains(0) else { return missing }
        guard claimed else { return try store.read(body) }
        do {
            return try store.phone.read(moduleID: id, kind: .commentary, body)
        } catch LampLibraryError.moduleNotFound {
            return missing
        }
    }

    /// Strict even for a damaged file. Creation and picture ownership must
    /// never infer an unused ID from a partial display list.
    func commentaryIDs() throws -> [String] {
        try Task.checkCancellation()
        guard claimed else {
            return try store.read { try String.fetchAll($0, sql: "SELECT id FROM modules WHERE type = 'commentary' ORDER BY id") }
        }
        return try store.phone.installedModules().filter { $0.module.kind == .commentary }
            .map(\.module.id).sorted { LampExactID($0) < LampExactID($1) }
    }

    private func listing<T>(
        selecting chosen: Set<LampExactID>? = nil, onUnavailable: () -> Void = {},
        _ body: (Database, String?) throws -> [T]
    ) throws -> [T] {
        try Task.checkCancellation()
        guard claimed else { return try store.read { try body($0, nil) } }
        let ids = try commentaryIDs().filter { chosen?.contains(LampExactID($0)) != false }
        return try ids.flatMap { id in
            try store.phone.readForListing(moduleID: id, kind: .commentary, { try body($0, id) }) {
                onUnavailable()
                return []
            }
        }
    }

    private func header(_ id: String, in db: Database) throws -> Module? {
        guard claimed else {
            return try Module.filter(Column("type") == "commentary" && Column("id") == id).fetchOne(db)
        }
        guard let book = try CommentaryRows.books(in: db, module: id, first: true).first else { return nil }
        let series = try db.tableExists("series_meta", in: "main")
        let name = try CommentaryRows.moduleName(bookTitle: book.title, seriesName: series ? book.seriesFull : nil,
                                                 schema: "main", in: db)
        return Module(id: id, type: .commentary, name: name,
                      description: book.seriesFull, author: book.author, filePath: "\(id).lamp",
                      seriesFull: series ? nil : book.seriesFull, seriesAbbrev: series ? nil : book.seriesAbbrev,
                      seriesId: series ? id : nil)
    }

    func shelfModules() throws -> [PhoneCommentaries.Volume] {
        try listing { db, id in
            if let id {
                guard let module = try header(id, in: db) else { return [] }
                return [try PhoneCommentaries.Volume(module, in: db, bundled: false)]
            }
            return try Module.filter(Column("type") == "commentary").fetchAll(db).map {
                try PhoneCommentaries.Volume($0, in: db, bundled: false)
            }
        }
    }

    func getModule(id: String) throws -> Module? {
        try read(id, missing: nil) { try header(id, in: $0) }
    }

    func getAllModules() throws -> [Module] {
        try modules(selecting: nil)
    }

    private func modules(selecting chosen: Set<LampExactID>?) throws -> [Module] {
        let modules: [Module] = try listing(selecting: chosen) { db, id in
            if let id { return try header(id, in: db).map { [$0] } ?? [] }
            return try Module.filter(Column("type") == "commentary").fetchAll(db)
                .filter { chosen?.contains(LampExactID($0.id)) != false }
        }
        return modules.sorted {
            (LampExactID($0.name), LampExactID($0.id)) < (LampExactID($1.name), LampExactID($1.id))
        }
    }

    func getModulesForSeries(seriesId: String) throws -> [Module] {
        try getAllModules().filter { LampExactID.same($0.seriesId, seriesId) }
    }

    func getCommentarySeries(id: String) throws -> CommentarySeries? {
        try read(id, missing: nil) { db in
            if !claimed { return try CommentarySeries.fetchOne(db, key: id) }
            return try CommentaryRows.series(in: db, module: id)
        }
    }

    func getAllCommentarySeries() throws -> [CommentarySeries] {
        let series: [CommentarySeries] = try listing { db, id in
            guard let id else { return try CommentarySeries.fetchAll(db) }
            return try CommentaryRows.series(in: db, module: id).map { [$0] } ?? []
        }
        return series.sorted {
            (LampExactID($0.name), LampExactID($0.id)) < (LampExactID($1.name), LampExactID($1.id))
        }
    }

    func getCommentaryBook(moduleId: String, bookNumber: Int) throws -> CommentaryBook? {
        try read(moduleId, missing: nil) {
            try CommentaryRows.book(moduleID: moduleId, bookNumber: bookNumber, in: $0, installed: claimed)
        }
    }

    func getCommentaryBooks(moduleId: String) throws -> [CommentaryBook] {
        try read(moduleId, missing: []) { try CommentaryRows.books(in: $0, module: moduleId) }
    }

    func getCommentaryBooksForSeries(seriesId: String) throws -> [CommentaryBook] {
        try Task.checkCancellation()
        guard !seriesId.utf8.contains(0) else { return [] }
        if !claimed {
            return try store.read {
                try CommentaryBook.fetchAll($0, sql: """
                    SELECT * FROM commentary_books WHERE module_id IN
                    (SELECT id FROM modules WHERE type = 'commentary' AND series_id = ?)
                    ORDER BY book_number, module_id, rowid
                    """, arguments: [seriesId])
            }
        }
        return try store.phone.readForListing(moduleID: seriesId, kind: .commentary, { db in
            guard try db.tableExists("series_meta", in: "main") else { return [] }
            return try CommentaryRows.books(in: db, module: seriesId)
        }) { [] }
    }

    func getAllCommentaryBooks() throws -> [CommentaryBook] {
        let books = try listing { try CommentaryRows.books(in: $0, module: $1) }
        return books.sorted {
            if ($0.seriesFull == nil) != ($1.seriesFull == nil) { return $0.seriesFull == nil }
            return (LampExactID($0.seriesFull ?? ""), $0.bookNumber, LampExactID($0.moduleId))
                < (LampExactID($1.seriesFull ?? ""), $1.bookNumber, LampExactID($1.moduleId))
        }
    }

    func getCommentarySeriesNames(onUnavailable: () -> Void = {}) throws -> [String] {
        let names: [String] = try listing(onUnavailable: onUnavailable) { db, id in
            if id != nil, try db.tableExists("series_meta", in: "main") {
                return try String.fetchAll(db, sql: "SELECT name FROM series_meta LIMIT 1")
            }
            return try String.fetchAll(db, sql: """
                SELECT DISTINCT series_full FROM commentary_books WHERE series_full IS NOT NULL
                """)
        }
        return Set(names.map(LampExactID.init)).sorted().map(\.string)
    }

    func getCommentaryUnit(moduleId: String, id: String) throws -> CommentaryUnit? {
        guard !id.utf8.contains(0) else { return nil }
        return try read(moduleId, missing: nil) {
            try CommentaryRows.units(in: $0, module: moduleId, matching: .id(id)).first
        }
    }

    func getCommentaryUnitsForVerse(moduleId: String, verseId: Int) throws -> [CommentaryUnit] {
        try getCommentaryUnitsForVerseRange(moduleId: moduleId, startVerse: verseId, endVerse: verseId)
    }

    func getCommentaryUnitsForVerseRange(moduleId: String, startVerse: Int, endVerse: Int) throws -> [CommentaryUnit] {
        try read(moduleId, missing: []) {
            try CommentaryRows.units(in: $0, module: moduleId, matching: .verses(startVerse, endVerse))
        }
    }

    func getChildCommentaryUnits(parentId: String) throws -> [CommentaryUnit] {
        guard !parentId.utf8.contains(0) else { return [] }
        let units = try listing {
            try CommentaryRows.units(in: $0, module: $1, matching: .parent(parentId))
        }
        return units.sorted { ($0.orderIndex, LampExactID($0.moduleId)) < ($1.orderIndex, LampExactID($1.moduleId)) }
    }

    func getCommentaryUnitsByType(moduleId: String, unitType: CommentaryUnitType) throws -> [CommentaryUnit] {
        try read(moduleId, missing: []) {
            try CommentaryRows.units(in: $0, module: moduleId, matching: .type(unitType))
        }
    }

    /// Search files in module-ID order, the same tie break as the shared
    /// query. Read only the selected volume's pages, on its own connection.
    private func withBook<T>(
        _ series: String, _ number: Int, moduleID: LampExactID?, _ body: (Database, CommentaryBook, [String]) throws -> T
    ) throws -> T? {
        guard !series.utf8.contains(0) else { return nil }
        let ids = try commentaryIDs()
        if let moduleID {
            let selected: T? = try read(moduleID.string, missing: nil) { db in
                guard let book = try CommentaryRows.book(moduleID: moduleID.string, bookNumber: number,
                                                          in: db, installed: claimed) else { return nil }
                return try body(db, book, ids)
            }
            if let selected { return selected }
        }
        if !claimed {
            return try store.read { db in
                guard let book = try CommentaryRows.book(seriesFull: series, bookNumber: number, in: db) else { return nil }
                return try body(db, book, ids)
            }
        }
        for id in ids {
            let value: T? = try store.phone.readForListing(moduleID: id, kind: .commentary, { db in
                guard let book = try CommentaryRows.book(moduleID: id, bookNumber: number, in: db, installed: true),
                      LampExactID.same(book.seriesFull, series) else { return nil }
                return try body(db, book, ids)
            }) { nil }
            if let value { return value }
        }
        return nil
    }

    private func folders(_ id: String, among ids: [String]) -> LampBookMediaFiles.Folders {
        ModuleMediaStorage(database: store).commentaryFolders(for: id, among: ids)
    }

    func commentaryPanelPages(seriesFull: String, bookNumber: Int, chapters: CommentaryPanelChapters,
                              moduleID: LampExactID? = nil) throws -> CommentaryPanelContent? {
        try withBook(seriesFull, bookNumber, moduleID: moduleID) { db, book, ids in
            try CommentaryPanelPages.load(in: db, book: book, series: seriesFull, chapters: chapters,
                                          folders: folders(book.moduleId, among: ids))
        }
    }

    func commentaryFrontMatterContents(seriesFull: String, bookNumber: Int, moduleID: LampExactID? = nil) throws -> CommentaryFrontMatterContents? {
        try withBook(seriesFull, bookNumber, moduleID: moduleID) { db, book, _ in
            try CommentaryFrontMatterPages.contents(in: db, book: book, series: seriesFull)
        }
    }

    func commentaryFrontMatter(_ place: CommentaryFrontMatterPlace, fontSize: Double) throws -> CommentaryFrontMatterLoad? {
        let locations = try folders(place.moduleID, among: commentaryIDs())
        return try read(place.moduleID, missing: nil) { db in
            guard let book = try CommentaryRows.book(
                moduleID: place.moduleID, bookNumber: place.bookNumber, in: db, installed: claimed
            ) else { return nil }
            return try CommentaryFrontMatterPages.load(in: db, book: book, place: place, fontSize: fontSize, folders: locations)
        }
    }

    func opening(_ link: LampApplicationLink, fontSize: Double) throws -> CommentaryLinkOpening? {
        guard let place = CommentaryLinkRead.place(of: link) else { return .nothing }
        let locations = try folders(place.moduleID, among: commentaryIDs())
        return try read(place.moduleID, missing: nil) { db in
            try CommentaryLinkRead.read(link, fontSize: fontSize, in: db, books: {
                try CommentaryRows.book(moduleID: $0, bookNumber: $1, in: $2, installed: claimed)
            }, folders: locations)
        }
    }

    func media(moduleID: String) throws -> [LampBookMedia] {
        try read(moduleID, missing: []) { db in
            try LampCommentaryReader.media(in: db, module: .init(id: moduleID, name: moduleID))
        }
    }

    func recordTables(id: String) throws -> [LampModuleRecord.Table] {
        try read(id, missing: []) { db in
            try claimed ? LampModuleRecord.tables(moduleDatabase: db)
                : LampModuleRecord.tables(sharedLayoutIn: db, kind: .commentary, id: id)
        }
    }

    func searchDatabases(filter: ModuleSearchFilter) throws -> [LampModuleSearchDatabase] {
        let chosen = filter.moduleIds.map { Set($0.map(LampExactID.init)) }
        let headers = try modules(selecting: chosen)
        let modules = headers.map { LampSearchedModule(id: $0.id, name: $0.name) }
        guard !modules.isEmpty else { return [] }
        guard claimed else {
            return [LampModuleSearchDatabase(id: "user", modules: modules) { try store.read($0) }]
        }
        return zip(headers, modules).map { header, module in
            let id = module.id
            let source = header.seriesId == nil ? "commentary:" : "commentary-series:"
            return LampModuleSearchDatabase(id: source + id, modules: { db in
                try db.tableExists("commentary_books") && db.tableExists("commentary_units") ? [module] : []
            }) { body in
                // Keep gather and result-shape failures outside the fallback
                // for a file lost between listing, ranking and snippets.
                let result = try store.phone.readForListing(moduleID: id, kind: .commentary) { db in
                    Result { try body(db) }
                } ifUnavailable: {
                    let empty = try DatabaseQueue()
                    try empty.write { db in
                        try db.execute(sql: "CREATE TABLE commentary_units(id, sv, ev, title, search_text, footnotes_text, introduction_json, translation_json, commentary_json, footnotes_json)")
                    }
                    try empty.read(body)
                    return .success(())
                }
                try result.get()
            }
        }
    }
}

/// The two projections reproduce copyCompiled's keys without changing the
/// database seen by core's resolver, outline or full-text indexes.
enum CommentaryRows {
    // A series may span several files. Only count books in this module's file.
    static func moduleName(bookTitle: String?, seriesName: String?, schema: String, in db: Database) throws -> String {
        if let seriesName,
           let count = try Int.fetchOne(db, sql: "SELECT COUNT(*) FROM \(schema).commentary_books"), count > 1 {
            return seriesName
        }
        return bookTitle ?? "Unknown"
    }

    // The file owns one metadata row. The phone keys the series and its
    // books by the installed module ID even if the row has a different ID.
    static func series(in db: Database, module: String) throws -> CommentarySeries? {
        guard try db.tableExists("series_meta", in: "main") else { return nil }
        var series = try CommentarySeries.fetchOne(db, sql: "SELECT * FROM series_meta LIMIT 1")
        series?.id = module
        return series
    }

    static func book(seriesFull: String, bookNumber: Int, in db: Database) throws -> CommentaryBook? {
        try CommentaryBook.fetchOne(db, sql: """
            SELECT * FROM commentary_books WHERE series_full = ? AND book_number = ?
            ORDER BY module_id COLLATE BINARY, rowid LIMIT 1
            """, arguments: [seriesFull, bookNumber])
    }

    static func book(moduleID: String, bookNumber: Int, in db: Database, installed: Bool = false) throws -> CommentaryBook? {
        guard !moduleID.utf8.contains(0) else { return nil }
        if installed { return try books(in: db, module: moduleID, number: bookNumber).first }
        return try CommentaryBook.fetchOne(db, sql: """
            SELECT * FROM commentary_books WHERE module_id = ? COLLATE BINARY AND book_number = ? LIMIT 1
            """, arguments: [moduleID, bookNumber])
    }

    static func books(in db: Database, module: String?, number: Int? = nil, first: Bool = false) throws -> [CommentaryBook] {
        var arguments = StatementArguments()
        var sql: String
        if let module, try db.tableExists("series_meta", in: "main") {
            sql = """
                SELECT ? || ':' || b.book_number AS id, ? AS module_id,
                       s.name AS series_full, s.abbreviation AS series_abbrev, b.book_number,
                       b.title, b.author, b.editor, b.publisher, b.year, b.abbreviations_json, b.front_matter_json, b.indices_json
                FROM commentary_books b CROSS JOIN (SELECT name, abbreviation FROM series_meta LIMIT 1) s WHERE 1
                """
            arguments += [module, module]
        } else {
            sql = "SELECT b.* FROM commentary_books b WHERE 1"
            if let module {
                sql += " AND b.module_id = ? COLLATE BINARY"
                arguments += [module]
            }
        }
        if let number {
            sql += " AND b.book_number = ?"
            arguments += [number]
        }
        sql += first ? " ORDER BY b.rowid LIMIT 1" : " ORDER BY b.book_number, b.rowid"
        return try CommentaryBook.fetchAll(db, sql: sql, arguments: arguments)
    }

    enum UnitFilter {
        case id(String), parent(String), verses(Int, Int), type(CommentaryUnitType)
    }

    static func units(in db: Database, module: String?, matching filter: UnitFilter) throws -> [CommentaryUnit] {
        let series = try module.flatMap { try db.tableExists("series_meta", in: "main") ? $0 : nil }
        let condition: String
        let arguments: StatementArguments
        switch filter {
        case .id(let key), .parent(let key):
            let local: String
            if let series {
                let prefix = (series + ":").utf8
                guard key.utf8.starts(with: prefix) else { return [] }
                local = String(decoding: key.utf8.dropFirst(prefix.count), as: UTF8.self)
            } else {
                local = key
            }
            if case .id = filter { condition = "u.id = ? COLLATE BINARY" }
            else { condition = "u.parent_id = ? COLLATE BINARY" }
            arguments = [local]
        case .verses(let start, let end):
            condition = "u.sv <= ? AND coalesce(u.ev, u.sv) >= ?"
            arguments = [end, start]
        case .type(let type):
            condition = "u.unit_type = ?"
            arguments = [type.rawValue]
        }
        if let series {
            return try CommentaryUnit.fetchAll(db, sql: """
                SELECT ? || ':' || u.id AS id, ? AS module_id, ? || ':' || u.parent_id AS parent_id, u.*
                FROM commentary_units u WHERE \(condition) ORDER BY u.order_index, u.rowid
                """, arguments: [series, series, series] + arguments)
        }
        let scope = module == nil ? "" : " AND u.module_id = ? COLLATE BINARY"
        return try CommentaryUnit.fetchAll(db, sql: """
            SELECT u.* FROM commentary_units u WHERE \(condition)\(scope) ORDER BY u.order_index, u.module_id, u.rowid
            """, arguments: arguments + (module.map { StatementArguments([$0]) } ?? StatementArguments()))
    }
}

extension PhoneCommentaries {
    struct Volume {
        let module: LampInstalledModule
        let info: DisplayModule

        init(_ header: Module, in db: Database, bundled: Bool) throws {
            var metadata = try LampCommentaryMetadata.read(in: db, moduleID: header.id)
            let first = try CommentaryRows.books(in: db, module: header.id, first: true).first
            // The picker and the panel look up full series names. An abbreviation alone is only a label.
            if let series = metadata.series, !LampExactID.same(series, first?.seriesFull) {
                metadata = LampCommentaryMetadata(books: metadata.books, frontMatterBooks: metadata.frontMatterBooks)
            }
            module = LampInstalledModule(
                id: header.id, kind: .commentary, name: header.name,
                abbreviation: first?.seriesAbbrev ?? header.seriesAbbrev, isBundled: bundled, commentary: metadata
            )
            info = bundled
                ? DisplayModule(id: header.id, name: header.name, type: .commentary,
                                description: header.description, version: header.version, series: metadata.series)
                : DisplayModule(from: header, series: metadata.series)
        }
    }
}

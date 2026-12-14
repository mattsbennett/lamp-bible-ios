import Foundation
import GRDB
import LampCore
import LampModuleKit

extension ModuleDatabase {
    var commentaries: CommentaryReads { CommentaryReads(store: self, claimed: isClaimed(.commentary)) }
}

/// One claim snapshot per operation. Core reads the original tables. Only
/// the phone's records need the columns and keys added by the old import.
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
        selecting chosen: Set<LampExactID>? = nil, _ body: (Database, String?) throws -> [T]
    ) throws -> [T] {
        try Task.checkCancellation()
        guard claimed else { return try store.read { try body($0, nil) } }
        let ids = try commentaryIDs().filter { chosen?.contains(LampExactID($0)) != false }
        return try ids.flatMap { id in
            try store.phone.readForListing(moduleID: id, kind: .commentary, { try body($0, id) }) { [] }
        }
    }

    private func header(_ id: String, in db: Database) throws -> Module? {
        guard claimed else {
            return try Module.filter(Column("type") == "commentary" && Column("id") == id).fetchOne(db)
        }
        guard let book = try CommentaryRows.books(in: db, module: id, first: true).first else { return nil }
        let series = try db.tableExists("series_meta", in: "main")
        return Module(id: id, type: .commentary, name: book.title ?? "Unknown",
                      description: book.seriesFull, author: book.author, filePath: "\(id).lamp",
                      seriesFull: series ? nil : book.seriesFull, seriesAbbrev: series ? nil : book.seriesAbbrev,
                      seriesId: series ? id : nil)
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
            guard try db.tableExists("series_meta", in: "main") else { return nil }
            return try CommentarySeries.fetchOne(db, sql: "SELECT * FROM series_meta WHERE id = ? COLLATE BINARY", arguments: [id])
        }
    }

    func getAllCommentarySeries() throws -> [CommentarySeries] {
        let series: [CommentarySeries] = try listing { db, id in
            guard let id else { return try CommentarySeries.fetchAll(db) }
            guard try db.tableExists("series_meta", in: "main") else { return [] }
            return try CommentarySeries.fetchAll(db, sql: "SELECT * FROM series_meta WHERE id = ? COLLATE BINARY", arguments: [id])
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

    func getCommentarySeriesNames() throws -> [String] {
        let names: [String] = try listing { db, id in
            if let id, try db.tableExists("series_meta", in: "main") {
                return try String.fetchAll(db, sql: "SELECT name FROM series_meta WHERE id = ?", arguments: [id])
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
            try CommentaryRows.units(in: $0, module: moduleId, matching: "id = ? COLLATE BINARY", arguments: [id]).first
        }
    }

    func getCommentaryUnitsForVerse(moduleId: String, verseId: Int) throws -> [CommentaryUnit] {
        try getCommentaryUnitsForVerseRange(moduleId: moduleId, startVerse: verseId, endVerse: verseId)
    }

    func getCommentaryUnitsForVerseRange(moduleId: String, startVerse: Int, endVerse: Int) throws -> [CommentaryUnit] {
        try read(moduleId, missing: []) {
            try CommentaryRows.units(in: $0, module: moduleId, matching: "sv <= ? AND coalesce(ev, sv) >= ?",
                                     arguments: [endVerse, startVerse])
        }
    }

    func getChildCommentaryUnits(parentId: String) throws -> [CommentaryUnit] {
        guard !parentId.utf8.contains(0) else { return [] }
        let units = try listing {
            try CommentaryRows.units(in: $0, module: $1, matching: "parent_id = ? COLLATE BINARY", arguments: [parentId])
        }
        return units.sorted { ($0.orderIndex, LampExactID($0.moduleId)) < ($1.orderIndex, LampExactID($1.moduleId)) }
    }

    func getCommentaryUnitsByType(moduleId: String, unitType: CommentaryUnitType) throws -> [CommentaryUnit] {
        try read(moduleId, missing: []) {
            try CommentaryRows.units(in: $0, module: moduleId, matching: "unit_type = ?", arguments: [unitType.rawValue])
        }
    }

    /// Search files in module-ID order, the same tie break as the shared
    /// query. Read only the selected volume's pages, on its own connection.
    private func withBook<T>(
        _ series: String, _ number: Int, _ body: (Database, CommentaryBook, [String]) throws -> T
    ) throws -> T? {
        guard !series.utf8.contains(0) else { return nil }
        let ids = try commentaryIDs()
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
        ModuleMediaStorage(documentsURL: store.documentsURL).commentaryFolders(for: id, among: ids)
    }

    func commentaryPanelPages(seriesFull: String, bookNumber: Int, chapters: CommentaryPanelChapters) throws -> CommentaryPanelContent? {
        try withBook(seriesFull, bookNumber) { db, book, ids in
            try CommentaryPanelPages.load(in: db, book: book, series: seriesFull, chapters: chapters,
                                          folders: folders(book.moduleId, among: ids))
        }
    }

    func commentaryFrontMatterContents(seriesFull: String, bookNumber: Int) throws -> CommentaryFrontMatterContents? {
        try withBook(seriesFull, bookNumber) { db, book, _ in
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
                SELECT s.id || ':' || b.book_number AS id, s.id AS module_id,
                       s.name AS series_full, s.abbreviation AS series_abbrev, b.book_number,
                       b.title, b.author, b.editor, b.publisher, b.year, b.abbreviations_json, b.front_matter_json, b.indices_json
                FROM commentary_books b CROSS JOIN series_meta s WHERE s.id = ? COLLATE BINARY
                """
            arguments += [module]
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

    static func units(
        in db: Database, module: String?, matching condition: String, arguments: StatementArguments
    ) throws -> [CommentaryUnit] {
        if let module, try db.tableExists("series_meta", in: "main") {
            return try CommentaryUnit.fetchAll(db, sql: """
                SELECT * FROM (
                    SELECT ? || ':' || u.id AS id, ? AS module_id, ? || ':' || u.parent_id AS parent_id,
                           u.rowid AS sequence, u.* FROM commentary_units u
                ) WHERE \(condition) ORDER BY order_index, sequence
                """, arguments: [module, module, module] + arguments)
        }
        let scope = module == nil ? "" : " AND module_id = ? COLLATE BINARY"
        return try CommentaryUnit.fetchAll(db, sql: """
            SELECT * FROM commentary_units WHERE \(condition)\(scope) ORDER BY order_index, module_id, rowid
            """, arguments: arguments + (module.map { StatementArguments([$0]) } ?? StatementArguments()))
    }
}

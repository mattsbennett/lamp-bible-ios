import CryptoKit
import Foundation
import GRDB
import LampCore
import LampModuleKit

/// Recheck ownership and the rows behind staged work in the transaction
/// that flips the claim. A reimport can leave IDs and counts unchanged.
enum ConversionInventory {
    // A malformed row can block conversion precisely because the full
    // model cannot decode. Read only its name for the pause in Settings.
    static func moduleName(id: String, in db: Database) throws -> String? {
        try String.fetchOne(db, sql: """
            SELECT name FROM modules WHERE id = :id
            UNION ALL SELECT name FROM translations WHERE id = :id
            UNION ALL SELECT name FROM plans WHERE id = :id
            UNION ALL SELECT name FROM quiz_modules WHERE id = :id
            LIMIT 1
            """, arguments: ["id": id])
    }

    // The conversion order breaks ties even if a retry has already
    // claimed the first holder. Bundled rows live outside this registry.
    static func precedes(_ other: String, _ kind: ModuleType) -> Bool {
        let order = LibraryConversionPreflight.kinds + PersonalConversionPreflight.kinds
        guard let index = order.firstIndex(of: kind) else { return false }
        return order.prefix(index).contains { $0.rawValue == other }
    }

    static func registryOwners(in db: Database) throws -> [Row] {
        // Even a row the pass skips owns its ID and takes space. One whose ID
        // isn't text is no module, and `Selection.rest` has it.
        // GRDB reads TEXT as a C string. Preserve embedded NULs in highlight IDs.
        try Row.fetchAll(db, sql: """
            SELECT CAST(m.id AS BLOB) AS id,
                   m.type, (b.is_editable != 0 OR m.is_editable != 0) AS editable, m.file_path, 0 AS bundled
            FROM modules m LEFT JOIN book_modules b ON b.id = m.id WHERE typeof(m.id) = 'text'
            UNION ALL SELECT CAST(id AS BLOB), 'translation', 0, file_path, is_bundled != 0 FROM translations WHERE typeof(id) = 'text'
            UNION ALL SELECT CAST(id AS BLOB), 'plan', 0, file_path, 0 FROM plans WHERE typeof(id) = 'text'
            UNION ALL SELECT CAST(id AS BLOB), 'quiz', 0, NULL, 0 FROM quiz_modules WHERE typeof(id) = 'text'
            ORDER BY id, type
            """)
    }

    static func matches(_ kind: ModuleType, _ ids: [LampExactID], in db: Database) throws -> Bool {
        let header: String
        switch kind {
        case .book, .dictionary, .commentary:
            return try String.fetchAll(db, sql: "SELECT id FROM modules WHERE type = ? ORDER BY id",
                                       arguments: [kind.rawValue]).map(LampExactID.init) == ids
                && Int.fetchOne(db, sql: """
                    SELECT COUNT(*) FROM modules WHERE type = ? AND id IN
                    (SELECT id FROM quiz_modules UNION ALL SELECT id FROM translations UNION ALL SELECT id FROM plans)
                    """, arguments: [kind.rawValue]) == 0
        case .quiz: header = "quiz_modules"
        case .plan: header = "plans"
        case .translation:
            // A row can become bundled between preflight and staging.
            guard try Int.fetchOne(db, sql: "SELECT 1 FROM translations WHERE is_bundled != 0 LIMIT 1") == nil
            else { return false }
            header = "translations"
        default: throw LibraryConversion.Failure.unsupported
        }
        let others = ["modules", "translations", "plans", "quiz_modules"].filter { $0 != header }
            .map { "SELECT id FROM \($0)" }.joined(separator: " UNION ALL ")
        return try String.fetchAll(db, sql: "SELECT id FROM \(header) ORDER BY id").map(LampExactID.init) == ids
            && Int.fetchOne(db, sql: """
                SELECT COUNT(*) FROM \(header) h WHERE h.id IN (\(others))
                """) == 0
    }

    static func fingerprint(_ kind: ModuleType, id: String, in db: Database) throws -> String {
        let encoder = JSONEncoder()
        encoder.outputFormatting = .sortedKeys
        var hash = SHA256()
        // The phone's records omit some columns. Hash the complete rows
        // in landing order, including their table names and local IDs.
        func hashRows(_ table: String, owner: String) throws {
            let columns = try db.columns(in: table).map { $0.name.quotedDatabaseIdentifier }.joined(separator: ", ")
            hash.update(data: Data(table.utf8))
            let rows = try String.fetchCursor(db, sql: """
                SELECT json_array(\(columns)) FROM \(table) WHERE \(owner) = ? ORDER BY rowid
                """, arguments: [id])
            while let row = try rows.next() { hash.update(data: Data(row.utf8)) }
        }
        switch kind {
        case .book:
            guard let header = try BookModule.fetchOne(db, key: id), header.isEditable == 0,
                  let registry = try ModuleRegistry.oldModule(id: id, excluding: [], in: db),
                  registry.type == .book, !registry.isEditable else { throw LibraryConversion.Failure.changed }
            hash.update(data: try encoder.encode(registry))
            hash.update(data: try encoder.encode(header))
            let rows = try BookSection.filter(Column("module_id") == id).order(Column.rowID).fetchCursor(db)
            while let row = try rows.next() { hash.update(data: try encoder.encode(row)) }
        case .translation:
            try hashRows("translations", owner: "id")
            for table in ["translation_books", "translation_verses", "translation_headings"] {
                try hashRows(table, owner: "translation_id")
            }
        case .commentary:
            for table in ["modules", "commentary_series", "commentary_books", "commentary_units", "commentary_front_matter"] {
                let owner = table == "modules" || table == "commentary_series" ? "id" : "module_id"
                try hashRows(table, owner: owner)
            }
        case .dictionary:
            // Include the bibliography, derived search text, article order
            // and media. The phone's Codable records omit several of these.
            for shape in LampModuleCompiledSchema.tables(for: .dictionary) {
                guard let landing = CompiledModuleLanding.table(shape.table, of: kind) else {
                    throw LibraryConversion.Failure.unsupported
                }
                let header = landing.destination == "modules"
                let owner = header ? "id" : "module_id"
                let names = shape.columns.filter { landing.notKept[$0] == nil }
                    + (header ? ["file_path", "file_hash", "is_editable"] : [])
                let columns = names.map(\.quotedDatabaseIdentifier).joined(separator: ", ")
                hash.update(data: Data(shape.table.utf8))
                let rows = try String.fetchCursor(db, sql: """
                    SELECT json_array(\(columns)) FROM \(landing.destination.quotedDatabaseIdentifier)
                    WHERE \(owner) = ? ORDER BY rowid
                    """, arguments: [id])
                while let row = try rows.next() { hash.update(data: Data(row.utf8)) }
            }
        case .quiz:
            guard let header = try QuizModule.fetchOne(db, key: id) else { throw LibraryConversion.Failure.changed }
            hash.update(data: try encoder.encode(header))
            let rows = try QuizQuestion.filter(Column("quiz_module_id") == id).order(Column("id")).fetchCursor(db)
            while let row = try rows.next() { hash.update(data: try encoder.encode(row)) }
        case .plan:
            guard let header = try Plan.fetchOne(db, key: id) else { throw LibraryConversion.Failure.changed }
            hash.update(data: try encoder.encode(header))
            // Plan omits the attribution that copyCompiled also preserves.
            guard let row = try Row.fetchOne(db, sql: "SELECT source, license, file_path FROM plans WHERE id = ?",
                                             arguments: [id]) else { throw LibraryConversion.Failure.changed }
            let fields: [String?] = [row["source"], row["license"], row["file_path"]]
            hash.update(data: try encoder.encode(fields))
            let days = try PlanDay.filter(Column("plan_id") == id).order(Column("day")).fetchCursor(db)
            while let day = try days.next() { hash.update(data: try encoder.encode(day)) }
        default: throw LibraryConversion.Failure.unsupported
        }
        return Data(hash.finalize()).base64EncodedString()
    }

    // A server copy can disagree with the old registration. Check it
    // before installing anything or placing any pictures.
    static func editableBook(at url: URL, id: String) throws -> Bool {
        var configuration = Configuration()
        configuration.readonly = true
        let queue = try DatabaseQueue(path: url.path, configuration: configuration)
        return try queue.read { db in
            guard let book = try BookModule.fetchOne(db, key: id) else { throw LibraryConversion.Failure.identity }
            return book.isEditable != 0
        }
    }

    static func checkCounts(in database: ModuleDatabase, phone: PhoneLibrary, kind: ModuleType, id: String) throws {
        switch kind {
        case .translation:
            // Compact files expose these names as TEMP views. A shared
            // file can omit a child table entirely when it has no rows.
            func counts(_ db: Database, wholeFile: Bool) throws -> [Int] {
                func count(_ table: String, owner: String) throws -> Int {
                    let scoped = try Int.fetchOne(db, sql: "SELECT COUNT(*) FROM \(table) WHERE \(owner) = ? COLLATE BINARY",
                                                  arguments: [id]) ?? 0
                    if wholeFile, try Int.fetchOne(db, sql: "SELECT COUNT(*) FROM \(table)") != scoped {
                        throw LibraryConversion.Failure.counts
                    }
                    return scoped
                }
                guard try count("translations", owner: "id") == 1 else { throw LibraryConversion.Failure.counts }
                return try ["translation_books", "translation_verses", "translation_headings"].map { table in
                    guard try db.tableExists(table) || db.viewExists(table) else { return 0 }
                    return try count(table, owner: "translation_id")
                }
            }
            let expected = try database.read { try counts($0, wholeFile: false) }
            try phone.read(moduleID: id, kind: kind) { db in
                let shared = try db.tableExists("translations", in: "main") || db.viewExists("translations", in: "main")
                guard try counts(db, wholeFile: shared) == expected else { throw LibraryConversion.Failure.counts }
            }
        case .book:
            let count = try database.read { try BookSection.filter(Column("module_id") == id).fetchCount($0) }
            try phone.read(moduleID: id, kind: .book) { db in
                guard try BookModule.fetchCount(db) == 1, try BookModule.fetchOne(db, key: id)?.isEditable == 0,
                      try BookSection.fetchCount(db) == count,
                      try BookSection.filter(Column("module_id") == id).fetchCount(db) == count
                else { throw LibraryConversion.Failure.counts }
            }
        case .commentary:
            func counts(_ db: Database, scoped: Bool) throws -> [Int] {
                try LampModuleCompiledSchema.tables(for: .commentary).map { shape in
                    guard try db.tableExists(shape.table) else { return 0 }
                    let condition = scoped ? " WHERE module_id = ?" : ""
                    return try Int.fetchOne(db, sql: "SELECT COUNT(*) FROM \(shape.table)\(condition)",
                                            arguments: scoped ? [id] : []) ?? 0
                }
            }
            let (series, expected) = try database.read {
                (try ModuleRebuild.commentarySeries(id, in: $0, schema: "main"), try counts($0, scoped: true))
            }
            try phone.read(moduleID: id, kind: kind) { db in
                guard try db.tableExists("series_meta", in: "main") == series, expected.first != 0,
                      try counts(db, scoped: !series) == expected else { throw LibraryConversion.Failure.counts }
                if series {
                    guard try db.tableExists("module_format"),
                          try Int.fetchOne(db, sql: "SELECT COUNT(*) FROM series_meta WHERE id = ?", arguments: [id]) == 1,
                          try Int.fetchOne(db, sql: """
                            SELECT COUNT(*) FROM module_format
                            WHERE module_id = ? AND module_type = 'commentary' AND format_version != ''
                            """, arguments: [id]) == 1 else { throw LibraryConversion.Failure.identity }
                }
            }
        case .dictionary:
            func counts(_ db: Database) throws -> [Int] {
                try ["dictionary_entries", "dictionary_articles"].map { table in
                    guard try db.tableExists(table) else { return 0 }
                    return try Int.fetchOne(db, sql: "SELECT COUNT(*) FROM \(table) WHERE module_id = ?", arguments: [id]) ?? 0
                }
            }
            let expected = try database.read(counts)
            try phone.read(moduleID: id, kind: .dictionary) { db in
                let legacy = try db.tableExists("module_meta") || db.viewExists("module_meta")
                let table = legacy ? "module_meta" : "module_metadata"
                guard try Int.fetchOne(db, sql: "SELECT COUNT(*) FROM \(table) WHERE id = ?", arguments: [id]) == 1,
                      try counts(db) == expected else { throw LibraryConversion.Failure.counts }
            }
        case .quiz:
            let counts = try database.read { db in
                (headers: try QuizModule.filter(Column("id") == id).fetchCount(db),
                 questions: try QuizQuestion.filter(Column("quiz_module_id") == id).fetchCount(db))
            }
            try phone.read(moduleID: id, kind: .quiz) { db in
                guard try QuizModule.fetchCount(db) == counts.headers, try QuizModule.fetchOne(db, key: id) != nil,
                      try QuizQuestion.fetchCount(db) == counts.questions else { throw LibraryConversion.Failure.counts }
            }
        case .plan:
            let days = try database.read { try PlanDay.filter(Column("plan_id") == id).fetchCount($0) }
            try phone.read(moduleID: id, kind: .plan) { db in
                guard try Plan.fetchCount(db) == 1, try Plan.fetchOne(db, key: id) != nil,
                      try PlanDay.fetchCount(db) == days else { throw LibraryConversion.Failure.counts }
            }
        default: throw LibraryConversion.Failure.unsupported
        }
    }

    /// Whether the store holds nothing of the kind: no module, no row of one
    /// left without it, and no word for a server about either.
    static func isEmpty(_ kind: ModuleType, in db: Database) throws -> Bool {
        guard try !Selection.everything(of: kind).hasRows(in: db),
              try Int.fetchOne(db, sql: "SELECT 1 FROM sync_pending_module_publications WHERE type = ? LIMIT 1",
                               arguments: [kind.rawValue]) == nil else { return false }
        let paths = try String.fetchCursor(db, sql: "SELECT path FROM sync_file_records UNION ALL SELECT path FROM sync_pending_manifest_changes")
        while let path = try paths.next() {
            if holds(path, of: kind) { return false }
            switch (kind, LampSyncFolderLayout.kind(of: path)) {
            case (.devotional, .writingDocument), (.devotional, .writingReview): return false
            default: break
            }
        }
        return true
    }

    /// Whether a sync path, by whichever name, is for one of the kind's modules
    /// or its pictures.
    static func holds(_ path: String, of kind: ModuleType) -> Bool {
        let path = NotesSyncSnapshot.currentPath(path).string
        if LibrarySyncPass.moduleType(of: path) == kind { return true }
        return switch (kind, LampSyncFolderLayout.kind(of: path)) {
        case (.notes, .noteMedia), (.devotional, .devotionalMedia), (.book, .bookMedia),
             (.commentary, .commentaryMedia), (.dictionary, .dictionaryMedia): true
        default: false
        }
    }

    /// The notes a module has on a verse. It can have several.
    static func notes(of module: String, onVerse verse: Int, in db: Database) throws -> Set<LampExactID> {
        Set(try String.fetchAll(db, sql: "SELECT id FROM note_entries WHERE module_id = CAST(? AS TEXT) AND verse_id = ?",
                                arguments: [Data(module.utf8), verse]).map(LampExactID.init))
    }
}

extension ConversionInventory {
    // The same predicates select the source fingerprint, the copy, and the
    // rows rechecked in the claim transaction. Never decode a damaged model.
    struct Selection: Codable {
        let kind: ModuleType
        let id: String
        var item: String?
        var conflict: String?
        var verseID: Int?
        /// Every row of the kind, in any module or in none.
        var all: Bool?
        /// The rows of the kind that no module of it has.
        var loose: Bool?
        var whole: Bool { item == nil && conflict == nil && loose != true }
        var sweeps: Bool { all == true || loose == true }

        static func everything(of kind: ModuleType) -> Self { Self(kind: kind, id: "", all: true) }
        /// What selecting every module of the kind would leave behind.
        static func rest(of kind: ModuleType) -> Self { Self(kind: kind, id: "", loose: true) }

        struct Stamp: Codable, Equatable {
            let counts: [String: Int]
            let fingerprint: String
            var hasRows: Bool { counts.values.contains { $0 > 0 } }
        }

        /// Every table that has only rows of the kind, by the column that says
        /// whose each is.
        private var owned: [(table: String, column: String)] {
            switch kind {
            case .highlights: [("highlight_sets", "module_id"), ("highlights", "set_id"), ("highlight_themes", "set_id")]
            case .notes: [("note_entries", "module_id")]
            case .devotional: [("devotional_entries", "module_id")]
            case .quiz: [("quiz_modules", "id"), ("quiz_questions", "quiz_module_id")]
            case .plan: [("plans", "id"), ("plan_days", "plan_id")]
            case .dictionary: [("dictionary_entries", "module_id"), ("dictionary_articles", "module_id")]
            case .book: [("book_modules", "id"), ("book_sections", "module_id")]
            case .commentary: [("commentary_series", "id"), ("commentary_books", "module_id"), ("commentary_units", "module_id"),
                               ("commentary_front_matter", "module_id")]
            case .translation: [("translations", "id"), ("translation_books", "translation_id"),
                                ("translation_verses", "translation_id"), ("translation_headings", "translation_id")]
            }
        }

        private var isPersonal: Bool { PersonalConversionPreflight.kinds.contains(kind) }

        /// These move with no writing, not even one they name. No version wrote any.
        private var unowned: [(String, String)] {
            kind == .devotional ? ["devotional_media", "devotional_publications", "devotional_subscriptions"].map { ($0, "1") } : []
        }

        private var everyTable: [(String, String)] {
            // The app's own translations can be rows here, and don't move.
            let bundled = "(SELECT id FROM translations WHERE is_bundled != 0)"
            var tables = [("modules", "type = :type")] + owned.map {
                ($0.table, kind == .translation ? "COALESCE(\($0.column) IN \(bundled), 0) = 0" : "1")
            }
            tables += unowned
            tables.append(("sync_pending_module_conflicts", "type = :type"))
            if isPersonal {
                let kinds = PersonalConversionPreflight.ledgerKinds(kind).map { "'\($0.rawValue)'" }
                tables.append(("personal_sync_ledger", "kind IN (\(kinds.joined(separator: ",")))"))
            }
            return tables
        }

        /// The negation of what `tables` selects for any one module, cast the
        /// same way, so that no row is in both or in neither. A table it
        /// selects nothing of is here whole.
        private var tablesOfNoModule: [(String, String)] {
            let registry: String? = switch kind {
            case .quiz: "quiz_modules"
            case .plan: "plans"
            case .translation: "translations"
            default: nil
            }
            let modules = "SELECT CAST(CAST(id AS BLOB) AS TEXT) FROM \(registry ?? "modules") WHERE typeof(id) = 'text'"
                + (registry == nil ? " AND type = :type" : "")
            func outside(_ column: String, _ owners: String) -> String { "COALESCE(\(column) IN (\(owners)), 0) = 0" }
            var tables = owned.map { table, column in
                (table, outside(column, column == "set_id" ? "SELECT id FROM highlight_sets WHERE module_id IN (\(modules))" : modules))
            }
            if registry == nil { tables.append(("modules", "type = :type AND \(outside("id", modules))")) }
            let ledger = kind == .highlights
                ? Self.highlightLedger(tables.prefix(owned.count).map { "SELECT \($0 == "highlight_sets" ? "id" : "set_id AS id") FROM \($0) WHERE \($1)" }
                    .joined(separator: " UNION "))
                : "kind = '\(kind == .notes ? "note" : "devotional")' AND item_key IN (SELECT id FROM \(tables[0].0) WHERE \(tables[0].1))"
            if isPersonal { tables.append(("personal_sync_ledger", ledger)) }
            if kind == .notes || kind == .devotional {
                tables.append(("sync_pending_module_conflicts", "type = :type AND \(outside("module_id", modules))"))
            }
            let ordinary = Set(Self(kind: kind, id: "").tables.map(\.0))
            return tables + everyTable.filter { !ordinary.contains($0.0) }
        }

        private static func highlightLedger(_ sets: String) -> String {
            """
            (kind = 'highlightSet' AND item_key IN (\(sets))) OR
            (kind IN ('highlight', 'highlightTheme') AND EXISTS (
              SELECT 1 FROM (\(sets)) s WHERE typeof(s.id) = 'text' AND substr(item_key, 1, length(s.id) + 1) = s.id || char(31)))
            """
        }

        private var arguments: StatementArguments {
            ["owner": Data(id.utf8), "item": Data((item ?? conflict ?? "").utf8), "type": kind.rawValue]
        }

        private var tables: [(String, String)] {
            if all == true { return everyTable }
            if loose == true { return tablesOfNoModule }
            let owner = "CAST(:owner AS TEXT)"
            let key = "CAST(:item AS TEXT)"
            let header = "id = \(owner)"
            let child = "module_id = \(owner)"
            let module = ("modules", "\(header) AND type = :type")
            let pending = "\(child) AND type = :type"
            if conflict != nil { return [("sync_pending_module_conflicts", "\(pending) AND entry_key = \(key)")] }
            switch kind {
            case .translation:
                return [("translations", header)] + ["translation_books", "translation_verses", "translation_headings"]
                    .map { ($0, "translation_id = \(owner)") }
            case .book:
                return [module, ("book_modules", header), ("book_sections", child)]
            case .dictionary:
                return [module, ("dictionary_entries", child), ("dictionary_articles", child)]
            case .commentary:
                return [module, ("commentary_series", header), ("commentary_books", child),
                        ("commentary_units", child), ("commentary_front_matter", child)]
            case .quiz:
                return [("quiz_modules", header), ("quiz_questions", "quiz_module_id = \(owner)")]
            case .plan:
                return [("plans", header), ("plan_days", "plan_id = \(owner)")]
            case .highlights:
                let sets = "SELECT id FROM highlight_sets WHERE \(child)"
                return [module, ("highlight_sets", child), ("highlights", "set_id IN (\(sets))"),
                        ("highlight_themes", "set_id IN (\(sets))"), ("personal_sync_ledger", Self.highlightLedger(sets))]
            case .notes, .devotional:
                let entries = kind == .notes ? "note_entries" : "devotional_entries"
                let selected = whole ? child : "\(child) AND id = \(key)"
                let entryKey = kind == .notes ? "CAST(verse_id AS TEXT)" : "id"
                let conflicts = whole ? pending : "\(pending) AND entry_key IN (SELECT \(entryKey) FROM \(entries) WHERE \(selected))"
                let ledgerKind = kind == .notes ? "note" : "devotional"
                var result = whole ? [module] : []
                result.append((entries, selected))
                result.append(("sync_pending_module_conflicts", conflicts))
                result.append(("personal_sync_ledger", "kind = '\(ledgerKind)' AND item_key IN (SELECT id FROM \(entries) WHERE \(selected))"))
                return result
            }
        }

        func hasRows(in db: Database) throws -> Bool {
            try tables.contains { table, predicate in
                try db.tableExists(table)
                    && Int.fetchOne(db, sql: "SELECT 1 FROM \(table) WHERE \(predicate) LIMIT 1", arguments: arguments) != nil
            }
        }

        func stamp(in db: Database, exported: Bool = false) throws -> Stamp {
            var hash = SHA256()
            var counts: [String: Int] = [:]
            for (table, predicate) in tables {
                if sweeps, try !db.tableExists(table) { continue }
                // Include SQLite storage classes, embedded NULs and binary conflict payloads.
                let columns = try db.columns(in: table).map { column -> String in
                    let name = column.name.quotedDatabaseIdentifier
                    hash.update(data: Data((column.name + "\0").utf8))
                    return "typeof(\(name)), CASE typeof(\(name)) WHEN 'real' THEN printf('%!.26g', \(name)) ELSE hex(\(name)) END"
                }
                hash.update(data: Data((table + "\0").utf8))
                let rows = try String.fetchCursor(db, sql: """
                    SELECT json_array(\(columns.joined(separator: ","))) FROM \(table)
                    WHERE \(exported ? "1" : predicate) ORDER BY rowid
                    """, arguments: exported ? [] : arguments)
                var count = 0
                while let row = try rows.next() {
                    try Task.checkCancellation()
                    hash.update(data: Data(row.utf8))
                    count += 1
                }
                counts[table] = count
            }
            return Stamp(counts: counts, fingerprint: Data(hash.finalize()).base64EncodedString())
        }

        func copy(from source: URL, to destination: URL, expected: Stamp) throws {
            let queue = try DatabaseQueue(path: destination.path)
            try queue.writeWithoutTransaction { db in
                try db.execute(sql: "PRAGMA main.journal_mode = DELETE")
                let uri = URL(fileURLWithPath: source.path).absoluteString + "?mode=ro"
                try db.execute(sql: "ATTACH DATABASE ? AS phone", arguments: [uri])
                let tables = tables.filter { !sweeps || expected.counts[$0.0] != nil }
                // A predicate can ask another table, by a name that would
                // find the copy of it first.
                for (table, _) in tables { try db.execute(sql: "CREATE TEMP VIEW \(table) AS SELECT * FROM phone.\(table)") }
                try db.inTransaction(.deferred) {
                    for (table, predicate) in tables {
                        try Task.checkCancellation()
                        try db.execute(sql: """
                            CREATE TABLE main.\(table) AS SELECT * FROM phone.\(table)
                            WHERE \(predicate) ORDER BY rowid
                            """, arguments: arguments)
                    }
                    return .commit
                }
                for (table, _) in tables { try db.execute(sql: "DROP VIEW temp.\(table)") }
                try db.execute(sql: "DETACH DATABASE phone")
                guard try stamp(in: db, exported: true) == expected else { throw LibraryConversion.Failure.counts }
            }
            try queue.close()
        }

        /// Whether a copy, once in its place, still has what was copied.
        func isKept(in copy: URL, as expected: Stamp) throws -> Bool {
            var config = Configuration()
            config.readonly = true
            let queue = try DatabaseQueue(path: copy.path, configuration: config)
            defer { try? queue.close() }
            return try queue.read { try stamp(in: $0, exported: true) } == expected
        }

        /// Its rows' keys on record, or only those of rows the person `saved`
        /// and hasn't deleted since. Installs and updates record neither.
        func ledgerKeys(in db: Database, saved: Bool = false) throws -> Set<PersonalConversion.Key> {
            guard let (_, predicate) = tables.first(where: { $0.0 == "personal_sync_ledger" }) else { return [] }
            let live = "present_since IS NOT NULL AND (deleted_at IS NULL OR present_since > deleted_at)"
            let rows = try Row.fetchAll(db, sql: """
                SELECT kind, CAST(item_key AS BLOB) AS item_key FROM personal_sync_ledger WHERE (\(predicate)) AND \(saved ? live : "1")
                """, arguments: arguments)
            return Set(try rows.map { row in
                guard let kind = LampPersonalItemKind(rawValue: row["kind"]) else { throw PersonalConversion.Failure.invalidLedger }
                return PersonalConversion.Key(kind, row["item_key"])
            })
        }

        func name(in db: Database) throws -> String {
            if all == true { return kind.displayName }
            if loose == true { return "Parts with no module" }
            let (table, predicate) = tables[0]
            let column = conflict != nil ? nil : item != nil ? "title" : "name"
            if let column, let name = try String.fetchOne(db, sql: "SELECT \(column) FROM \(table) WHERE \(predicate)",
                                                         arguments: arguments), !name.isEmpty { return name }
            return item ?? conflict ?? id
        }

        // A legacy note ID need not contain its verse. Resolve it from
        // the same rows that supply the receipt, before copying pictures.
        mutating func resolveVerse(in db: Database) throws {
            guard kind == .notes, item != nil else { return }
            let (table, predicate) = tables[0]
            guard let verse = try Int.fetchOne(db, sql: "SELECT verse_id FROM \(table) WHERE \(predicate)",
                                               arguments: arguments) else { throw LibraryConversion.Failure.changed }
            verseID = verse
        }

        func pictures(in documents: URL) -> URL? {
            guard conflict == nil, Self.component(id) else { return nil }
            let cache = ModuleMediaStorage(documentsURL: documents)
            switch kind {
            case .book: return cache.bookFolders(for: id).read.first
            case .dictionary: return cache.dictionaryFolders(for: id, among: []).read.first
            case .commentary: return cache.commentaryFolders(for: id, among: []).read.first
            case .notes, .devotional:
                let directory = kind == .notes ? LampSyncFolderLayout.noteMediaDirectory : LampSyncFolderLayout.devotionalMediaDirectory
                let module = documents.appendingPathComponent(directory).appendingPathComponent(id)
                guard let item else { return module }
                if kind == .notes {
                    return verseID.map { NoteMedia.folder(moduleId: id, verseId: $0, documents: documents) }
                }
                return Self.component(item) ? module.appendingPathComponent(item) : nil
            default: return nil
            }
        }

        static func component(_ value: String) -> Bool {
            !value.isEmpty && value != "." && value != ".." && !value.utf8.contains { $0 == 47 || $0 == 92 || $0 == 0 }
        }
    }
}

extension Row {
    /// An ID selected as a BLOB. GRDB reads TEXT only as far as a NUL.
    func exactID(_ name: String) -> LampExactID { LampExactID(String(decoding: self[name] as Data, as: UTF8.self)) }
}

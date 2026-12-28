import Foundation
import GRDB
import LampCore
import LampModuleKit
import XCTest
@testable import Lamp_Bible

/// Only usermodules.db converges. The phone's separate UserData/user.db
/// stays in service for settings and the userSettings part of the bundle.
enum UserModulesInventory {
    enum Destination {
        // A compiled table in Modules/<key>.lamp and its Databases/<key>.sqlite copy.
        case module(String, of: ModuleType, filling: [String: String] = [:])
        // A missing column name can still round-trip through a different
        // representation. The dry run compares those values on export.
        case userData(String, dropping: [String: String] = [:], comparing: [String: String] = [:])
        case file(String, dropping: [String: String])
        case stays(String)
        case dropped(String)
        case undecided(String, compiledContent: String? = nil)
    }

    // ModuleSyncManager copies series_meta by explicit SQL outside CompiledModuleLanding.
    static let seriesColumns = [
        "id", "name", "abbreviation", "description", "editor", "publisher", "testament", "language", "website",
        "editor_preface_json", "introduction_json", "abbreviations_json", "bibliography_json", "volumes_json"
    ]

    private static let shadows = ["config", "data", "docsize", "idx"]
    static let tables: [String: Destination] = {
        let unused = Destination.dropped("never written: created in c551c62, no writer in any version")
        // The content table is known. Treat the registry decision identically
        // for all four, even though quiz_modules has no separate install stamps.
        let registry = "Where does the phone keep its registration for this module, including any path, hash and dates?"
        let translationID = "The containing translation_meta.id supplies the translation_id at import."
        var tables: [String: Destination] = [
            "grdb_migrations": .dropped("GRDB migration history describes only the phone schema."),
            "sqlite_sequence": .dropped("SQLite maintains each destination's own row ID counters."),
            "library_claims": .stays("""
                The phone needs to know which store owns each kind until the old store retires in stage 7.
                The fixture represents the old store before conversion, so it has no claims.
                """),

            "modules": .undecided("""
                \(registry) Dictionary metadata goes to module_metadata. Other read-only kinds
                carry their own metadata. Personal editable records go to editable_modules.
                """, compiledContent: "module_metadata"),
            "quiz_modules": .undecided(registry, compiledContent: "quiz_modules"),
            "quiz_questions": .module("quiz_questions", of: .quiz),
            "plans": .undecided(registry, compiledContent: "plans"),
            "plan_days": .module("plan_days", of: .plan),
            "book_modules": .module("book_modules", of: .book),
            "book_sections": .module("book_sections", of: .book),
            "dictionary_entries": .module("dictionary_entries", of: .dictionary),
            "dictionary_articles": .module("dictionary_articles", of: .dictionary),
            "commentary_series": .module("series_meta", of: .commentary),
            "commentary_books": .module("commentary_books", of: .commentary),
            "commentary_units": .module("commentary_units", of: .commentary),
            "commentary_front_matter": .module("commentary_front_matter", of: .commentary),
            "translations": .undecided(registry, compiledContent: "translation_meta"),
            "translation_books": .module("books", of: .translation, filling: [
                "translation_id": translationID,
                "book_number": "The compiled books.id is the number. The phone prefixes its own id with the translation."
            ]),
            "translation_verses": .module("verses", of: .translation, filling: ["translation_id": translationID]),
            "translation_headings": .module("headings", of: .translation, filling: ["translation_id": translationID]),

            // Collections and editable modules keep their own module_id.
            // Read-only modules retain their entry tables in installed files.
            "note_entries": .userData("personal_notes", dropping: [
                "record_change_tag": PersonalConversionDryRun.notKept["record_change_tag"]!
            ], comparing: [
                "search_text": "Rebuilt from title, text and footnotes on export."
            ]),
            "devotional_entries": .userData("personal_devotionals", dropping: PersonalConversionDryRun.notKept, comparing: [
                "date": "Stored as devotional_date.",
                "tags": "Stored as tags_json. An absent list exports as an empty string.",
                "summary_json": "Compare the summary text and count lost structure in richSummary.",
                "footnotes_json": "Compare the footnote text and count lost structure in flattenedFootnotes.",
                "search_text": "Compare the rebuilt text and count projected changes in searchTextChanged."
            ]),
            "devotional_media": unused,
            "devotional_publications": unused,
            "devotional_subscriptions": unused,
            "devotional_collection_changes": .dropped("""
                Local cache invalidation counters. Core starts fresh with personal_revisions
                and builds its own export caches.
                """),
            "highlight_sets": .userData("highlight_sets"),
            "highlights": .userData("highlights"),
            "highlight_themes": .userData("highlight_themes", dropping: [
                "id": "Derived from set_id, color and style, the composite primary key in core."
            ]),
            "personal_sync_ledger": .userData("personal_sync_ledger"),

            "sync_file_records": .file(".lamp-sync-file-records.json", dropping: [
                "updated_at": "Local bookkeeping. Core keeps the digest, revisions and offers by source and path."
            ]),
            "sync_pending_manifest_changes": .undecided("""
                .lamp-sync-removed-modules.json records removal times by path. It lacks
                the source and revision of a deletion and the queued writes and replacements.
                """),
            "sync_pending_module_publications": .undecided("""
                A request to publish can predate any upload. Core's pendingRevision
                describes a completed upload. Where do outstanding requests go?
                """),
            "sync_pending_module_conflicts": .userData("sync_conflicts", dropping: [
                "type": "Mapped to the personal item kind.",
                "module_id": "Part of the note key or the incoming writing in payload_json.",
                "entry_key": "Core keys by id, the module's note ID or the writing ID.",
                "payload": "The cloud copy becomes payload_json. Core reads the local copy live."
            ]),
            "sync_backend_transition": .stays("""
                Older builds recorded an interrupted provider switch here. SyncCoordinator
                carries it to the local user.db journal before restoring the provider.
                """)
        ]

        // Enumerate the exact FTS5 families here independently of sqlite_master.
        // Only the writing index stores a copy of the content. All others index
        // external rows. Even an unexpected shadow table must fail the guard.
        let indexes = [
            "translation_verses_fts", "dictionary_fts", "dictionary_articles_fts",
            "commentary_units_fts", "commentary_front_matter_fts", "book_sections_fts",
            "note_fts", "devotional_entries_fts"
        ]
        for index in indexes {
            tables[index] = .dropped("Search is rebuilt from the migrated content.")
            for suffix in shadows {
                tables["\(index)_\(suffix)"] = .dropped("FTS5 builds this shadow table for \(index).")
            }
        }
        tables["devotional_entries_fts_content"] = .dropped("FTS5 copy of fields from devotional_entries.")
        return tables
    }()

    // SearchIndexRepair swaps external-content indexes. Only these names
    // may be present or absent independently of the migration version.
    private static let leftovers: Set<LampExactID> = {
        var names = Set<LampExactID>()
        for index in ExternalContentSearchIndex.all {
            for phase in ["rebuild", "stale"] {
                let base = "\(index.name)_\(phase)"
                names.insert(LampExactID(base))
                for suffix in shadows { names.insert(LampExactID("\(base)_\(suffix)")) }
            }
        }
        return names
    }()

    static func checked(in db: Database) throws -> [String: Destination] {
        let names = try String.fetchAll(db, sql: "SELECT name FROM sqlite_master WHERE type = 'table'")
        let actual = Set(names.map(LampExactID.init))
        let listed = Set(tables.keys.map(LampExactID.init))
        var result = tables
        for table in actual.subtracting(listed).sorted() {
            if leftovers.contains(table) {
                result[table.string] = .dropped("repair leftovers, cleared by clearLeftovers")
            } else {
                XCTFail("Missing usermodules.db inventory entry for \(table)")
            }
        }
        for table in listed.subtracting(actual).sorted() {
            XCTFail("Stale usermodules.db inventory entry for \(table)")
        }
        return result
    }
}

final class LibraryClaimsTests: XCTestCase {
    func testMigrationCreatesEmptyClaimsTable() throws {
        let store = try UserModulesFixture.empty(in: self)
        try store.read { db in
            let migrations = try String.fetchSet(db, sql: "SELECT identifier FROM grdb_migrations")
            XCTAssertTrue(migrations.contains("v49_dictionary_article_media"))
            XCTAssertTrue(migrations.contains("v49_library_claims"))
            let columns = try db.columns(in: "library_claims")
            XCTAssertEqual(columns.map(\.name), ["kind", "claimed_at"])
            XCTAssertEqual(columns.map(\.type), ["TEXT", "INTEGER"])
            XCTAssertEqual(try db.primaryKey("library_claims").columns, ["kind"])
            XCTAssertTrue(try XCTUnwrap(columns.last).isNotNull)
            XCTAssertEqual(try Int.fetchOne(db, sql: "SELECT COUNT(*) FROM library_claims"), 0)
        }
        XCTAssertFalse(ModuleType.allCases.contains { store.isClaimed($0) })
    }

    func testMigrationKeepsClaimsFromAnEarlierIdentifier() throws {
        let store = try UserModulesFixture.empty(in: self)
        try store.write { db in
            try db.execute(sql: """
                INSERT INTO library_claims VALUES ('quiz', 1);
                UPDATE grdb_migrations SET identifier = 'draft_library_claims'
                WHERE identifier = 'v49_library_claims'
                """)
        }

        let reopened = try ModuleDatabase(at: store.fileURL)
        XCTAssertNil(reopened.setAsideFolder)
        XCTAssertTrue(reopened.isClaimed(.quiz))
        XCTAssertTrue(try reopened.read { try reopened.migrator.hasCompletedMigrations($0) })
    }

    func testCorruptClaimsAreSetAsideOnOpen() throws {
        let store = try UserModulesFixture.empty(in: self)
        let url = store.documentsURL.appendingPathComponent("corrupt.db")
        try store.writeWithoutTransaction { db in
            try db.execute(sql: "INSERT INTO library_claims VALUES ('quiz', 1)")
            try db.execute(sql: "VACUUM INTO ?", arguments: [url.path])
        }

        // Damage only the claims B-trees in the closed copy. SQLite can
        // read kind from either the table or its covering primary key index.
        let queue = try DatabaseQueue(path: url.path)
        let offsets = try queue.read { db in
            let size = try XCTUnwrap(Int.fetchOne(db, sql: "PRAGMA page_size"))
            let pages = try Int.fetchAll(db, sql: """
                SELECT rootpage FROM sqlite_master WHERE tbl_name = 'library_claims' AND rootpage > 0
                """)
            return pages.map { UInt64(($0 - 1) * size) }
        }
        try queue.close()
        let file = try FileHandle(forWritingTo: url)
        for offset in offsets {
            try file.seek(toOffset: offset)
            try file.write(contentsOf: Data([0]))
        }
        try file.close()

        XCTAssertThrowsError(try ModuleDatabase(readOnlyAt: url)) { error in
            XCTAssertEqual((error as? GRDB.DatabaseError)?.resultCode, .SQLITE_CORRUPT)
        }
        let reopened = try ModuleDatabase(at: url)
        XCTAssertNotNil(reopened.setAsideFolder)
        XCTAssertFalse(reopened.isClaimed(.quiz))
        XCTAssertTrue(try reopened.read { try $0.tableExists("library_claims") })
    }

    func testSetupLoadsClaimsAndOnlyThePostCommitUpdateChangesMemory() throws {
        let store = try UserModulesFixture.empty(in: self)
        try store.write { db in
            try db.execute(sql: "INSERT INTO library_claims VALUES ('quiz', 1), ('plan', 2)")
        }
        XCTAssertFalse(store.isClaimed(.quiz))

        let reopened = try ModuleDatabase(at: store.fileURL)
        XCTAssertTrue(reopened.isClaimed(.quiz))
        XCTAssertTrue(reopened.isClaimed(.plan))
        XCTAssertFalse(reopened.isClaimed(.book))
        try reopened.write { db in
            try db.execute(sql: "INSERT INTO library_claims VALUES ('book', 3)")
        }
        XCTAssertFalse(reopened.isClaimed(.book))
        reopened.didCommitLibraryClaim(.book, generation: reopened.generation)
        XCTAssertTrue(reopened.isClaimed(.book))
        XCTAssertTrue(reopened.isClaimed(.quiz))
        XCTAssertFalse(store.isClaimed(.book))
    }

    func testResetForgetsClaims() throws {
        let store = try UserModulesFixture.empty(in: self)
        try store.write { try $0.execute(sql: "INSERT INTO library_claims VALUES ('quiz', 1)") }
        store.didCommitLibraryClaim(.quiz, generation: store.generation)
        XCTAssertTrue(store.isClaimed(.quiz))
        // A separate queue stands in for the old file, so its real commit
        // callback can run after reset without racing a close in the test.
        let old = try UserModulesFixture.empty(in: self)
        try old.write { db in
            try store.recordClaim(.book, in: db)
            try store.forceResetDatabase()
        }
        XCTAssertFalse(store.isClaimed(.quiz))
        XCTAssertFalse(store.isClaimed(.book))
    }

    func testReadOnlyPreflightLoadsExistingClaims() throws {
        let store = try UserModulesFixture.empty(in: self)
        try store.write { try $0.execute(sql: "INSERT INTO library_claims VALUES ('quiz', 1)") }
        let reader = try ModuleDatabase(readOnlyAt: store.fileURL)
        XCTAssertTrue(reader.isClaimed(.quiz))
        XCTAssertFalse(reader.isClaimed(.plan))
    }

    func testReadOnlyPreflightCanOpenBeforeClaimsExist() throws {
        let store = try UserModulesFixture.empty(in: self)
        let url = store.fileURL.deletingLastPathComponent().appendingPathComponent("old.db")
        let queue = try DatabaseQueue(path: url.path)
        try store.migrator.migrate(queue, upTo: "v49_dictionary_article_media")
        try queue.close()

        let reader = try ModuleDatabase(readOnlyAt: url)
        XCTAssertTrue(reader.readOnly)
        XCTAssertFalse(try reader.read { try $0.tableExists("library_claims") })
    }

    func testOlderMigratorsPreserveUserRowsAndUnknownClaimsMigration() throws {
        let store = try UserModulesFixture.empty(in: self)
        try store.write { db in
            try db.execute(sql: "INSERT INTO quiz_modules (id, plan_id, name) VALUES ('q', 'p', 'Keep me')")
            try db.execute(sql: "INSERT INTO library_claims VALUES ('quiz', 123)")
        }
        let queue = try DatabaseQueue(path: store.fileURL.path)
        defer { try? queue.close() }
        let quiz = "SELECT name FROM quiz_modules WHERE id = 'q'"
        let claim = "SELECT claimed_at FROM library_claims WHERE kind = 'quiz'"
        // All earlier migrations have already run. Only the identifiers
        // matter when GRDB decides whether an older build can reopen this file.
        let identifiers = store.migrator.migrations
        func through(_ last: String) throws -> DatabaseMigrator {
            let end = try XCTUnwrap(identifiers.firstIndex(of: last))
            var old = DatabaseMigrator()
            for identifier in identifiers[...end] {
                old.registerMigration(identifier) { _ in }
            }
            return old
        }

        let v48 = try through("v48_dictionary_articles")
        for old in [v48, try through("v49_dictionary_article_media")] {
            XCTAssertFalse(old.migrations.contains("v49_library_claims"))
            try old.migrate(queue)
            try queue.read { db in
                XCTAssertEqual(try String.fetchOne(db, sql: quiz), "Keep me")
                XCTAssertEqual(try Int.fetchOne(db, sql: claim), 123)
                XCTAssertTrue(try old.hasBeenSuperseded(db))
            }
            let upgraded = try ModuleDatabase(at: store.fileURL)
            XCTAssertNil(upgraded.setAsideFolder)
            XCTAssertTrue(upgraded.isClaimed(.quiz))
        }

        // With erasure enabled the identifier-only migrations rebuild neither table.
        var destructive = v48
        destructive.eraseDatabaseOnSchemaChange = true
        try destructive.migrate(queue)
        try queue.read { db in
            XCTAssertFalse(try db.tableExists("quiz_modules"))
            XCTAssertFalse(try db.tableExists("library_claims"))
        }
    }
}

final class UserModulesInventoryTests: XCTestCase {
    func testEveryMigratedTableHasAnInventoryEntry() throws {
        let store = try UserModulesFixture.empty(in: self)
        let inventory = try store.read { try UserModulesInventory.checked(in: $0) }
        guard case .stays(let reason)? = inventory["library_claims"] else {
            return XCTFail("Claims must stay with the old store until stage 7")
        }
        XCTAssertFalse(reason.isEmpty)
    }

    /// The column that says whose a row is, for every table with rows of one
    /// kind. No row can be of no module and still be left behind.
    private static let owners: [ModuleType: [String: String?]] = [
        .quiz: ["quiz_modules": "id", "quiz_questions": "quiz_module_id"],
        .plan: ["plans": "id", "plan_days": "plan_id"],
        .translation: ["translations": "id", "translation_books": "translation_id", "translation_verses": "translation_id",
                       "translation_headings": "translation_id"],
        .dictionary: ["dictionary_entries": "module_id", "dictionary_articles": "module_id"],
        .book: ["book_modules": "id", "book_sections": "module_id"],
        .commentary: ["commentary_series": "id", "commentary_books": "module_id", "commentary_units": "module_id",
                      "commentary_front_matter": "module_id"],
        .notes: ["note_entries": "module_id"],
        .devotional: ["devotional_entries": "module_id", "devotional_media": "module_id",
                      "devotional_publications": nil, "devotional_subscriptions": nil],
        .highlights: ["highlight_sets": "module_id", "highlights": "set_id", "highlight_themes": "set_id"]
    ]

    private static func tables(of kind: ModuleType) -> [String: String?] {
        let personal = PersonalConversionPreflight.kinds.contains(kind)
        return (owners[kind] ?? [:]).merging(["modules": "id", "sync_pending_module_conflicts": "module_id"]) { $1 }
            .merging(personal ? ["personal_sync_ledger": "item_key"] : [:]) { $1 }
    }

    /// Every row of a personal kind, by its type and bytes.
    static func rows(of kind: ModuleType, in file: URL) throws -> [String: [String]] {
        let queue = try DatabaseQueue(path: file.path)
        defer { try? queue.close() }
        let ledger = PersonalConversionPreflight.ledgerKinds(kind).map { "'\($0.rawValue)'" }.joined(separator: ",")
        return try queue.read { db in
            try Dictionary(uniqueKeysWithValues: tables(of: kind).keys.map { table in
                let values = try db.columns(in: table).map { "typeof(\"\($0.name)\") || hex(\"\($0.name)\")" }.joined(separator: " || ' ' || ")
                let selected = table == "personal_sync_ledger" ? "kind IN (\(ledger))"
                    : ["modules", "sync_pending_module_conflicts"].contains(table) ? "type = '\(kind.rawValue)'" : "1"
                return (table, try String.fetchAll(db, sql: "SELECT \(values) FROM \(table) WHERE \(selected)").sorted())
            })
        }
    }

    /// Whether the ordinary move reads the table for a module of the kind.
    /// What it doesn't has to be in the copy, whosever the row is.
    private static func moves(_ table: String, of kind: ModuleType) -> Bool {
        if case .dropped = UserModulesInventory.tables[table] { return false }
        return table != "sync_pending_module_conflicts" || kind == .notes || kind == .devotional
    }

    func testARowOfNoModuleIsInExactlyOneCopy() async throws {
        // Every table there is has rows of some kind, or says why none move.
        var kinds: [String: [ModuleType]] = [:]
        for kind in ModuleType.allCases { for table in Self.tables(of: kind).keys { kinds[table, default: []].append(kind) } }
        XCTAssertTrue(Set(kinds.keys).isSubset(of: UserModulesInventory.tables.keys))
        for (table, destination) in UserModulesInventory.tables where kinds[table] == nil {
            switch destination {
            case .stays: break
            case .dropped(let reason): XCTAssertFalse(reason.hasPrefix("never written"), table)
            default:
                // By a file's path, or empty once its kind is claimed: no module's rows.
                XCTAssertTrue(["sync_file_records", "sync_pending_manifest_changes", "sync_pending_module_publications"].contains(table), table)
            }
        }

        for kind in ModuleType.allCases {
            let store = try UserModulesFixture.settled(in: self, editableBook: false)
            let own: String = try store.read { db in
                try XCTUnwrap(ConversionInventory.registryOwners(in: db).first {
                    ($0["type"] as String) == kind.rawValue && !($0["bundled"] as Bool)
                })["id"]
            }
            let tables = Self.tables(of: kind)
            XCTAssertEqual(try store.read { Set(try ConversionInventory.Selection.everything(of: kind).stamp(in: $0).counts.keys) },
                           Set(tables.keys), kind.rawValue)
            /// How many copies the rows of a table are in, over every module's and the rest's.
            func copies(_ table: String, _ db: Database) throws -> Int {
                let ids = Set(try ConversionInventory.registryOwners(in: db).filter { ($0["type"] as String) == kind.rawValue }
                    .map { $0.exactID("id") })
                return try (ids.map { ConversionInventory.Selection(kind: kind, id: $0.string) } + [.rest(of: kind)])
                    .reduce(0) { try $0 + ($1.stamp(in: db).counts[table] ?? 0) }
            }
            var planted = Set<String>(), number = 7_000
            try store.writeWithoutTransaction { db in
                try db.execute(sql: "PRAGMA foreign_keys = OFF")
                for (table, owner) in tables where table != "personal_sync_ledger" {
                    let real = owner == "set_id" ? try XCTUnwrap(String.fetchOne(db, sql: "SELECT id FROM highlight_sets LIMIT 1")) : own
                    let columns = try db.columns(in: table), key = try db.primaryKey(table).columns
                    // An ID that is text names a module, even a new one.
                    var variants: [(String, DatabaseValue)] = [("blob", Data(real.utf8).databaseValue), ("null", .null)]
                    if owner != "id" {
                        variants += [("known", real.databaseValue), ("unknown", "nobody".databaseValue),
                                     ("other", (kind == .quiz ? "terms" : "practice").databaseValue),
                                     ("nul", Data((real + "\0x").utf8).databaseValue)]
                    }
                    for (variant, value) in owner == nil ? [("none", .null)] : variants {
                        if variant == "null", columns.contains(where: { $0.name == owner && $0.isNotNull }) { continue }
                        let marker = "junk \(table) \(variant)"
                        number += 1
                        let text = columns.first { $0.type == "TEXT" && $0.name != owner && $0.name != "type" }?.name
                        var names = [String](), values = [DatabaseValue](), places = [String]()
                        for column in columns {
                            let isKey = key.contains(column.name) && column.type != "INTEGER"
                            // Bound as text, it would end at the NUL.
                            places.append(column.name == owner && variant == "nul" ? "CAST(? AS TEXT)" : "?")
                            if column.name == owner { values.append(value) }
                            else if column.name == "type", table == "modules" || table == "sync_pending_module_conflicts" { values.append(kind.rawValue.databaseValue) }
                            else if column.name == text || (isKey || column.isNotNull) && column.defaultValueSQL == nil && column.type == "TEXT" {
                                values.append(marker.databaseValue)
                            } else if column.isNotNull, column.defaultValueSQL == nil {
                                values.append(column.type == "BLOB" ? Data(marker.utf8).databaseValue : number.databaseValue)
                            } else { places.removeLast(); continue }
                            names.append(column.name)
                        }
                        do {
                            try db.inSavepoint {
                                let before = try copies(table, db)
                                try db.execute(sql: "INSERT INTO \(table) (\(names.joined(separator: ","))) VALUES (\(places.joined(separator: ",")))",
                                               arguments: StatementArguments(values))
                                XCTAssertEqual(try copies(table, db), before + 1, "\(kind) \(marker)")
                                // The library has this one, and no copy.
                                return variant == "known" && Self.moves(table, of: kind) ? .rollback : .commit
                            }
                        } catch let error as GRDB.DatabaseError where variant == "null" && error.resultCode == .SQLITE_CONSTRAINT {
                            continue // A trigger refuses it.
                        }
                        if variant != "known" || !Self.moves(table, of: kind) { planted.insert(table + "|" + marker) }
                    }
                }
                // The history of an item goes where the item does.
                if PersonalConversionPreflight.kinds.contains(kind) {
                    let items = [ModuleType.notes: "note_entries", .devotional: "devotional_entries"][kind] ?? "highlight_sets"
                    let item = kind == .notes ? "note" : kind == .devotional ? "devotional" : "highlightSet"
                    try db.execute(sql: "DELETE FROM personal_sync_ledger")
                    try db.execute(sql: "INSERT INTO personal_sync_ledger (kind, item_key, present_since) SELECT ?, id, 1 FROM \(items) WHERE typeof(id) = 'text'",
                                   arguments: [item])
                    if kind == .highlights {
                        for set in try String.fetchAll(db, sql: "SELECT id FROM highlight_sets WHERE typeof(id) = 'text'") {
                            let mark = HighlightEntry(setId: set, ref: UserModulesFixture.verse, sc: 7, ec: 10, color: .yellow)
                            let theme = HighlightTheme(setId: set, color: .yellow, style: .highlight, name: "Action")
                            for (kind, key) in [("highlight", ModuleDatabase.ledgerKey(mark)), ("highlightTheme", ModuleDatabase.ledgerKey(theme))] {
                                try db.execute(sql: "INSERT INTO personal_sync_ledger (kind, item_key, present_since) VALUES (?, ?, 1)", arguments: [kind, key])
                            }
                        }
                    }
                    XCTAssertEqual(try copies("personal_sync_ledger", db), try Int.fetchOne(db, sql: "SELECT COUNT(*) FROM personal_sync_ledger"), "\(kind)")
                    for marker in try String.fetchAll(db, sql: "SELECT item_key FROM personal_sync_ledger WHERE item_key LIKE 'junk %'") {
                        planted.insert("personal_sync_ledger|" + marker)
                    }
                }
                try db.execute(sql: "PRAGMA foreign_keys = ON")
            }
            let job = LibraryConversion(database: store, phone: store.phone, support: store.documentsURL.appendingPathComponent("Support"),
                                        kinds: [kind], exceptionDefaults: conversionDefaults(), availableBytes: { _ in .max })
            await job.run(nil)
            XCTAssertTrue(store.isClaimed(kind), kind.rawValue)
            let items = try LibraryExceptions.load(XCTUnwrap(job.exceptionDefaults)).items
            var found: [String: Int] = [:]
            for item in items {
                let copy = try store.setAsideParent().appendingPathComponent("Not moved/\(kind.rawValue)/\(item.folder)/Rows.sqlite")
                try await DatabaseQueue(path: copy.path).read { db in
                    for table in tables.keys where try db.tableExists(table) {
                        for row in try Row.fetchAll(db, sql: "SELECT * FROM \(table)") {
                            for marker in Set(row.databaseValues.compactMap { String.fromDatabaseValue($0) }) where marker.hasPrefix("junk ") {
                                found[table + "|" + marker, default: 0] += 1
                            }
                        }
                    }
                }
            }
            XCTAssertEqual(found, Dictionary(uniqueKeysWithValues: planted.map { ($0, 1) }), kind.rawValue)
            // And what does have a module is not held up by it.
            if kind == .highlights {
                let sets = try await store.phone.library.highlightSets()
                XCTAssertFalse(sets.isEmpty)
            } else if !PersonalConversionPreflight.kinds.contains(kind) {
                XCTAssertTrue(try store.phone.installedModules().contains { $0.module.kind == kind }, kind.rawValue)
                XCTAssertEqual(items.count, 1, kind.rawValue)
            }
        }
    }

    func testInterruptedRepairLeavesOnlyDisposableTables() throws {
        let store = try UserModulesFixture.empty(in: self)
        try store.write { db in
            let index = ExternalContentSearchIndex.dictionary
            for phase in ["rebuild", "stale"] {
                try db.execute(sql: index.createIndexSQL(named: "\(index.name)_\(phase)"))
            }
            let inventory = try UserModulesInventory.checked(in: db)
            for phase in ["rebuild", "stale"] {
                for suffix in ["", "_config", "_data", "_docsize", "_idx"] {
                    let table = "dictionary_fts_\(phase)\(suffix)"
                    guard case .dropped? = inventory[table] else {
                        XCTFail("Unclassified repair table \(table)")
                        continue
                    }
                }
            }
        }
    }

    func testDestinationsExistInCore() async throws {
        let store = try UserModulesFixture.empty(in: self)
        let folder = store.fileURL.deletingLastPathComponent()
        let library = LampLibrary(rootURL: folder.appendingPathComponent("library"))
        _ = try await library.highlightSets() // Creates UserData.sqlite in this temporary library.
        let userData = try DatabaseQueue(path: folder.appendingPathComponent("library/UserData.sqlite").path)
        let columns = try await userData.read { db in
            let names = try String.fetchAll(db, sql: "SELECT name FROM sqlite_master WHERE type = 'table'")
            return try Dictionary(uniqueKeysWithValues: names.map { name in
                (name, Set(try db.columns(in: name).map(\.name)))
            })
        }
        // A series has its own compiler, outside LampModuleCompiledSchema.
        let series = try UserModulesFixture.compileSeries(in: folder)
        let sqlite = folder.appendingPathComponent("series.sqlite")
        try LampZlib.decompress(fileAt: series.outputURL, to: sqlite)
        let seriesDB = try DatabaseQueue(path: sqlite.path)
        let seriesColumns = try await seriesDB.read { db in
            let names = ["series_meta", "commentary_books", "commentary_units", "commentary_front_matter"]
            return try Dictionary(uniqueKeysWithValues: names.map { name in
                (name, Set(try db.columns(in: name).map(\.name)))
            })
        }
        try store.read { db in
            for (table, destination) in try UserModulesInventory.checked(in: db) {
                func checkColumns(_ kept: Set<String>, except reasons: [String: String], in name: String) throws {
                    let phone = Set(try db.columns(in: table).map(\.name))
                    XCTAssertEqual(phone.subtracting(kept), Set(reasons.keys), "\(table) → \(name)")
                    for (column, reason) in reasons {
                        XCTAssertFalse(reason.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty, "\(table).\(column)")
                    }
                }
                switch destination {
                case .module(let name, let kind, let filling):
                    if kind == .commentary && name == "series_meta" {
                        XCTAssertEqual(table, "commentary_series")
                        let copied = Set(UserModulesInventory.seriesColumns)
                        XCTAssertEqual(seriesColumns[name], copied)
                        try checkColumns(copied, except: filling, in: name)
                        continue
                    }
                    let target = "\(kind.rawValue)/\(name)"
                    let landing = try XCTUnwrap(CompiledModuleLanding.table(name, of: kind), target)
                    XCTAssertEqual(landing.destination, table, target)
                    let shape = try XCTUnwrap(LampModuleCompiledSchema.tables(for: kind).first { $0.table == name }, target)
                    try checkColumns(Set(shape.columns), except: filling, in: target)
                    if kind == .commentary {
                        // Check the series compiler's narrower shape as well as a single volume's.
                        let kept = try XCTUnwrap(seriesColumns[name], target)
                        var differences = ["module_id": "A series file takes its module ID from series_meta.id."]
                        if name == "commentary_books" {
                            differences["series_full"] = "Filled from series_meta.name."
                            differences["series_abbrev"] = "Filled from series_meta.abbreviation."
                            differences["description"] = "Only a separately compiled volume holds a book description."
                        }
                        try checkColumns(kept, except: differences, in: "series/\(name)")
                    }
                case .undecided(_, .some(let name)):
                    // The compiled content is known even while the phone's registration is undecided.
                    XCTAssertTrue(ModuleType.allCases.contains { kind in
                        CompiledModuleLanding.table(name, of: kind)?.destination == table
                            && LampModuleCompiledSchema.tables(for: kind).contains { $0.table == name }
                    }, "\(table) has no compiled destination \(name)")
                case .userData(let name, let dropped, let compared):
                    let kept = try XCTUnwrap(columns[name], "No UserData table \(name) for \(table)")
                    XCTAssertTrue(Set(dropped.keys).isDisjoint(with: compared.keys), table)
                    if table == "devotional_entries" {
                        XCTAssertEqual(dropped, PersonalConversionDryRun.notKept)
                    }
                    try checkColumns(kept, except: dropped.merging(compared) { first, _ in first }, in: name)
                case .file(let name, let dropped):
                    XCTAssertEqual(table, "sync_file_records")
                    XCTAssertEqual(name, LampSyncFileRecords.filename)
                    // sources[source].files[path] holds the digest, both revisions and the offers.
                    try checkColumns(["source", "path", "uploaded_digest", "last_revision", "pending_revision", "offered"],
                                     except: dropped, in: name)
                case .undecided, .stays, .dropped:
                    break
                }
            }
        }
    }
}
